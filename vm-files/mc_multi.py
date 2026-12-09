#!/usr/bin/env python3
"""
minecraft-gce v4 並列マルチサーバー管理エンジン (1台の VM で最大 4 サーバー同時稼働)
- Slot 1 (main) : /opt/minecraft              (Java 25565 / Bedrock 19132 / minecraft.service)
- Slot 2..4     : /opt/minecraft-instances/ID (Java 25566..25568 / Bedrock 19133..19135 / minecraft@ID.service)
- 物理 RAM 75% 上限ガードにより並列起動時の OOM クラッシュを防止
"""
import argparse
import json
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mc_lib as lib  # noqa: E402

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))


def _chown_mc(path: str):
    if os.geteuid() == 0:
        subprocess.run(["chown", "-R", f"{lib.MC_USER}:{lib.MC_USER}", path], check=False)


def total_allocated_heap_mb(only_running: bool = False) -> int:
    total = 0
    for s in lib.load_slots():
        if only_running and lib.slot_service_state(s) != "active":
            continue
        total += lib.parse_heap_mb(s["dir"])
    return total


def max_safe_heap_mb() -> int:
    mem = lib.get_memory_info()
    total_mb = mem.get("total_mb", 8192)
    # 物理 RAM の 75% までを全 JVM ヒープ上限とする (OS ページキャッシュ + ZGC 余裕を確保)
    return max(2048, int(total_mb * 0.75))


def write_start_script(mc_dir: str, heap_gb: int, gc_mode: str = "zgc"):
    ncpu = os.cpu_count() or 4
    conc_gc = 2 if ncpu >= 8 else 1
    content = f"""#!/usr/bin/env bash
set -euo pipefail
cd "{mc_dir}"

HEAP="{heap_gb}G"
GC_MODE="{gc_mode}"
CONC_GC="{conc_gc}"

if [[ "$GC_MODE" == "g1gc" ]]; then
  JVM_FLAGS=(
    -Xms"$HEAP" -Xmx"$HEAP"
    --add-modules=jdk.incubator.vector
    -XX:+UseG1GC
    -XX:+ParallelRefProcEnabled
    -XX:MaxGCPauseMillis=200
    -XX:+UnlockExperimentalVMOptions
    -XX:+DisableExplicitGC
    -XX:+AlwaysPreTouch
    -XX:+UseTransparentHugePages
    -XX:G1NewSizePercent=30
    -XX:G1MaxNewSizePercent=40
    -XX:G1HeapRegionSize=16M
    -XX:G1ReservePercent=20
    -XX:G1HeapWastePercent=5
    -XX:G1MixedGCCountTarget=4
    -XX:InitiatingHeapOccupancyPercent=15
    -XX:G1MixedGCLiveThresholdPercent=90
    -XX:G1RSetUpdatingPauseTimePercent=5
    -XX:SurvivorRatio=32
    -XX:+PerfDisableSharedMem
    -XX:MaxTenuringThreshold=1
    -Dusing.aikars.flags=https://mcflags.emc.gs
    -Daikars.new.flags=true
  )
else
  JAVA_MAJOR=$(java -version 2>&1 | awk -F'"' '/version/ {{split($2,a,"."); print a[1]}}' || echo 25)
  EXTRA_25=()
  if [[ "$JAVA_MAJOR" -ge 25 ]]; then
    EXTRA_25+=(-XX:+UseCompactObjectHeaders)
  fi
  JVM_FLAGS=(
    -Xms2G -Xmx"$HEAP"
    --add-modules=jdk.incubator.vector
    -XX:+UseZGC
    "${{EXTRA_25[@]}}"
    -XX:+UseTransparentHugePages
    -XX:+UseNUMA
    -XX:+DisableExplicitGC
    -XX:+PerfDisableSharedMem
    -XX:+UseStringDeduplication
    -XX:+SegmentedCodeCache
    -XX:ReservedCodeCacheSize=512M
    -XX:ZUncommitDelay=300
    -Dpaper.playerconnection.keepalive=60
    -Dfile.encoding=UTF-8
  )
fi

exec java "${{JVM_FLAGS[@]}}" -jar "{mc_dir}/server.jar" --nogui
"""
    lib.atomic_write(os.path.join(mc_dir, "start-server.sh"), content, mode=0o755)


def create_slot(
    slot_id: str,
    memory_gb: int = 6,
    engine: str = "purpur",
    gamemode: str = "survival",
    difficulty: str = "normal",
    view_distance: int = 12,
    sim_distance: int = 8,
    motd: str = "",
    seed: str = "",
    auto_start: bool = True,
) -> dict:
    slot_id = slot_id.strip().lower()
    if slot_id == "main" or not lib.VALID_SLOT_ID_RE.match(slot_id):
        raise ValueError("サーバーIDは英小文字・数字・ハイフン・アンダースコア (1〜16文字、main 以外) で指定してください。")
    if memory_gb < 2 or memory_gb > 24:
        raise ValueError("メモリ容量は 2〜24 GB の範囲で指定してください。")
    if gamemode not in ("survival", "creative", "adventure", "spectator"):
        raise ValueError(f"不正なゲームモード: {gamemode}")
    if difficulty not in ("peaceful", "easy", "normal", "hard"):
        raise ValueError(f"不正な難易度: {difficulty}")

    with lib.file_lock("slots", timeout=15.0):
        slots = lib.load_slots()
        if any(s["id"] == slot_id for s in slots):
            raise ValueError(f"サーバー '{slot_id}' は既に存在します。")
        used_indices = {int(s["slot_index"]) for s in slots}
        free_idx = next((idx for idx in range(2, lib.MAX_SLOTS + 1) if idx not in used_indices), None)
        if free_idx is None:
            raise RuntimeError(f"並列サーバーは最大 {lib.MAX_SLOTS} 台までです。不要なスロットを削除してから作成してください。")

        # ディスク空き容量チェック (最低 4 GiB 必要)
        disk = lib.get_disk_info("/")
        if disk["free_gb"] < 4.0:
            raise RuntimeError(f"ディスク空き容量が不足しています (残り {disk['free_gb']} GB / 最低 4 GB 必要)。")

        java_port = lib.BASE_JAVA_PORT + (free_idx - 1)
        bedrock_port = lib.BASE_BEDROCK_PORT + (free_idx - 1)
        mc_dir = os.path.join(lib.MC_INSTANCES_DIR, slot_id)
        plugins_dir = os.path.join(mc_dir, "plugins")
        os.makedirs(plugins_dir, exist_ok=True)
        os.makedirs(os.path.join(mc_dir, "backups"), exist_ok=True)
        os.makedirs(os.path.join(mc_dir, "logs"), exist_ok=True)
        os.makedirs(os.path.join(mc_dir, "config"), exist_ok=True)

        # main サーバーから検証済み JAR を高速コピー（なければダウンロード）
        main_jar = os.path.join(lib.MC_MAIN_DIR, "server.jar")
        ok_main, _ = lib.verify_jar_integrity(main_jar, min_bytes=5_000_000)
        if ok_main and engine == "purpur":
            shutil.copy2(main_jar, os.path.join(mc_dir, "server.jar"))
            main_ver = os.path.join(lib.MC_MAIN_DIR, ".server_version")
            if os.path.exists(main_ver):
                shutil.copy2(main_ver, os.path.join(mc_dir, ".server_version"))
            for jar_name in ("Geyser-Spigot.jar", "floodgate-spigot.jar", "Chunky.jar", "ViaVersion.jar"):
                src = os.path.join(lib.MC_MAIN_DIR, "plugins", jar_name)
                if os.path.exists(src):
                    shutil.copy2(src, os.path.join(plugins_dir, jar_name))
        else:
            dl_bin = os.path.join(SCRIPT_DIR, "mc_download_core.py")
            if not os.path.exists(dl_bin):
                dl_bin = "/usr/local/bin/mc-download-core.py"
            subprocess.run([sys.executable, dl_bin, mc_dir, engine, "latest", "true", "false"], check=True)

        lib.atomic_write(os.path.join(mc_dir, "eula.txt"), "eula=true\n")
        motd_val = motd.strip() or f"GCE Hyper MC [{slot_id}] (Java:{java_port} / Bedrock:{bedrock_port})"
        lib.write_properties(
            os.path.join(mc_dir, "server.properties"),
            {
                "server-port": str(java_port),
                "motd": motd_val,
                "difficulty": difficulty,
                "gamemode": gamemode,
                "max-players": "20",
                "view-distance": str(max(4, min(32, view_distance))),
                "simulation-distance": str(max(4, min(16, sim_distance))),
                "level-seed": seed.strip(),
                "online-mode": "true",
                "pvp": "true",
                "spawn-protection": "0",
                "allow-flight": "true",
                "use-native-transport": "true",
                "sync-chunk-writes": "false",
                "region-file-compression": "lz4",
                "pause-when-empty-seconds": "0",
                "network-compression-threshold": "512",
                "max-tick-time": "60000",
                "enable-rcon": "false",
                "enable-status": "true",
                "enable-query": "false",
            },
        )

        # Geyser 設定の事前シード (ポート衝突を初回起動前から完全回避!)
        geyser_dir = os.path.join(plugins_dir, "Geyser-Spigot")
        os.makedirs(geyser_dir, exist_ok=True)
        main_geyser_cfg = os.path.join(lib.MC_MAIN_DIR, "plugins", "Geyser-Spigot", "config.yml")
        if os.path.exists(main_geyser_cfg):
            shutil.copy2(main_geyser_cfg, os.path.join(geyser_dir, "config.yml"))
            tune_bin = os.path.join(SCRIPT_DIR, "mc_tune_configs.py")
            if not os.path.exists(tune_bin):
                tune_bin = "/usr/local/bin/mc-tune-configs.py"
            ext_ip = lib.get_external_ip()
            cmd = [sys.executable, tune_bin, mc_dir, "--bedrock-port", str(bedrock_port)]
            if ext_ip:
                cmd += ["--external-ip", ext_ip]
            subprocess.run(cmd, check=False)

        write_start_script(mc_dir, memory_gb)
        _chown_mc(mc_dir)

        slot_obj = {
            "id": slot_id,
            "slot_index": free_idx,
            "dir": mc_dir,
            "java_port": java_port,
            "bedrock_port": bedrock_port,
            "tmux_socket": f"mc-srv-{slot_id}",
            "service": f"minecraft@{slot_id}.service",
            "primary": False,
        }
        slots.append(slot_obj)
        lib.save_slots(slots)

        lib.log_event(
            "multi",
            "info",
            f"並列サーバー '{slot_id}' を作成しました (Java:{java_port} / Bedrock:{bedrock_port} / {memory_gb}G)",
            slot=slot_id,
        )

    if auto_start:
        start_slot(slot_id)
    return slot_obj


def start_slot(slot_id: str):
    slot = lib.get_slot(slot_id)
    if not slot:
        raise ValueError(f"不明なサーバー: {slot_id}")

    # RAM 安全ガード (起動済み合計 + このスロットが物理 RAM 75% を超えるなら安全に自動調整または警告)
    running_mb = total_allocated_heap_mb(only_running=True)
    if lib.slot_service_state(slot) != "active":
        req_mb = lib.parse_heap_mb(slot["dir"])
        safe_mb = max_safe_heap_mb()
        if running_mb + req_mb > safe_mb:
            avail_mb = safe_mb - running_mb
            if avail_mb >= 2048:
                adjusted_mb = (avail_mb // 512) * 512
                lib.set_slot_heap_mb(slot["dir"], adjusted_mb)
                lib.log_event(
                    "multi",
                    "warn",
                    f"並列メモリ保護のため '{slot_id}' のヒープを {req_mb}MB -> {adjusted_mb}MB へ自動最適化しました",
                    slot=slot_id,
                )
            else:
                raise RuntimeError(
                    f"RAM 上限超過のため '{slot_id}' を起動できません (稼働中合計 {running_mb}MB / 安全上限 {safe_mb}MB)。"
                    "他スロットを停止するかヒープを下げてください。"
                )

    # 起動前に外部 IP & Bedrock ポートを最新同期
    tune_bin = os.path.join(SCRIPT_DIR, "mc_tune_configs.py")
    if not os.path.exists(tune_bin):
        tune_bin = "/usr/local/bin/mc-tune-configs.py"
    ext_ip = lib.get_external_ip()
    if os.path.exists(os.path.join(slot["dir"], "plugins", "Geyser-Spigot", "config.yml")):
        cmd = [sys.executable, tune_bin, slot["dir"], "--bedrock-port", str(slot["bedrock_port"])]
        if ext_ip:
            cmd += ["--external-ip", ext_ip]
        subprocess.run(cmd, check=False)

    lib.touch_activity(f"start:{slot_id}")
    subprocess.run(["systemctl", "start", slot["service"]], check=True)
    lib.log_event("multi", "info", f"サーバー '{slot_id}' を起動しました", slot=slot_id)


def stop_slot(slot_id: str):
    slot = lib.get_slot(slot_id)
    if not slot:
        raise ValueError(f"不明なサーバー: {slot_id}")
    subprocess.run(["systemctl", "stop", slot["service"]], check=False)
    lib.log_event("multi", "info", f"サーバー '{slot_id}' を安全停止しました", slot=slot_id)


def restart_slot(slot_id: str):
    slot = lib.get_slot(slot_id)
    if not slot:
        raise ValueError(f"不明なサーバー: {slot_id}")
    lib.touch_activity(f"restart:{slot_id}")
    subprocess.run(["systemctl", "restart", slot["service"]], check=True)
    lib.log_event("multi", "info", f"サーバー '{slot_id}' を再起動しました", slot=slot_id)


def delete_slot(slot_id: str):
    if slot_id == "main":
        raise ValueError("メインサーバー (main) は削除できません。")
    with lib.file_lock("slots", timeout=15.0):
        slots = lib.load_slots()
        slot = next((s for s in slots if s["id"] == slot_id), None)
        if not slot:
            raise ValueError(f"不明なサーバー: {slot_id}")
        subprocess.run(["systemctl", "stop", slot["service"]], check=False)
        subprocess.run(["systemctl", "disable", slot["service"]], check=False)
        if os.path.isdir(slot["dir"]) and slot["dir"].startswith(lib.MC_INSTANCES_DIR + "/"):
            shutil.rmtree(slot["dir"], ignore_errors=True)
        slots = [s for s in slots if s["id"] != slot_id]
        lib.save_slots(slots)
        lib.log_event("multi", "warn", f"並列サーバー '{slot_id}' を削除しました", slot=slot_id)


def describe_all_slots() -> list[dict]:
    out = []
    for s in lib.load_slots():
        state = lib.slot_service_state(s)
        tmux_ok = lib.slot_tmux_alive(s)
        slp = lib.query_slp("127.0.0.1", int(s["java_port"]), timeout=1.5) if state == "active" else None
        ver = ""
        vf = os.path.join(s["dir"], ".server_version")
        if os.path.exists(vf):
            try:
                ver = open(vf, encoding="utf-8").read().strip()
            except OSError:
                pass
        props = lib.read_properties(os.path.join(s["dir"], "server.properties"))
        out.append({
            **s,
            "service_state": state,
            "tmux_alive": tmux_ok,
            "heap_mb": lib.parse_heap_mb(s["dir"]),
            "version": ver or "未確認",
            "motd": props.get("motd", ""),
            "gamemode": props.get("gamemode", "survival"),
            "difficulty": props.get("difficulty", "normal"),
            "view_distance": props.get("view-distance", "20"),
            "slp": slp,
            "online": slp["online"] if slp else 0,
            "max_players": slp["max"] if slp else int(props.get("max-players", "20") or 20),
            "players": slp["players"] if slp else [],
        })
    return out


def main():
    p = argparse.ArgumentParser(description="minecraft-gce v4 並列マルチサーバー管理")
    sub = p.add_subparsers(dest="cmd", required=True)

    sub.add_parser("list").add_argument("--json", action="store_true")

    c = sub.add_parser("create")
    c.add_argument("id")
    c.add_argument("--memory-gb", type=int, default=6)
    c.add_argument("--engine", default="purpur")
    c.add_argument("--gamemode", default="survival")
    c.add_argument("--difficulty", default="normal")
    c.add_argument("--view-distance", type=int, default=16)
    c.add_argument("--motd", default="")
    c.add_argument("--seed", default="")
    c.add_argument("--no-start", action="store_true")

    for act in ("start", "stop", "restart", "delete"):
        sp = sub.add_parser(act)
        sp.add_argument("id")

    args = p.parse_args()
    if args.cmd == "list":
        data = describe_all_slots()
        if args.json:
            print(json.dumps(data, ensure_ascii=False, indent=2))
        else:
            ext_ip = lib.get_external_ip() or "<IP>"
            safe_mb = max_safe_heap_mb()
            run_mb = total_allocated_heap_mb(only_running=True)
            print(f"=== 並列マルチサーバー一覧 (稼働RAM予算: {run_mb}MB / 安全上限 {safe_mb}MB) ===")
            for s in data:
                st = "🟢 稼働中" if s["service_state"] == "active" and s["slp"] else ("🟡 起動中" if s["service_state"] == "active" else "⚪ 停止中")
                print(f"  [{s['slot_index']}] {s['id']:<12} {st:<10} Java:{ext_ip}:{s['java_port']}  Bedrock:{s['bedrock_port']}  RAM:{s['heap_mb']}MB  人数:{s['online']}/{s['max_players']}")
    elif args.cmd == "create":
        slot = create_slot(
            args.id,
            memory_gb=args.memory_gb,
            engine=args.engine,
            gamemode=args.gamemode,
            difficulty=args.difficulty,
            view_distance=args.view_distance,
            motd=args.motd,
            seed=args.seed,
            auto_start=not args.no_start,
        )
        print(f"[OK] 並列サーバー '{slot['id']}' を作成しました (Java:{slot['java_port']} / Bedrock:{slot['bedrock_port']})")
    elif args.cmd == "start":
        start_slot(args.id)
        print(f"[OK] '{args.id}' を起動しました。")
    elif args.cmd == "stop":
        stop_slot(args.id)
        print(f"[OK] '{args.id}' を停止しました。")
    elif args.cmd == "restart":
        restart_slot(args.id)
        print(f"[OK] '{args.id}' を再起動しました。")
    elif args.cmd == "delete":
        delete_slot(args.id)
        print(f"[OK] '{args.id}' を削除しました。")


if __name__ == "__main__":
    main()
