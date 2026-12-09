#!/usr/bin/env python3
"""
minecraft-gce v4.6 高精度リアルタイム課金・クレジット追跡エンジン
- 2026年12月 東京リージョン (asia-northeast1) GCE 公式 SKU 単価ベース
- 秒単位の稼働時間 + 停止中ギャップ時間 + 実ディスク構成 (容量/超過IOPS/超過帯域) +
  実外部 IP + /proc/net/dev 実測下り通信量 (Egress) + 24h Wake GW を合算
- 永続台帳 (/var/lib/mc-billing.json) で再起動を跨いで累計を正確に保持
- GCP 公式請求画面との $0.00 誤差校正 (calibration) & 90日間シミュレーション対応
"""
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from typing import Any

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)
import mc_lib as lib  # noqa: E402

LEDGER_FILE = "/var/lib/mc-billing.json"
META_SYNC_FILE = "/etc/mc-billing-meta.json"
HOURS_PER_MONTH = 730.0

# 2026年12月 東京 (asia-northeast1) オンデマンド / Spot 時間単価 (USD/hour)
TOKYO_VM_RATES: dict[str, tuple[float, float]] = {
    # machine_type: (on_demand_usd_hr, spot_usd_hr)
    "c4d-standard-2": (0.1214, 0.0524),
    "c4d-standard-4": (0.2427, 0.1049),
    "c4d-standard-8": (0.4854, 0.2097),
    "c4d-standard-16": (0.9708, 0.4194),
    "c4d-highcpu-8": (0.3712, 0.1604),
    "c4d-highmem-8": (0.6396, 0.2764),
    "c4-standard-2": (0.1305, 0.0548),
    "c4-standard-4": (0.2610, 0.1096),
    "c4-standard-8": (0.5220, 0.2192),
    "c3d-standard-4": (0.2288, 0.0915),
    "c3d-standard-8": (0.4576, 0.1830),
    "c3-standard-4": (0.2468, 0.0987),
    "c3-standard-8": (0.4936, 0.1974),
    "c2-standard-4": (0.2612, 0.0888),
    "c2-standard-8": (0.5224, 0.1776),
    "n2-standard-2": (0.1228, 0.0491),
    "n2-standard-4": (0.2456, 0.0982),
    "n2-standard-8": (0.4912, 0.1965),
    "e2-micro": (0.0108, 0.0038),
    "e2-standard-2": (0.0856, 0.0257),
    "e2-standard-4": (0.1712, 0.0514),
    "e2-standard-8": (0.3424, 0.0993),
}

# 東京 (asia-northeast1) ストレージ・IP・ネットワーク SKU 単価 (2026年12月)
SKU_RATES = {
    "hyperdisk_balanced_gb_mo": 0.100,        # USD / GiB・月
    "hyperdisk_balanced_free_iops": 3000,     # 無料ベースライン IOPS
    "hyperdisk_balanced_iops_mo": 0.006,      # USD / 超過IOPS・月 (東京補正込)
    "hyperdisk_balanced_free_mbps": 140,      # 無料ベースライン スループット (MB/s)
    "hyperdisk_balanced_mbps_mo": 0.048,      # USD / 超過MB/s・月 (東京補正込)
    "pd_ssd_gb_mo": 0.204,                    # USD / GiB・月 (pd-ssd フォールバック時)
    "pd_balanced_gb_mo": 0.120,
    "pd_standard_gb_mo": 0.052,
    "external_ip_in_use_hr": 0.005,           # 稼働中 外部IPv4 (USD/時間)
    "static_ip_unused_hr": 0.010,             # 停止中 予約済み固定IPv4 (USD/時間)
    "wake_gw_ipv4_hr": 0.005,                 # 24h Wake GW (e2-micro 常時無料枠 + IPv4 $0.005/h)
    "egress_tokyo_per_gb": 0.120,             # インターネット下り通信 (Premium Tier 東京 USD/GiB)
}


def _read_text(path: str, default: str = "") -> str:
    try:
        with open(path, encoding="utf-8", errors="ignore") as f:
            return f.read().strip()
    except OSError:
        return default


def _gce_meta(subpath: str, default: str = "") -> str:
    try:
        req = urllib.request.Request(
            f"http://metadata.google.internal/computeMetadata/v1/{subpath}",
            headers={"Metadata-Flavor": "Google"},
        )
        with urllib.request.urlopen(req, timeout=1.5) as r:
            return r.read().decode("utf-8", errors="ignore").strip()
    except Exception:
        return default


def get_boot_id() -> str:
    bid = _read_text("/proc/sys/kernel/random/boot_id")
    return bid or "local-boot"


def get_uptime_seconds() -> float:
    txt = _read_text("/proc/uptime")
    if txt:
        try:
            return max(0.0, float(txt.split()[0]))
        except (ValueError, IndexError):
            pass
    return 0.0


def get_external_tx_bytes() -> int:
    """外部向け NIC の累計送信バイト数 (/proc/net/dev から lo / docker / veth を除外)"""
    total = 0
    txt = _read_text("/proc/net/dev")
    for line in txt.splitlines()[2:]:
        if ":" not in line:
            continue
        iface, rest = line.split(":", 1)
        iface = iface.strip()
        if iface == "lo" or iface.startswith(("docker", "veth", "br-", "virbr")):
            continue
        cols = rest.split()
        if len(cols) >= 9:
            try:
                total += int(cols[8])  # transmit bytes
            except ValueError:
                pass
    return total


def detect_root_disk_gb() -> int:
    try:
        st = os.statvfs("/")
        gb = round((st.f_blocks * st.f_frsize) / (1024 ** 3))
        return max(10, int(gb))
    except OSError:
        return 40


def load_synced_meta() -> dict[str, Any]:
    """Cloud Shell (mc-gce.sh) から同期された実 GCE ディスク/IP/Wake メタデータを読込"""
    if os.path.exists(META_SYNC_FILE):
        try:
            with open(META_SYNC_FILE, encoding="utf-8") as f:
                data = json.load(f)
                if isinstance(data, dict):
                    return data
        except Exception:
            pass
    return {}


def detect_runtime_hw() -> dict[str, Any]:
    """GCE メタデータ + 同期済みディスク/IP情報から正確な課金パラメータを取得"""
    synced = load_synced_meta()
    mt = synced.get("machine_type") or ""
    if not mt:
        raw_mt = _gce_meta("instance/machine-type")
        mt = raw_mt.rsplit("/", 1)[-1] if raw_mt else "c4d-standard-8"
    is_spot = synced.get("is_spot")
    if is_spot is None:
        preempt = _gce_meta("instance/scheduling/preemptible", "FALSE").upper()
        is_spot = preempt == "TRUE"

    zone = synced.get("zone") or (_gce_meta("instance/zone").rsplit("/", 1)[-1] if _gce_meta("instance/zone") else "asia-northeast1-b")
    default_dt = "hyperdisk-balanced" if mt.startswith(("c4-", "c4d-", "c4a-", "n4-")) else "pd-ssd"
    disk_type = synced.get("disk_type") or default_dt
    disk_size_gb = int(synced.get("disk_size_gb") or detect_root_disk_gb())
    disk_iops = int(synced.get("disk_iops") or (3000 if disk_type == "hyperdisk-balanced" else 0))
    disk_throughput = int(synced.get("disk_throughput") or (140 if disk_type == "hyperdisk-balanced" else 0))
    has_static_ip = bool(synced.get("has_static_ip", False))
    has_wake_gw = bool(synced.get("has_wake_gw", False))

    return {
        "machine_type": mt,
        "zone": zone,
        "is_spot": bool(is_spot),
        "disk_type": disk_type,
        "disk_size_gb": disk_size_gb,
        "disk_iops": disk_iops,
        "disk_throughput": disk_throughput,
        "has_static_ip": has_static_ip,
        "has_wake_gw": has_wake_gw,
        "meta_synced": bool(synced),
    }


def vm_hourly_rate(machine_type: str, is_spot: bool = False) -> float:
    if machine_type in TOKYO_VM_RATES:
        od, sp = TOKYO_VM_RATES[machine_type]
        return sp if is_spot else od
    # 未登録マシンは vCPU 数から近似
    m = re.search(r"-(\d+)$", machine_type)
    vcpu = int(m.group(1)) if m else 8
    base = vcpu * 0.0607  # c4d 東京 1 vCPU あたり
    return round(base * (0.43 if is_spot else 1.0), 4)


def disk_monthly_breakdown(hw: dict[str, Any]) -> dict[str, float]:
    dt = hw["disk_type"]
    gb = float(hw["disk_size_gb"])
    cap_mo = 0.0
    iops_mo = 0.0
    tp_mo = 0.0
    if dt == "hyperdisk-balanced":
        cap_mo = gb * SKU_RATES["hyperdisk_balanced_gb_mo"]
        extra_iops = max(0, int(hw["disk_iops"]) - SKU_RATES["hyperdisk_balanced_free_iops"])
        extra_tp = max(0, int(hw["disk_throughput"]) - SKU_RATES["hyperdisk_balanced_free_mbps"])
        iops_mo = extra_iops * SKU_RATES["hyperdisk_balanced_iops_mo"]
        tp_mo = extra_tp * SKU_RATES["hyperdisk_balanced_mbps_mo"]
    elif dt == "pd-ssd":
        cap_mo = gb * SKU_RATES["pd_ssd_gb_mo"]
    elif dt == "pd-balanced":
        cap_mo = gb * SKU_RATES["pd_balanced_gb_mo"]
    else:
        cap_mo = gb * SKU_RATES["pd_standard_gb_mo"]
    return {
        "capacity_mo": round(cap_mo, 4),
        "iops_mo": round(iops_mo, 4),
        "throughput_mo": round(tp_mo, 4),
        "total_mo": round(cap_mo + iops_mo + tp_mo, 4),
        "total_hr": round((cap_mo + iops_mo + tp_mo) / HOURS_PER_MONTH, 6),
    }


def _default_created_epoch(now: int) -> int:
    # 既存 VM 導入時の大まかな作成時刻を /opt/minecraft/eula.txt や /var/log/mc-startup.log から推定
    candidates = [
        "/opt/minecraft/eula.txt",
        "/var/log/mc-startup.log",
        "/opt/minecraft/server.jar",
    ]
    earliest = now
    for p in candidates:
        if os.path.exists(p):
            try:
                mt = int(os.path.getmtime(p))
                if 1700000000 < mt < earliest:
                    earliest = mt
            except OSError:
                pass
    return earliest


def _load_ledger_unlocked(now: int) -> dict[str, Any]:
    if os.path.exists(LEDGER_FILE):
        try:
            with open(LEDGER_FILE, encoding="utf-8") as f:
                data = json.load(f)
                if isinstance(data, dict) and "totals" in data:
                    return data
        except Exception:
            pass

    created = _default_created_epoch(now)
    uptime = get_uptime_seconds()
    boot_start = max(created, int(now - uptime))
    return {
        "version": 1,
        "created_epoch": created,
        "trial_start_epoch": created,
        "credit_total_usd": 300.0,
        "usd_jpy_rate": 152.0,
        "calibration_offset_usd": 0.0,
        "calibration_note": "",
        "totals": {
            "running_sec": 0.0,
            "stopped_sec": max(0.0, float(boot_start - created)),
            "compute_usd": 0.0,
            "disk_capacity_usd": 0.0,
            "disk_iops_usd": 0.0,
            "disk_throughput_usd": 0.0,
            "ip_usd": 0.0,
            "wake_gw_usd": 0.0,
            "egress_gb": 0.0,
            "egress_usd": 0.0,
        },
        "current_session": {
            "boot_id": get_boot_id(),
            "start_epoch": boot_start,
            "last_seen_epoch": boot_start,
            "last_tx_bytes": 0,
            "running_sec": 0.0,
            "tx_bytes": 0,
            "compute_usd": 0.0,
            "disk_capacity_usd": 0.0,
            "disk_iops_usd": 0.0,
            "disk_throughput_usd": 0.0,
            "ip_usd": 0.0,
            "wake_gw_usd": 0.0,
            "egress_usd": 0.0,
        },
        "sessions": [],
        "initial_stopped_accounted": False,
    }


def _save_ledger_unlocked(ledger: dict[str, Any]):
    os.makedirs(os.path.dirname(LEDGER_FILE), exist_ok=True)
    lib.atomic_write(LEDGER_FILE, json.dumps(ledger, ensure_ascii=False, indent=2) + "\n")


def _accrue_disk_and_bg(totals: dict[str, Any], sec: float, hw: dict[str, Any], stopped: bool):
    if sec <= 0:
        return
    hrs = sec / 3600.0
    dm = disk_monthly_breakdown(hw)
    totals["disk_capacity_usd"] += (dm["capacity_mo"] / HOURS_PER_MONTH) * hrs
    totals["disk_iops_usd"] += (dm["iops_mo"] / HOURS_PER_MONTH) * hrs
    totals["disk_throughput_usd"] += (dm["throughput_mo"] / HOURS_PER_MONTH) * hrs
    if stopped:
        totals["stopped_sec"] += sec
        if hw["has_static_ip"]:
            totals["ip_usd"] += SKU_RATES["static_ip_unused_hr"] * hrs
    if hw["has_wake_gw"]:
        totals["wake_gw_usd"] += SKU_RATES["wake_gw_ipv4_hr"] * hrs


def tick_ledger(now: int | None = None, hw_override: dict[str, Any] | None = None, boot_id_override: str | None = None, uptime_override: float | None = None, tx_bytes_override: int | None = None) -> dict[str, Any]:
    """現在時刻までの課金を秒単位で台帳へ厳密反映し、詳細サマリーを返す"""
    now = int(time.time()) if now is None else int(now)
    hw = hw_override if hw_override is not None else detect_runtime_hw()
    bid = boot_id_override if boot_id_override is not None else get_boot_id()
    uptime = float(get_uptime_seconds() if uptime_override is None else uptime_override)
    cur_tx = int(get_external_tx_bytes() if tx_bytes_override is None else tx_bytes_override)

    with lib.file_lock("billing", timeout=10.0):
        ledger = _load_ledger_unlocked(now)
        totals = ledger["totals"]
        sess = ledger["current_session"]

        # 初回台帳作成前に VM が停止していた期間があれば 1 回だけディスク課金を計上
        if not ledger.get("initial_stopped_accounted", True):
            init_stop = float(totals.get("stopped_sec", 0.0))
            totals["stopped_sec"] = 0.0
            _accrue_disk_and_bg(totals, init_stop, hw, stopped=True)
            ledger["initial_stopped_accounted"] = True

        # 別ブート (= 停止→再起動) を検知したら前回セッションを確定し、停止中ギャップ課金を加算
        if sess.get("boot_id") != bid:
            prev_last = int(sess.get("last_seen_epoch") or sess.get("start_epoch") or now)
            prev_total_usd = (
                sess.get("compute_usd", 0.0)
                + sess.get("disk_capacity_usd", 0.0)
                + sess.get("disk_iops_usd", 0.0)
                + sess.get("disk_throughput_usd", 0.0)
                + sess.get("ip_usd", 0.0)
                + sess.get("wake_gw_usd", 0.0)
                + sess.get("egress_usd", 0.0)
            )
            if sess.get("running_sec", 0.0) > 0:
                ledger["sessions"].append({
                    "start_epoch": int(sess.get("start_epoch", prev_last)),
                    "end_epoch": prev_last,
                    "running_sec": round(float(sess.get("running_sec", 0.0)), 1),
                    "egress_mb": round(float(sess.get("tx_bytes", 0)) / (1024 * 1024), 2),
                    "total_usd": round(prev_total_usd, 6),
                    "machine_type": hw["machine_type"],
                })
                ledger["sessions"] = ledger["sessions"][-30:]

            boot_start = max(prev_last, int(now - uptime))
            gap_sec = max(0.0, float(boot_start - prev_last))
            _accrue_disk_and_bg(totals, gap_sec, hw, stopped=True)

            sess = {
                "boot_id": bid,
                "start_epoch": boot_start,
                "last_seen_epoch": boot_start,
                "last_tx_bytes": 0,
                "running_sec": 0.0,
                "tx_bytes": 0,
                "compute_usd": 0.0,
                "disk_capacity_usd": 0.0,
                "disk_iops_usd": 0.0,
                "disk_throughput_usd": 0.0,
                "ip_usd": 0.0,
                "wake_gw_usd": 0.0,
                "egress_usd": 0.0,
            }
            ledger["current_session"] = sess

        # 現在セッションの増分を秒単位で加算
        prev_seen = int(sess.get("last_seen_epoch") or now)
        dt_sec = max(0.0, float(now - prev_seen))
        # 初回起動直後など uptime > sess.running_sec の場合は不足分も補完
        if sess.get("running_sec", 0.0) == 0.0 and uptime > dt_sec:
            dt_sec = uptime

        if dt_sec > 0:
            hrs = dt_sec / 3600.0
            vm_hr = vm_hourly_rate(hw["machine_type"], hw["is_spot"])
            dm = disk_monthly_breakdown(hw)
            c_comp = vm_hr * hrs
            c_dcap = (dm["capacity_mo"] / HOURS_PER_MONTH) * hrs
            c_diops = (dm["iops_mo"] / HOURS_PER_MONTH) * hrs
            c_dtp = (dm["throughput_mo"] / HOURS_PER_MONTH) * hrs
            c_ip = SKU_RATES["external_ip_in_use_hr"] * hrs
            c_wake = (SKU_RATES["wake_gw_ipv4_hr"] * hrs) if hw["has_wake_gw"] else 0.0

            totals["running_sec"] += dt_sec
            totals["compute_usd"] += c_comp
            totals["disk_capacity_usd"] += c_dcap
            totals["disk_iops_usd"] += c_diops
            totals["disk_throughput_usd"] += c_dtp
            totals["ip_usd"] += c_ip
            totals["wake_gw_usd"] += c_wake

            sess["running_sec"] = float(sess.get("running_sec", 0.0)) + dt_sec
            sess["compute_usd"] = float(sess.get("compute_usd", 0.0)) + c_comp
            sess["disk_capacity_usd"] = float(sess.get("disk_capacity_usd", 0.0)) + c_dcap
            sess["disk_iops_usd"] = float(sess.get("disk_iops_usd", 0.0)) + c_diops
            sess["disk_throughput_usd"] = float(sess.get("disk_throughput_usd", 0.0)) + c_dtp
            sess["ip_usd"] = float(sess.get("ip_usd", 0.0)) + c_ip
            sess["wake_gw_usd"] = float(sess.get("wake_gw_usd", 0.0)) + c_wake

        prev_tx = int(sess.get("last_tx_bytes", 0))
        tx_delta = max(0, cur_tx - prev_tx) if cur_tx >= prev_tx else cur_tx
        if tx_delta > 0:
            gb_delta = tx_delta / (1024 ** 3)
            c_eg = gb_delta * SKU_RATES["egress_tokyo_per_gb"]
            totals["egress_gb"] = float(totals.get("egress_gb", 0.0)) + gb_delta
            totals["egress_usd"] = float(totals.get("egress_usd", 0.0)) + c_eg
            sess["tx_bytes"] = int(sess.get("tx_bytes", 0)) + tx_delta
            sess["egress_usd"] = float(sess.get("egress_usd", 0.0)) + c_eg

        sess["last_tx_bytes"] = cur_tx
        sess["last_seen_epoch"] = now
        _save_ledger_unlocked(ledger)
        return build_summary(ledger, hw, now)


def calibrate(
    actual_spent_usd: float | None = None,
    trial_start_iso: str | None = None,
    usd_jpy_rate: float | None = None,
    credit_total_usd: float | None = None,
    disk_iops: int | None = None,
    disk_throughput: int | None = None,
) -> dict[str, Any]:
    """GCP 公式請求画面の確定額・開始日・為替レートで台帳を精密校正"""
    now = int(time.time())
    summary = tick_ledger(now=now)
    with lib.file_lock("billing", timeout=10.0):
        ledger = _load_ledger_unlocked(now)
        if usd_jpy_rate is not None and 50 <= usd_jpy_rate <= 500:
            ledger["usd_jpy_rate"] = float(usd_jpy_rate)
        if credit_total_usd is not None and 10 <= credit_total_usd <= 10000:
            ledger["credit_total_usd"] = float(credit_total_usd)
        if trial_start_iso:
            try:
                tm = time.strptime(trial_start_iso.strip()[:10], "%Y-%m-%d")
                ledger["trial_start_epoch"] = int(time.mktime(tm))
            except ValueError:
                pass
        if actual_spent_usd is not None and actual_spent_usd >= 0:
            raw_computed = float(summary["raw_computed_usd"])
            ledger["calibration_offset_usd"] = round(float(actual_spent_usd) - raw_computed, 6)
            ledger["calibration_note"] = f"GCP公式額 ${actual_spent_usd:.2f} と同期済 ({time.strftime('%Y-%m-%d %H:%M')})"
        _save_ledger_unlocked(ledger)

    # ディスク IOPS / スループット手動補正も反映
    if disk_iops is not None or disk_throughput is not None:
        synced = load_synced_meta()
        if disk_iops is not None:
            synced["disk_iops"] = max(0, int(disk_iops))
        if disk_throughput is not None:
            synced["disk_throughput"] = max(0, int(disk_throughput))
        os.makedirs(os.path.dirname(META_SYNC_FILE), exist_ok=True)
        lib.atomic_write(META_SYNC_FILE, json.dumps(synced, ensure_ascii=False, indent=2) + "\n")

    return tick_ledger(now=now)


def build_summary(ledger: dict[str, Any], hw: dict[str, Any], now: int) -> dict[str, Any]:
    t = ledger["totals"]
    s = ledger["current_session"]
    jpy = float(ledger.get("usd_jpy_rate", 152.0))
    credit_total = float(ledger.get("credit_total_usd", 300.0))
    offset = float(ledger.get("calibration_offset_usd", 0.0))

    raw_total = (
        float(t["compute_usd"])
        + float(t["disk_capacity_usd"])
        + float(t["disk_iops_usd"])
        + float(t["disk_throughput_usd"])
        + float(t["ip_usd"])
        + float(t["wake_gw_usd"])
        + float(t["egress_usd"])
    )
    total_usd = max(0.0, raw_total + offset)
    remaining_usd = max(0.0, credit_total - total_usd)

    sess_usd = (
        float(s.get("compute_usd", 0.0))
        + float(s.get("disk_capacity_usd", 0.0))
        + float(s.get("disk_iops_usd", 0.0))
        + float(s.get("disk_throughput_usd", 0.0))
        + float(s.get("ip_usd", 0.0))
        + float(s.get("wake_gw_usd", 0.0))
        + float(s.get("egress_usd", 0.0))
    )

    vm_hr = vm_hourly_rate(hw["machine_type"], hw["is_spot"])
    dm = disk_monthly_breakdown(hw)
    running_hr = vm_hr + dm["total_hr"] + SKU_RATES["external_ip_in_use_hr"] + (SKU_RATES["wake_gw_ipv4_hr"] if hw["has_wake_gw"] else 0.0)
    stopped_hr = dm["total_hr"] + (SKU_RATES["static_ip_unused_hr"] if hw["has_static_ip"] else 0.0) + (SKU_RATES["wake_gw_ipv4_hr"] if hw["has_wake_gw"] else 0.0)
    stopped_90d_usd = stopped_hr * 24.0 * 90.0

    # 90日トライアル期限計算
    trial_start = int(ledger.get("trial_start_epoch") or ledger.get("created_epoch") or now)
    trial_end = trial_start + 90 * 86400
    days_left = max(0.0, (trial_end - now) / 86400.0)

    # 残り日数分の停止固定費を除いた、残り純プレイ可能時間
    rem_fixed_usd = stopped_hr * (days_left * 24.0)
    playable_budget = max(0.0, remaining_usd - rem_fixed_usd)
    active_extra_hr = max(0.001, running_hr - stopped_hr)
    playable_hours_left = playable_budget / active_extra_hr

    # 超過 IOPS/帯域を無料ベースラインへ戻した場合の 90日節約額
    extra_disk_90d = (dm["iops_mo"] + dm["throughput_mo"]) * (90.0 / 30.4167)

    # 90日間シミュレーション (1日あたりプレイ時間別)
    forecasts = []
    for hrs_per_day in (1, 2, 4, 6, 12, 24):
        active_h = hrs_per_day * 90.0
        stop_h = (24.0 - hrs_per_day) * 90.0
        egress_est = active_h * 0.08 * SKU_RATES["egress_tokyo_per_gb"]  # ~80MB/h
        cost_90d = active_h * running_hr + stop_h * stopped_hr + egress_est
        forecasts.append({
            "hours_per_day": hrs_per_day,
            "total_90d_usd": round(cost_90d, 2),
            "total_90d_jpy": round(cost_90d * jpy),
            "fits_in_300": cost_90d <= credit_total,
        })

    return {
        "hardware": hw,
        "usd_jpy_rate": jpy,
        "credit_total_usd": credit_total,
        "raw_computed_usd": round(raw_total, 6),
        "calibration_offset_usd": round(offset, 6),
        "calibration_note": ledger.get("calibration_note", ""),
        "total_usd": round(total_usd, 4),
        "total_jpy": round(total_usd * jpy, 1),
        "remaining_usd": round(remaining_usd, 4),
        "remaining_jpy": round(remaining_usd * jpy, 1),
        "used_pct": round(min(100.0, (total_usd / credit_total) * 100.0), 2) if credit_total > 0 else 0.0,
        "session_usd": round(sess_usd, 4),
        "session_jpy": round(sess_usd * jpy, 1),
        "session_running_sec": round(float(s.get("running_sec", 0.0)), 1),
        "session_egress_mb": round(float(s.get("tx_bytes", 0)) / (1024 * 1024), 2),
        "rates": {
            "vm_hr_usd": round(vm_hr, 4),
            "disk_mo_usd": dm["total_mo"],
            "disk_hr_usd": dm["total_hr"],
            "running_total_hr_usd": round(running_hr, 4),
            "running_total_hr_jpy": round(running_hr * jpy, 1),
            "stopped_total_hr_usd": round(stopped_hr, 5),
            "stopped_total_mo_usd": round(stopped_hr * HOURS_PER_MONTH, 2),
            "stopped_90d_usd": round(stopped_90d_usd, 2),
            "extra_disk_90d_savings_usd": round(extra_disk_90d, 2),
            "extra_disk_90d_savings_jpy": round(extra_disk_90d * jpy),
        },
        "breakdown": {
            "compute_usd": round(float(t["compute_usd"]), 4),
            "disk_capacity_usd": round(float(t["disk_capacity_usd"]), 4),
            "disk_iops_usd": round(float(t["disk_iops_usd"]), 4),
            "disk_throughput_usd": round(float(t["disk_throughput_usd"]), 4),
            "ip_usd": round(float(t["ip_usd"]), 4),
            "wake_gw_usd": round(float(t["wake_gw_usd"]), 4),
            "egress_usd": round(float(t["egress_usd"]), 4),
            "egress_gb": round(float(t["egress_gb"]), 4),
            "total_running_hours": round(float(t["running_sec"]) / 3600.0, 2),
            "total_stopped_hours": round(float(t["stopped_sec"]) / 3600.0, 2),
        },
        "trial": {
            "start_iso": time.strftime("%Y-%m-%d", time.localtime(trial_start)),
            "end_iso": time.strftime("%Y-%m-%d", time.localtime(trial_end)),
            "days_left": round(days_left, 1),
            "playable_hours_left": round(playable_hours_left, 1),
            "playable_hours_per_day_left": round(playable_hours_left / max(1.0, days_left), 2),
        },
        "forecasts_90d": forecasts,
        "sessions": list(reversed(ledger.get("sessions", [])))[:20],
    }


def main():
    args = sys.argv[1:]
    if "--json" in args:
        print(json.dumps(tick_ledger(), ensure_ascii=False, indent=2))
    else:
        s = tick_ledger()
        print(f"累計使用額: ${s['total_usd']:.4f} (約 {s['total_jpy']:.1f}円) / 残高: ${s['remaining_usd']:.2f}")
        print(f"今回セッション: ${s['session_usd']:.4f} ({s['session_running_sec']/60:.1f}分 / 下り {s['session_egress_mb']} MB)")
        print(f"稼働単価: ${s['rates']['running_total_hr_usd']:.4f}/h | 停止中固定費: ${s['rates']['stopped_total_mo_usd']:.2f}/月")


if __name__ == "__main__":
    main()
