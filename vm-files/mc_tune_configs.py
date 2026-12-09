#!/usr/bin/env python3
"""
minecraft-gce v4 原子的・バックアップ(.bak)付き安全 YAML チューナー
Paper / Purpur / GeyserMC (2.12+ NetherNet) / MCXboxBroadcast 対応
マルチスロット個別ポート (--bedrock-port) & GCE 外部 IP (--external-ip) 自動同期
"""
import ipaddress
import os
import re
import shutil
import sys


def _atomic_write_with_bak(path: str, lines: list[str]):
    if os.path.exists(path):
        try:
            shutil.copy2(path, path + ".bak")
        except OSError:
            pass
    tmp = f"{path}.tmp.{os.getpid()}"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            f.writelines(lines)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            try:
                os.unlink(tmp)
            except OSError:
                pass


def patch_key(path: str, key: str, new_value: str) -> bool:
    if not os.path.exists(path):
        return False
    with open(path, encoding="utf-8") as f:
        lines = f.readlines()

    pattern = re.compile(rf"^(\s*{re.escape(key)}:\s*)([^#\n]*?)(\s*(?:#.*)?\n?)$")
    changed = False
    out = []
    for line in lines:
        m = pattern.match(line)
        if m:
            cur = m.group(2).strip()
            if cur != new_value:
                ending = m.group(3)
                if not ending.endswith("\n"):
                    ending += "\n"
                out.append(f"{m.group(1)}{new_value}{ending}")
                changed = True
                continue
        out.append(line)

    if changed:
        _atomic_write_with_bak(path, out)
    return changed


def patch_nested_key(path: str, section_path: tuple[str, ...], key: str, new_value: str) -> bool:
    """階層パス (例: ('friend-sync', 'expiry') や ('bedrock',)) に一致する YAML キーのみ安全置換"""
    if not os.path.exists(path):
        return False
    with open(path, encoding="utf-8") as f:
        lines = f.readlines()

    key_re = re.compile(r"^(\s*)([A-Za-z0-9_-]+):(\s*)([^#\n]*?)(\s*(?:#.*)?\n?)$")
    stack: list[tuple[int, str]] = []
    target_path = list(section_path)
    changed = False
    out = []

    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or stripped.startswith("- "):
            out.append(line)
            continue

        m = key_re.match(line)
        if not m:
            out.append(line)
            continue

        indent = len(m.group(1))
        k = m.group(2)
        val = m.group(4).strip()

        while stack and stack[-1][0] >= indent:
            stack.pop()

        cur_path = [name for _, name in stack]
        if cur_path == target_path and k == key:
            if val != new_value:
                sep = m.group(3) if m.group(3) else " "
                ending = m.group(5)
                if not ending.endswith("\n"):
                    ending += "\n"
                out.append(f"{m.group(1)}{k}:{sep}{new_value}{ending}")
                changed = True
                continue
        if val == "":
            stack.append((indent, k))
        out.append(line)

    if changed:
        _atomic_write_with_bak(path, out)
    return changed


def patch_yaml_list(path: str, key: str, values: list[str]) -> bool:
    if not os.path.exists(path):
        return False
    with open(path, encoding="utf-8") as f:
        lines = f.readlines()

    pat = re.compile(rf"^(\s*){re.escape(key)}:\s*([^#\n]*?)(\s*(?:#.*)?\n?)$")
    desired_inline = "[" + ", ".join(f'"{v}"' for v in values) + "]"
    changed = False
    out = []
    i = 0
    n = len(lines)

    while i < n:
        line = lines[i]
        m = pat.match(line)
        if m:
            indent = m.group(1)
            cur_inline = m.group(2).strip()
            ending = m.group(3)
            if not ending.endswith("\n"):
                ending += "\n"

            consumed_end = i + 1
            if cur_inline == "":
                while consumed_end < n:
                    nxt = lines[consumed_end]
                    nxt_strip = nxt.lstrip(" ")
                    nxt_indent = len(nxt) - len(nxt_strip)
                    if nxt_strip.startswith("- ") and nxt_indent >= len(indent):
                        consumed_end += 1
                    else:
                        break

            new_line = f"{indent}{key}: {desired_inline}{ending}"
            orig_chunk = lines[i:consumed_end]
            if orig_chunk != [new_line]:
                out.append(new_line)
                changed = True
            else:
                out.extend(orig_chunk)
            i = consumed_end
            continue

        out.append(line)
        i += 1

    if changed:
        _atomic_write_with_bak(path, out)
    return changed


def is_valid_ip(addr: str) -> bool:
    if not addr:
        return False
    try:
        ipaddress.ip_address(addr.strip())
        return True
    except ValueError:
        return False


def patch_properties(path: str, updates: dict[str, str]) -> bool:
    """server.properties のキーを原子的に更新・追記 (未記載キーは末尾に追記)"""
    if not os.path.exists(path):
        return False
    with open(path, encoding="utf-8") as f:
        lines = f.readlines()

    seen: set[str] = set()
    out: list[str] = []
    changed = False
    for line in lines:
        stripped = line.strip()
        if stripped and not stripped.startswith("#") and "=" in line:
            k, cur = line.split("=", 1)
            k_clean = k.strip()
            if k_clean in updates:
                seen.add(k_clean)
                desired = updates[k_clean]
                if cur.strip() != desired:
                    out.append(f"{k_clean}={desired}\n")
                    changed = True
                    continue
        out.append(line)

    for k, desired in updates.items():
        if k not in seen:
            if out and not out[-1].endswith("\n"):
                out[-1] += "\n"
            out.append(f"{k}={desired}\n")
            changed = True

    if changed:
        _atomic_write_with_bak(path, out)
    return changed


def tune_all(mc_dir: str, external_ip: str = "", bedrock_port: int = 0, ncpu: int = 0) -> bool:
    any_changed = False
    if ncpu <= 0:
        ncpu = os.cpu_count() or 4

    # 0. server.properties: LZ4 爆速リージョン圧縮 (+25-35% チャンク読込/保存高速化) & ネットワーク閾値最適化
    props_path = os.path.join(mc_dir, "server.properties")
    prop_updates = {
        "region-file-compression": "lz4",
        "sync-chunk-writes": "false",
        "use-native-transport": "true",
        "network-compression-threshold": "512",
        "pause-when-empty-seconds": "0",
    }
    if patch_properties(props_path, prop_updates):
        print("[TUNE] server.properties: region-file-compression=lz4 / sync-chunk-writes=false / network-compression-threshold=512")
        any_changed = True

    # 1. paper-global.yml: チャンク並列生成スレッド・I/Oスレッド・送信レート・キャッシュを実コア数に合わせて限界解放!
    paper_global = os.path.join(mc_dir, "config", "paper-global.yml")
    worker_threads = str(max(2, ncpu - 2)) if ncpu >= 4 else "2"
    io_threads = "4" if ncpu >= 8 else "2"
    for sec, k, v in (
        (("chunk-system",), "worker-threads", worker_threads),
        (("chunk-system",), "io-threads", io_threads),
        (("chunk-loading-basic",), "player-max-chunk-load-rate", "-1.0"),
        (("chunk-loading-basic",), "player-max-chunk-generate-rate", "-1.0"),
        (("chunk-loading-basic",), "player-max-chunk-send-rate", "300.0"),
        (("chunk-loading-advanced",), "auto-config-send-distance", "true"),
        (("misc",), "region-file-cache-size", "1024"),
        (("misc",), "max-joins-per-tick", "10"),
    ):
        if patch_nested_key(paper_global, sec, k, v):
            print(f"[TUNE] paper-global.yml: {'.'.join(sec)}.{k} -> {v}")
            any_changed = True

    # 2. paper-world-defaults.yml: レッドストーン・ホッパー・衝突・非同期保存を極限最適化 (バニラ仕様維持)
    paper_world = os.path.join(mc_dir, "config", "paper-world-defaults.yml")
    for sec, k, v in (
        (("misc",), "redstone-implementation", "ALTERNATE_CURRENT"),
        (("chunks",), "max-auto-save-chunks-per-tick", "12"),
        (("chunks",), "flush-regions-on-save", "false"),
        (("chunks",), "prevent-moving-into-unloaded-chunks", "true"),
        (("chunks",), "delay-chunk-unloads-by", "20s"),
        (("environment",), "optimize-explosions", "true"),
        (("collisions",), "max-entity-collisions", "2"),
        (("hopper",), "disable-move-event", "true"),
        (("hopper",), "ignore-occluding-blocks", "true"),
        (("entities", "armor-stands"), "do-collision-entity-lookups", "false"),
        (("entities", "spawning"), "per-player-mob-spawns", "true"),
        (("entities", "spawning", "alt-item-despawn-rate"), "enabled", "true"),
    ):
        if patch_nested_key(paper_world, sec, k, v):
            print(f"[TUNE] paper-world-defaults.yml: {'.'.join(sec)}.{k} -> {v}")
            any_changed = True

    # 3. pufferfish.yml (Purpur 内蔵): 非同期モブスポーン + DAB 動的AI最適化 + プロファイラオーバーヘッド削減
    puffer_yml = os.path.join(mc_dir, "pufferfish.yml")
    for sec, k, v in (
        (("dab",), "enabled", "true"),
        (("dab",), "start-distance", "12"),
        (("dab",), "max-tick-freq", "20"),
        (("dab",), "activation-dist-mod", "8"),
        ((), "enable-async-mob-spawning", "true"),
        ((), "enable-suffocation-optimization", "true"),
        ((), "inactive-goal-selector-throttle", "true"),
        (("misc",), "disable-method-profiler", "true"),
    ):
        if patch_nested_key(puffer_yml, sec, k, v):
            label = f"{'.'.join(sec)}.{k}" if sec else k
            print(f"[TUNE] pufferfish.yml: {label} -> {v}")
            any_changed = True

    # 4. purpur.yml: KeepAlive & ラグ耐性最適化
    purpur_yml = os.path.join(mc_dir, "purpur.yml")
    for k, v in (
        ("use-alternate-keepalive", "true"),
        ("lagging-threshold", "19.0"),
        ("aggressive-towards-villager-when-lagging", "false"),
    ):
        if patch_key(purpur_yml, k, v):
            print(f"[TUNE] purpur.yml: {k} -> {v}")
            any_changed = True

    # 5. spigot.yml: Netty ネットワークスレッド全コア拡張 + アイテム/経験値オーブ統合でエンティティ負荷削減
    spigot_yml = os.path.join(mc_dir, "spigot.yml")
    netty_threads = str(max(4, ncpu))
    for sec, k, v in (
        (("settings",), "netty-threads", netty_threads),
        (("world-settings", "default"), "hanging-tick-frequency", "200"),
        (("world-settings", "default", "merge-radius"), "item", "3.5"),
        (("world-settings", "default", "merge-radius"), "exp", "6.0"),
    ):
        if patch_nested_key(spigot_yml, sec, k, v):
            print(f"[TUNE] spigot.yml: {'.'.join(sec)}.{k} -> {v}")
            any_changed = True

    # 6. GeyserMC: Floodgate + 最速低遅延チャンク圧縮 (compression-level=1) + NetherNet IP 同期
    geyser_cfg = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "config.yml")
    for k, v in (
        ("auth-type", "floodgate"),
        ("cooldown-type", "crosshair"),
        ("show-cooldown", "title"),
        ("emote-offhand-workaround", "emotes-and-offhand"),
        ("passthrough-motd", "true"),
        ("compression-level", "1"),
        ("max-visible-custom-skulls", "64"),
        ("scoreboard-packet-threshold", "20"),
    ):
        if patch_key(geyser_cfg, k, v):
            print(f"[TUNE] Geyser config.yml: {k} -> {v}")
            any_changed = True

    if bedrock_port and 1024 <= bedrock_port <= 65535:
        if patch_nested_key(geyser_cfg, ("bedrock",), "port", str(bedrock_port)):
            print(f"[TUNE] Geyser config.yml: bedrock.port -> {bedrock_port}")
            any_changed = True

    if is_valid_ip(external_ip):
        if patch_yaml_list(geyser_cfg, "advertise-addresses", [external_ip.strip()]):
            print(f'[TUNE] Geyser config.yml: advertise-addresses -> ["{external_ip.strip()}"]')
            any_changed = True

    # 7. MCXboxBroadcast: 20秒自動フレンド承認＆自動ワールド招待
    mcxbox_cfg = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions", "mcxboxbroadcast", "config.yml")
    for sec, k, v in (
        (("session",), "remote-address", "auto"),
        (("session",), "remote-port", "auto"),
        (("friend-sync",), "update-interval", "20"),
        (("friend-sync",), "auto-friend", "true"),
        (("friend-sync",), "initial-invite", "true"),
        (("friend-sync", "expiry"), "enabled", "false"),
    ):
        if patch_nested_key(mcxbox_cfg, sec, k, v):
            print(f"[TUNE] mcxboxbroadcast/config.yml: {'.'.join(sec)}.{k} -> {v}")
            any_changed = True

    return any_changed


def main():
    mc_dir = "/opt/minecraft"
    external_ip = ""
    bedrock_port = 0
    ncpu = 0
    args = sys.argv[1:]
    i = 0
    while i < len(args):
        if args[i] == "--external-ip" and i + 1 < len(args):
            external_ip = args[i + 1]
            i += 2
        elif args[i] == "--bedrock-port" and i + 1 < len(args):
            bedrock_port = int(args[i + 1])
            i += 2
        elif args[i] == "--ncpu" and i + 1 < len(args):
            ncpu = int(args[i + 1])
            i += 2
        else:
            mc_dir = args[i]
            i += 1
    changed = tune_all(mc_dir, external_ip=external_ip, bedrock_port=bedrock_port, ncpu=ncpu)
    sys.exit(0 if changed else 2)


if __name__ == "__main__":
    main()
