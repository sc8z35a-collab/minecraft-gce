#!/usr/bin/env python3
"""
minecraft-gce v4.5 ULTRA ハードウェア・カーネル・DDR5 PageCache・エンジン限界高速化モジュール
- Linux カーネル (64MB UDP/TCP バッファ / BBR / busy_poll / vfs_cache_pressure / dirty writeback)
- NVMe Hyperdisk ブロック層チューニング (scheduler=none / read_ahead / rq_affinity / noatime)
- NIC RPS (受信パケット全コア分散) + CPU performance ガバナー
- DDR5 PageCache 並列プリウォーマー (world/region/*.mca & JAR をメモリへ事前常駐、データ消失リスクゼロ)
- 実機ターボ診断レポート (--report / --json)
"""
from concurrent.futures import ThreadPoolExecutor
import glob
import json
import os
import re
import subprocess
import sys
import time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

SYSCTL_ULTRA_PATH = "/etc/sysctl.d/99-mc-ultra.conf"

SYSCTL_ULTRA_PARAMS = {
    # メモリ＆ページキャッシュ極限チューニング (DDR5 31GB をチャンクキャッシュに最大活用)
    "vm.swappiness": "1",
    "vm.vfs_cache_pressure": "35",
    "vm.dirty_background_ratio": "10",
    "vm.dirty_ratio": "25",
    "vm.dirty_writeback_centisecs": "1000",
    "vm.dirty_expire_centisecs": "3000",
    "vm.max_map_count": "262144",
    # ネットワーク極限低遅延チューニング (Geyser Bedrock UDP / WebRTC + Java TCP)
    "net.core.default_qdisc": "fq",
    "net.ipv4.tcp_congestion_control": "bbr",
    "net.core.rmem_max": "67108864",
    "net.core.wmem_max": "67108864",
    "net.core.rmem_default": "4194304",
    "net.core.wmem_default": "4194304",
    "net.core.optmem_max": "16777216",
    "net.core.netdev_max_backlog": "32768",
    "net.core.netdev_budget": "600",
    "net.core.netdev_budget_usecs": "8000",
    "net.core.somaxconn": "8192",
    "net.core.busy_poll": "50",
    "net.core.busy_read": "50",
    "net.ipv4.udp_rmem_min": "65536",
    "net.ipv4.udp_wmem_min": "65536",
    "net.ipv4.tcp_rmem": "4096 262144 67108864",
    "net.ipv4.tcp_wmem": "4096 262144 67108864",
    "net.ipv4.tcp_fastopen": "3",
    "net.ipv4.tcp_slow_start_after_idle": "0",
    "net.ipv4.tcp_mtu_probing": "1",
    "net.ipv4.tcp_tw_reuse": "1",
}


def _write_sysfs(path: str, value: str) -> bool:
    if not os.path.exists(path):
        return False
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write(value + "\n")
        return True
    except OSError:
        return False


def _read_text(path: str, default: str = "") -> str:
    try:
        with open(path, encoding="utf-8", errors="ignore") as f:
            return f.read().strip()
    except OSError:
        return default


def apply_kernel_tuning() -> dict:
    """root 権限で Linux カーネル / NVMe / noatime / RPS / THP を極限チューニング"""
    applied = {
        "sysctl_ok": 0,
        "noatime": False,
        "block_devices": [],
        "rps_queues": 0,
        "thp": "",
        "governor": 0,
    }
    if os.geteuid() != 0:
        applied["skipped"] = "non-root"
        return applied

    # 1. sysctl (旧 99-minecraft-hyper.conf を整理し 99-mc-ultra.conf で一元管理)
    lines = ["# GCE Hyper Minecraft v4.5 ULTRA Kernel & Network Tuning\n"]
    for k, v in SYSCTL_ULTRA_PARAMS.items():
        lines.append(f"{k} = {v}\n")
    try:
        os.makedirs(os.path.dirname(SYSCTL_ULTRA_PATH), exist_ok=True)
        old_conf = "/etc/sysctl.d/99-minecraft-hyper.conf"
        if os.path.exists(old_conf):
            os.unlink(old_conf)
        with open(SYSCTL_ULTRA_PATH, "w", encoding="utf-8") as f:
            f.writelines(lines)
    except OSError:
        pass

    for k, v in SYSCTL_ULTRA_PARAMS.items():
        r = subprocess.run(["sysctl", "-w", f"{k}={v}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if r.returncode == 0:
            applied["sysctl_ok"] += 1

    # 2. Transparent HugePages (ZGC 向け madvise + defer+madvise でコンパクション停止ゼロ)
    _write_sysfs("/sys/kernel/mm/transparent_hugepage/enabled", "madvise")
    _write_sysfs("/sys/kernel/mm/transparent_hugepage/defrag", "defer+madvise")
    applied["thp"] = _read_text("/sys/kernel/mm/transparent_hugepage/enabled", "unknown")

    # 3. ルートファイルシステムを noatime,nodiratime へ無停止リマウント (.mca 読込時のメタデータ書込ゼロ!)
    mounts = _read_text("/proc/mounts")
    root_opts = ""
    for line in mounts.splitlines():
        parts = line.split()
        if len(parts) >= 4 and parts[1] == "/":
            root_opts = parts[3]
            break
    if "noatime" in root_opts:
        applied["noatime"] = True
    else:
        r = subprocess.run(["mount", "-o", "remount,noatime,nodiratime", "/"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        applied["noatime"] = r.returncode == 0

    # 4. NVMe / Hyperdisk ブロックデバイス極限最適化
    for dev_path in sorted(glob.glob("/sys/block/nvme*") + glob.glob("/sys/block/sd*")):
        dev = os.path.basename(dev_path)
        qdir = os.path.join(dev_path, "queue")
        if not os.path.isdir(qdir):
            continue
        sched_avail = _read_text(os.path.join(qdir, "scheduler"))
        if "none" in sched_avail:
            _write_sysfs(os.path.join(qdir, "scheduler"), "none")
        elif "mq-deadline" in sched_avail:
            _write_sysfs(os.path.join(qdir, "scheduler"), "mq-deadline")
        _write_sysfs(os.path.join(qdir, "read_ahead_kb"), "256")
        _write_sysfs(os.path.join(qdir, "add_random"), "0")
        _write_sysfs(os.path.join(qdir, "rq_affinity"), "2")
        _write_sysfs(os.path.join(qdir, "nr_requests"), "1024")
        applied["block_devices"].append(dev)

    # 5. CPU ガバナー (公開されている環境のみ performance 固定)
    for gov in glob.glob("/sys/devices/system/cpu/cpu*/cpufreq/scaling_governor"):
        if _write_sysfs(gov, "performance"):
            applied["governor"] += 1

    # 6. NIC RPS (受信パケット処理を全 vCPU コアへ分散し、メイン tick コアの割り込み干渉を削減)
    ncpu = os.cpu_count() or 1
    if ncpu > 1:
        mask = format((1 << min(ncpu, 32)) - 1, "x")
        for rps_path in glob.glob("/sys/class/net/*/queues/rx-*/rps_cpus"):
            if "/net/lo/" in rps_path:
                continue
            if _write_sysfs(rps_path, mask):
                applied["rps_queues"] += 1

    return applied


def get_available_ram_mb() -> int:
    try:
        with open("/proc/meminfo", encoding="utf-8") as f:
            for line in f:
                if line.startswith("MemAvailable:"):
                    return int(line.split()[1]) // 1024
    except OSError:
        pass
    return 2048


def _warm_one_file(path: str) -> int:
    total = 0
    try:
        st = os.stat(path)
        size = st.st_size
        if size <= 0:
            return 0
        fd = os.open(path, os.O_RDONLY)
        try:
            if hasattr(os, "posix_fadvise") and hasattr(os, "POSIX_FADV_WILLNEED"):
                try:
                    os.posix_fadvise(fd, 0, size, os.POSIX_FADV_WILLNEED)
                except OSError:
                    pass
            # 4MB ブロックで高速シーケンシャル先読みして Linux DDR5 PageCache に常駐させる
            chunk_sz = 4 * 1024 * 1024
            while True:
                buf = os.read(fd, chunk_sz)
                if not buf:
                    break
                total += len(buf)
        finally:
            os.close(fd)
    except OSError:
        return 0
    return total


def warm_page_cache(mc_dir: str = "/opt/minecraft", max_mb: int = 0, include_worlds: bool = True) -> dict:
    """
    JAR / ライブラリ / アクティブワールド (.mca) を DDR5 Linux PageCache へ並列プリロード。
    ※ ディスク本体は Hyperdisk に永続化されたままなので停電・強制終了でもデータ消失リスクはゼロ。
    """
    t0 = time.monotonic()
    avail_mb = get_available_ram_mb()
    if max_mb <= 0:
        # JVM ヒープを圧迫しないよう空きメモリの 35% (最大 4096 MB) を安全上限とする
        budget_mb = min(4096, max(128, int(avail_mb * 0.35)))
    else:
        budget_mb = max_mb
    budget_bytes = budget_mb * 1024 * 1024

    targets: list[tuple[int, float, str]] = []
    # 優先度 0: サーバー本体・パッチ済みコア・ライブラリ・プラグイン JAR (起動爆速化)
    jar_globs = [
        os.path.join(mc_dir, "server.jar"),
        os.path.join(mc_dir, "cache", "*.jar"),
        os.path.join(mc_dir, "versions", "**", "*.jar"),
        os.path.join(mc_dir, "libraries", "**", "*.jar"),
        os.path.join(mc_dir, "plugins", "*.jar"),
        os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions", "*.jar"),
    ]
    for pattern in jar_globs:
        for p in glob.glob(pattern, recursive=True):
            if os.path.isfile(p):
                try:
                    st = os.stat(p)
                    targets.append((0, -st.st_mtime, p))
                except OSError:
                    pass

    # 優先度 1: ワールドリージョン .mca (最近アクセスされたチャンクから順に DDR5 へ常駐!)
    if include_worlds:
        world_globs = [
            os.path.join(mc_dir, "world", "region", "*.mca"),
            os.path.join(mc_dir, "world", "entities", "*.mca"),
            os.path.join(mc_dir, "world", "poi", "*.mca"),
            os.path.join(mc_dir, "world_nether", "DIM-1", "region", "*.mca"),
            os.path.join(mc_dir, "world_the_end", "DIM1", "region", "*.mca"),
        ]
        for pattern in world_globs:
            for p in glob.glob(pattern):
                if os.path.isfile(p):
                    try:
                        st = os.stat(p)
                        targets.append((1, -st.st_mtime, p))
                    except OSError:
                        pass

    targets.sort()
    selected: list[str] = []
    planned = 0
    seen: set[str] = set()
    for _, _, p in targets:
        if p in seen:
            continue
        seen.add(p)
        try:
            sz = os.path.getsize(p)
        except OSError:
            continue
        if sz <= 0 or planned + sz > budget_bytes:
            continue
        selected.append(p)
        planned += sz

    warmed_bytes = 0
    if selected:
        workers = min(4, max(1, os.cpu_count() or 2))
        with ThreadPoolExecutor(max_workers=workers) as ex:
            for n in ex.map(_warm_one_file, selected):
                warmed_bytes += n

    return {
        "files_warmed": len(selected),
        "warmed_mb": round(warmed_bytes / (1024 * 1024), 2),
        "budget_mb": budget_mb,
        "available_ram_mb": avail_mb,
        "elapsed_sec": round(time.monotonic() - t0, 3),
    }


def _grep_kv(path: str, pattern: str, default: str = "?") -> str:
    txt = _read_text(path)
    if not txt:
        return default
    m = re.search(pattern, txt, re.M)
    return m.group(1).strip() if m else default


def collect_turbo_report(mc_dir: str = "/opt/minecraft") -> dict:
    """全 6 レイヤーの高速化適用状況をリアルタイム診断"""
    mounts = _read_text("/proc/mounts")
    noatime = any(len(l.split()) >= 4 and l.split()[1] == "/" and "noatime" in l.split()[3] for l in mounts.splitlines())

    scheds = {}
    for dev_path in sorted(glob.glob("/sys/block/nvme*") + glob.glob("/sys/block/sd*")):
        dev = os.path.basename(dev_path)
        s = _read_text(os.path.join(dev_path, "queue", "scheduler"))
        m = re.search(r"\[([^\]]+)\]", s)
        scheds[dev] = m.group(1) if m else s

    start_sh = _read_text(os.path.join(mc_dir, "start-server.sh"))
    props = os.path.join(mc_dir, "server.properties")
    pglobal = os.path.join(mc_dir, "config", "paper-global.yml")
    pworld = os.path.join(mc_dir, "config", "paper-world-defaults.yml")
    puffer = os.path.join(mc_dir, "pufferfish.yml")
    spigot = os.path.join(mc_dir, "spigot.yml")
    geyser = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "config.yml")

    return {
        "cpu_cores": os.cpu_count() or 1,
        "available_ram_mb": get_available_ram_mb(),
        "kernel": {
            "noatime": noatime,
            "block_schedulers": scheds,
            "tcp_cc": _read_text("/proc/sys/net/ipv4/tcp_congestion_control", "?"),
            "udp_rmem_max_mb": round(int(_read_text("/proc/sys/net/core/rmem_max", "0") or 0) / (1024 * 1024), 1),
            "vfs_cache_pressure": _read_text("/proc/sys/vm/vfs_cache_pressure", "?"),
            "thp": _read_text("/sys/kernel/mm/transparent_hugepage/enabled", "?"),
        },
        "jvm": {
            "zgc": "UseZGC" in start_sh,
            "compact_object_headers": "UseCompactObjectHeaders" in start_sh,
            "fast_boot_no_pretouch": not ("UseZGC" in start_sh and "AlwaysPreTouch" in start_sh),
            "simd_vector": "jdk.incubator.vector" in start_sh,
            "segmented_code_cache": "SegmentedCodeCache" in start_sh,
        },
        "storage": {
            "region_file_compression": _grep_kv(props, r"^region-file-compression=(.+)$", "deflate"),
            "sync_chunk_writes": _grep_kv(props, r"^sync-chunk-writes=(.+)$", "?"),
            "network_compression_threshold": _grep_kv(props, r"^network-compression-threshold=(.+)$", "?"),
            "view_distance": _grep_kv(props, r"^view-distance=(.+)$", "?"),
            "simulation_distance": _grep_kv(props, r"^simulation-distance=(.+)$", "?"),
        },
        "engine": {
            "paper_worker_threads": _grep_kv(pglobal, r"^\s*worker-threads:\s*([^\s#]+)", "?"),
            "paper_io_threads": _grep_kv(pglobal, r"^\s*io-threads:\s*([^\s#]+)", "?"),
            "paper_chunk_send_rate": _grep_kv(pglobal, r"^\s*player-max-chunk-send-rate:\s*([^\s#]+)", "?"),
            "paper_region_cache": _grep_kv(pglobal, r"^\s*region-file-cache-size:\s*([^\s#]+)", "?"),
            "paper_redstone": _grep_kv(pworld, r"^\s*redstone-implementation:\s*([^\s#]+)", "?"),
            "paper_hopper_fast": _grep_kv(pworld, r"^\s*disable-move-event:\s*([^\s#]+)", "?"),
            "pufferfish_async_spawn": _grep_kv(puffer, r"^\s*enable-async-mob-spawning:\s*([^\s#]+)", "?"),
            "pufferfish_dab": _grep_kv(puffer, r"dab:\s*\n\s*enabled:\s*([^\s#]+)", "?"),
            "spigot_netty_threads": _grep_kv(spigot, r"^\s*netty-threads:\s*([^\s#]+)", "?"),
            "geyser_compression": _grep_kv(geyser, r"^\s*compression-level:\s*([^\s#]+)", "?"),
        },
    }


def print_report(rep: dict, warm: dict | None = None):
    k = rep["kernel"]
    j = rep["jvm"]
    s = rep["storage"]
    e = rep["engine"]
    print("================================================================")
    print(" 🚀 GCE Hyper Minecraft v4.5 ULTRA 限界高速化ステータス")
    print("================================================================")
    print(f"  [Layer 1 カーネル/NVMe/NET] noatime={'ON' if k['noatime'] else 'OFF'} | BBR={k['tcp_cc']} | UDPバッファ={k['udp_rmem_max_mb']}MB | sched={k['block_schedulers']}")
    print(f"  [Layer 2 DDR5 PageCache]    空きRAM={rep['available_ram_mb']}MB" + (
        f" | 事前常駐={warm['warmed_mb']}MB ({warm['files_warmed']}ファイル / {warm['elapsed_sec']}秒)" if warm else ""
    ))
    print(f"  [Layer 3 Java 25 ULTRA JVM] ZGC={'ON' if j['zgc'] else 'OFF'} | CompactHeaders(JEP519)={'ON' if j['compact_object_headers'] else 'OFF'} | AVX-512 SIMD={'ON' if j['simd_vector'] else 'OFF'} | 高速起動={'ON' if j['fast_boot_no_pretouch'] else 'OFF'}")
    print(f"  [Layer 4 LZ4 チャンク保存]  圧縮={s['region_file_compression']} | sync-writes={s['sync_chunk_writes']} | net-thresh={s['network_compression_threshold']} | view={s['view_distance']}/sim={s['simulation_distance']}")
    print(f"  [Layer 5 Paper/Purpur/Net]  workers={e['paper_worker_threads']} | io={e['paper_io_threads']} | send={e['paper_chunk_send_rate']}/s | cache={e['paper_region_cache']} | netty={e['spigot_netty_threads']} | Geyser圧縮={e['geyser_compression']}")
    print(f"  [Layer 6 Pufferfish/World]  AsyncMobSpawn={e['pufferfish_async_spawn']} | DAB={e['pufferfish_dab']} | Redstone={e['paper_redstone']} | Hopper高速={e['paper_hopper_fast']}")
    print("================================================================")


def main():
    args = sys.argv[1:]
    mc_dir = "/opt/minecraft"
    mode = "apply"
    as_json = False
    i = 0
    while i < len(args):
        if args[i] == "--apply":
            mode = "apply"
        elif args[i] == "--warm-only":
            mode = "warm-only"
        elif args[i] == "--warm-jars":
            mode = "warm-jars"
        elif args[i] == "--report":
            mode = "report"
        elif args[i] == "--json":
            as_json = True
        elif not args[i].startswith("-"):
            mc_dir = args[i]
        i += 1

    warm_res = None
    kernel_res = None
    if mode == "apply":
        kernel_res = apply_kernel_tuning()
        warm_res = warm_page_cache(mc_dir, include_worlds=True)
    elif mode == "warm-only":
        warm_res = warm_page_cache(mc_dir, include_worlds=True)
    elif mode == "warm-jars":
        warm_res = warm_page_cache(mc_dir, include_worlds=False)

    rep = collect_turbo_report(mc_dir)
    if as_json:
        print(json.dumps({"kernel_applied": kernel_res, "warm": warm_res, "report": rep}, ensure_ascii=False, indent=2))
    else:
        print_report(rep, warm=warm_res)


if __name__ == "__main__":
    main()
