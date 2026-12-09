#!/usr/bin/env python3
"""
minecraft-gce v4.7 24時間常駐・ブックマーク可能 統合 Web ポータル (mc-wake / e2-micro 用)
- Cloud Shell を閉じても、東京メイン VM (mc-hyper) が 15分無人停止でスリープ中でも 24時間いつでもアクセス可能
- 256-bit トークン + 30日 HttpOnly/Secure Cookie + 総当たり保護 (429 ロックアウト) + noindex 強化
- 東京 VM 停止中: 1クリック起動・停止 / 高精度リアルタイム課金監視 (停止中ディスク+Wake IP 自動加算) /
  Switch 24h Wake Bot 状態監視・Xbox デバイスコード表示・再接続・再認証
- 東京 VM 稼働中: GCP プライベート VPC 経由で東京フル 8タブ管理パネル (/panel/) をストリーム透過プロキシ
"""
import collections
import hmac
import http.client
import http.cookies
import http.server
import json
import os
import re
import secrets
import shutil
import socket
import socketserver
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

TARGET_PROJECT = os.environ.get("TARGET_PROJECT", "")
TARGET_ZONE = os.environ.get("TARGET_ZONE", "asia-northeast1-b")
TARGET_INSTANCE = os.environ.get("TARGET_INSTANCE", "mc-hyper")
TARGET_PANEL_PORT = int(os.environ.get("TARGET_PANEL_PORT", "8765"))

PORTAL_HOST = os.environ.get("MC_PORTAL_HOST", "127.0.0.1")
PORTAL_PORT = int(os.environ.get("MC_PORTAL_PORT", "8780"))
WAKE_DIR = os.environ.get("MC_WAKE_DIR", "/opt/mc-wake")
PORTAL_TOKEN_FILE = os.environ.get("MC_PORTAL_TOKEN_FILE", os.path.join(WAKE_DIR, "portal.token"))
PORTAL_DOMAIN_FILE = os.environ.get("MC_PORTAL_DOMAIN_FILE", os.path.join(WAKE_DIR, "portal.domain"))
PORTAL_UI_PATH = os.environ.get("MC_PORTAL_UI", os.path.join(os.path.dirname(os.path.abspath(__file__)), "mc-wake-portal-ui.html"))
BILLING_CACHE_FILE = os.environ.get("MC_BILLING_CACHE_FILE", os.path.join(WAKE_DIR, "billing_cache.json"))
XBOX_LOG_PATH = os.environ.get("MC_WAKE_XBOX_LOG", "/var/log/mc-wake-xbox.log")
COOKIE_MAX_AGE = 30 * 24 * 3600  # 30日

HOURS_PER_MONTH = 730.0
TOKYO_VM_RATES: dict[str, tuple[float, float]] = {
    "c4d-standard-2": (0.1214, 0.0524),
    "c4d-standard-4": (0.2427, 0.1049),
    "c4d-standard-8": (0.4854, 0.2097),
    "c4d-standard-16": (0.9708, 0.4194),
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
SKU_RATES = {
    "hyperdisk_balanced_gb_mo": 0.100,
    "hyperdisk_balanced_free_iops": 3000,
    "hyperdisk_balanced_iops_mo": 0.006,
    "hyperdisk_balanced_free_mbps": 140,
    "hyperdisk_balanced_mbps_mo": 0.048,
    "pd_ssd_gb_mo": 0.204,
    "pd_balanced_gb_mo": 0.120,
    "pd_standard_gb_mo": 0.052,
    "external_ip_in_use_hr": 0.005,
    "static_ip_unused_hr": 0.010,
    "wake_gw_ipv4_hr": 0.005,
    "egress_tokyo_per_gb": 0.120,
}

RE_DEVICE_CODE = re.compile(r"open the page\s+(https?://\S+)\s+and enter the code\s+([A-Z0-9-]+)", re.IGNORECASE)
RE_AUTH_TAG = re.compile(r"Successfully authenticated as\s+(.+?)\s+\((\d+)\)")

HOP_BY_HOP = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailers", "transfer-encoding", "upgrade",
}

_cache_lock = threading.Lock()
_vm_cache: dict[str, Any] = {"ts": 0.0, "data": None}
_disk_cache: dict[str, Any] = {"ts": 0.0, "data": None}
_static_ip_cache: dict[str, Any] = {"ts": 0.0, "val": False}
_self_ip_cache: dict[str, Any] = {"ts": 0.0, "val": ""}
_last_action_ts: dict[str, float] = {"start": 0.0, "stop": 0.0}


def atomic_write_text(path: str, text: str, mode: int = 0o600) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    if parent:
        os.makedirs(parent, exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}.{threading.get_ident()}"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def load_or_create_token() -> str:
    env_tok = os.environ.get("MC_PORTAL_TOKEN", "").strip()
    if env_tok:
        return env_tok
    if os.path.exists(PORTAL_TOKEN_FILE):
        try:
            tok = open(PORTAL_TOKEN_FILE, encoding="utf-8").read().strip()
            if len(tok) >= 16:
                return tok
        except OSError:
            pass
    tok = secrets.token_urlsafe(32)
    try:
        atomic_write_text(PORTAL_TOKEN_FILE, tok + "\n", mode=0o600)
    except OSError:
        pass
    return tok


PORTAL_TOKEN = load_or_create_token()


class AuthRateLimiter:
    """総当たり対策: 同一IPから5分間に10回認証失敗で15分間ロック (429)"""

    def __init__(self, max_fails: int = 10, window_sec: float = 300.0, lock_sec: float = 900.0):
        self.max_fails = max_fails
        self.window_sec = window_sec
        self.lock_sec = lock_sec
        self._lock = threading.Lock()
        self._fails: dict[str, collections.deque[float]] = {}
        self._locked_until: dict[str, float] = {}

    def is_blocked(self, ip: str, now: float | None = None) -> tuple[bool, int]:
        t = time.time() if now is None else now
        with self._lock:
            until = self._locked_until.get(ip, 0.0)
            if until > t:
                return True, max(1, int(until - t))
            if ip in self._locked_until:
                del self._locked_until[ip]
            return False, 0

    def record_failure(self, ip: str, now: float | None = None) -> tuple[bool, int]:
        t = time.time() if now is None else now
        with self._lock:
            # メモリ上限保護
            if len(self._fails) > 2048:
                self._fails.clear()
                self._locked_until.clear()
            dq = self._fails.setdefault(ip, collections.deque())
            cutoff = t - self.window_sec
            while dq and dq[0] < cutoff:
                dq.popleft()
            dq.append(t)
            if len(dq) >= self.max_fails:
                self._locked_until[ip] = t + self.lock_sec
                dq.clear()
                return True, int(self.lock_sec)
            return False, 0

    def record_success(self, ip: str) -> None:
        with self._lock:
            self._fails.pop(ip, None)
            self._locked_until.pop(ip, None)


RATE_LIMITER = AuthRateLimiter()


def _gce_metadata(subpath: str, timeout: float = 2.0) -> str:
    req = urllib.request.Request(
        f"http://metadata.google.internal/computeMetadata/v1/{subpath}",
        headers={"Metadata-Flavor": "Google"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read().decode("utf-8", errors="ignore").strip()


def get_gce_access_token() -> str:
    data = json.loads(_gce_metadata("instance/service-accounts/default/token", timeout=3.0))
    return data["access_token"]


def get_self_external_ip() -> str:
    now = time.time()
    with _cache_lock:
        if _self_ip_cache["val"] and (now - _self_ip_cache["ts"]) < 60.0:
            return _self_ip_cache["val"]
    try:
        ip = _gce_metadata("instance/network-interfaces/0/access-configs/0/external-ip", timeout=2.0)
    except Exception:
        ip = ""
    if ip:
        with _cache_lock:
            _self_ip_cache.update({"ts": now, "val": ip})
    return ip


def get_portal_domain() -> str:
    env_dom = os.environ.get("MC_PORTAL_DOMAIN", "").strip()
    if env_dom:
        return env_dom
    if os.path.exists(PORTAL_DOMAIN_FILE):
        try:
            d = open(PORTAL_DOMAIN_FILE, encoding="utf-8").read().strip()
            if d:
                return d
        except OSError:
            pass
    ip = get_self_external_ip()
    return f"{ip.replace('.', '-')}.sslip.io" if ip else ""


def describe_tokyo_vm(force_refresh: bool = False) -> dict[str, Any]:
    now = time.time()
    with _cache_lock:
        if not force_refresh and _vm_cache["data"] is not None and (now - _vm_cache["ts"]) < 3.0:
            return dict(_vm_cache["data"])

    base = {
        "project": TARGET_PROJECT,
        "zone": TARGET_ZONE,
        "instance": TARGET_INSTANCE,
        "status": "UNKNOWN",
        "machine_type": "c4d-standard-4",
        "external_ip": "",
        "internal_ip": "",
        "is_spot": False,
        "disk_name": TARGET_INSTANCE,
        "creation_timestamp": "",
        "error": "",
    }
    if not TARGET_PROJECT or not TARGET_INSTANCE:
        base["error"] = "TARGET_PROJECT または TARGET_INSTANCE が未設定です"
        return base

    try:
        token = get_gce_access_token()
        url = (
            f"https://compute.googleapis.com/compute/v1/projects/{TARGET_PROJECT}"
            f"/zones/{TARGET_ZONE}/instances/{TARGET_INSTANCE}"
        )
        req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(req, timeout=5) as resp:
            obj = json.loads(resp.read().decode("utf-8"))
        mt = str(obj.get("machineType", "")).rsplit("/", 1)[-1] or "c4d-standard-4"
        sched = obj.get("scheduling", {})
        is_spot = sched.get("provisioningModel") == "SPOT" or bool(sched.get("preemptible", False))
        net0 = (obj.get("networkInterfaces") or [{}])[0]
        internal_ip = str(net0.get("networkIP", "") or "")
        ext_ip = ""
        try:
            ext_ip = str((net0.get("accessConfigs") or [{}])[0].get("natIP", "") or "")
        except Exception:
            ext_ip = ""
        disk_name = TARGET_INSTANCE
        for dk in obj.get("disks") or []:
            if dk.get("boot") and dk.get("source"):
                disk_name = str(dk["source"]).rsplit("/", 1)[-1]
                break
        base.update({
            "status": str(obj.get("status", "UNKNOWN")),
            "machine_type": mt,
            "external_ip": ext_ip,
            "internal_ip": internal_ip,
            "is_spot": is_spot,
            "disk_name": disk_name,
            "creation_timestamp": str(obj.get("creationTimestamp", "")),
        })
        with _cache_lock:
            _vm_cache.update({"ts": time.time(), "data": dict(base)})
    except Exception as e:
        base["error"] = str(e)
    return base


def describe_tokyo_disk(disk_name: str = "", force_refresh: bool = False) -> dict[str, Any]:
    now = time.time()
    with _cache_lock:
        if not force_refresh and _disk_cache["data"] is not None and (now - _disk_cache["ts"]) < 60.0:
            return dict(_disk_cache["data"])

    dk_name = disk_name or TARGET_INSTANCE
    fallback = {
        "disk_name": dk_name,
        "disk_type": "hyperdisk-balanced",
        "disk_size_gb": 40,
        "disk_iops": 3000,
        "disk_throughput": 140,
    }
    if not TARGET_PROJECT or not dk_name:
        return fallback
    try:
        token = get_gce_access_token()
        url = (
            f"https://compute.googleapis.com/compute/v1/projects/{TARGET_PROJECT}"
            f"/zones/{TARGET_ZONE}/disks/{dk_name}"
        )
        req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(req, timeout=5) as resp:
            obj = json.loads(resp.read().decode("utf-8"))
        dt = str(obj.get("type", "")).rsplit("/", 1)[-1] or "hyperdisk-balanced"
        res = {
            "disk_name": dk_name,
            "disk_type": dt,
            "disk_size_gb": int(obj.get("sizeGb") or 40),
            "disk_iops": int(obj.get("provisionedIops") or (3000 if dt == "hyperdisk-balanced" else 0)),
            "disk_throughput": int(obj.get("provisionedThroughput") or (140 if dt == "hyperdisk-balanced" else 0)),
        }
        with _cache_lock:
            _disk_cache.update({"ts": time.time(), "data": dict(res)})
        return res
    except Exception:
        return fallback


def check_tokyo_static_ip(force_refresh: bool = False) -> bool:
    now = time.time()
    with _cache_lock:
        if not force_refresh and (now - _static_ip_cache["ts"]) < 60.0:
            return bool(_static_ip_cache["val"])
    if not TARGET_PROJECT or not TARGET_ZONE:
        return False
    region = TARGET_ZONE.rsplit("-", 1)[0]
    try:
        token = get_gce_access_token()
        url = (
            f"https://compute.googleapis.com/compute/v1/projects/{TARGET_PROJECT}"
            f"/regions/{region}/addresses/{TARGET_INSTANCE}-ip"
        )
        req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(req, timeout=4) as resp:
            exists = resp.status == 200
    except Exception:
        exists = False
    with _cache_lock:
        _static_ip_cache.update({"ts": time.time(), "val": exists})
    return exists


def check_tokyo_panel_ready(internal_ip: str) -> bool:
    if not internal_ip:
        return False
    try:
        conn = http.client.HTTPConnection(internal_ip, TARGET_PANEL_PORT, timeout=1.8)
        conn.request("GET", "/api/healthz", headers={"X-MC-Token": PORTAL_TOKEN})
        resp = conn.getresponse()
        _ = resp.read()
        conn.close()
        return resp.status == 200
    except Exception:
        return False


def start_tokyo_vm() -> dict[str, Any]:
    now = time.time()
    with _cache_lock:
        if now - _last_action_ts["start"] < 12.0:
            return {"ok": True, "message": "起動リクエストを送信済みです。そのままお待ちください..."}
        _last_action_ts["start"] = now
        _vm_cache["ts"] = 0.0

    token = get_gce_access_token()
    url = (
        f"https://compute.googleapis.com/compute/v1/projects/{TARGET_PROJECT}"
        f"/zones/{TARGET_ZONE}/instances/{TARGET_INSTANCE}/start"
    )
    req = urllib.request.Request(
        url,
        data=b"{}",
        method="POST",
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        _ = resp.read()
    return {"ok": True, "message": f"🚀 東京サーバー ({TARGET_INSTANCE}) を起動しています！約 25〜45 秒で接続＆フル管理パネルが開きます。"}


def stop_tokyo_vm() -> dict[str, Any]:
    now = time.time()
    with _cache_lock:
        if now - _last_action_ts["stop"] < 10.0:
            return {"ok": True, "message": "安全停止処理を実行中です..."}
        _last_action_ts["stop"] = now
        _vm_cache["ts"] = 0.0

    vm = describe_tokyo_vm(force_refresh=True)
    # 1) 東京 mc-panel が応答可能ならワールド全保存＋課金台帳保存＋poweroff を最優先で実行
    if vm.get("status") == "RUNNING" and vm.get("internal_ip"):
        try:
            # 停止前に最新の課金台帳をキャッシュ同期
            fetch_tokyo_billing_and_cache(vm["internal_ip"])
            conn = http.client.HTTPConnection(vm["internal_ip"], TARGET_PANEL_PORT, timeout=4.0)
            payload = json.dumps({"poweroff_now": True}).encode("utf-8")
            conn.request(
                "POST",
                "/api/timer",
                body=payload,
                headers={"Content-Type": "application/json", "X-MC-Token": PORTAL_TOKEN},
            )
            resp = conn.getresponse()
            _ = resp.read()
            conn.close()
            if resp.status == 200:
                return {"ok": True, "method": "graceful_panel", "message": "⏻ 全ワールドを安全保存して東京サーバーを停止しています（CPU/RAM 課金ストップ）"}
        except Exception:
            pass

    # 2) パネル未応答時は GCE Compute API instances.stop (vm-shutdown.sh 経由で安全保存停止)
    token = get_gce_access_token()
    url = (
        f"https://compute.googleapis.com/compute/v1/projects/{TARGET_PROJECT}"
        f"/zones/{TARGET_ZONE}/instances/{TARGET_INSTANCE}/stop"
    )
    req = urllib.request.Request(
        url,
        data=b"{}",
        method="POST",
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        _ = resp.read()
    return {"ok": True, "method": "gce_api", "message": f"⏻ GCE API 経由で東京サーバー ({TARGET_INSTANCE}) を停止しています..."}


def set_tokyo_disk_mode(mode: str) -> dict[str, Any]:
    vm = describe_tokyo_vm()
    dk = describe_tokyo_disk(vm.get("disk_name", TARGET_INSTANCE), force_refresh=True)
    if not str(dk.get("disk_type", "")).startswith("hyperdisk"):
        return {"ok": False, "message": f"現在のディスク種別 ({dk.get('disk_type')}) は Hyperdisk ではありません。"}
    iops, tp = (3000, 140) if mode == "eco" else (10000, 500)
    token = get_gce_access_token()
    url = (
        f"https://compute.googleapis.com/compute/v1/projects/{TARGET_PROJECT}"
        f"/zones/{TARGET_ZONE}/disks/{dk['disk_name']}"
    )
    body = json.dumps({"provisionedIops": iops, "provisionedThroughput": tp}).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=body,
        method="PATCH",
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=12) as resp:
        _ = resp.read()
    with _cache_lock:
        _disk_cache["ts"] = 0.0
    label = "無料ベースライン (3000 IOPS / 140 MB/s)" if mode == "eco" else "高負荷モード (10000 IOPS / 500 MB/s)"
    return {"ok": True, "message": f"💾 Hyperdisk を {label} へ変更しました！"}


# ------------------------------------------------------------------------------
# 24時間リアルタイム高精度課金 (稼働中: 東京実測 / 停止中: キャッシュ + 停止中実費自動加算)
# ------------------------------------------------------------------------------
def vm_hourly_rate(machine_type: str, is_spot: bool = False) -> float:
    if machine_type in TOKYO_VM_RATES:
        od, sp = TOKYO_VM_RATES[machine_type]
        return sp if is_spot else od
    m = re.search(r"-(\d+)$", machine_type)
    vcpu = int(m.group(1)) if m else 4
    base = vcpu * 0.0607
    return round(base * (0.43 if is_spot else 1.0), 4)


def disk_monthly_breakdown(hw: dict[str, Any]) -> dict[str, float]:
    dt = str(hw.get("disk_type", "hyperdisk-balanced"))
    gb = float(hw.get("disk_size_gb", 40))
    cap_mo = iops_mo = tp_mo = 0.0
    if dt == "hyperdisk-balanced":
        cap_mo = gb * SKU_RATES["hyperdisk_balanced_gb_mo"]
        extra_iops = max(0, int(hw.get("disk_iops", 3000)) - SKU_RATES["hyperdisk_balanced_free_iops"])
        extra_tp = max(0, int(hw.get("disk_throughput", 140)) - SKU_RATES["hyperdisk_balanced_free_mbps"])
        iops_mo = extra_iops * SKU_RATES["hyperdisk_balanced_iops_mo"]
        tp_mo = extra_tp * SKU_RATES["hyperdisk_balanced_mbps_mo"]
    elif dt == "pd-ssd":
        cap_mo = gb * SKU_RATES["pd_ssd_gb_mo"]
    elif dt == "pd-balanced":
        cap_mo = gb * SKU_RATES["pd_balanced_gb_mo"]
    else:
        cap_mo = gb * SKU_RATES["pd_standard_gb_mo"]
    tot = cap_mo + iops_mo + tp_mo
    return {
        "capacity_mo": round(cap_mo, 4),
        "iops_mo": round(iops_mo, 4),
        "throughput_mo": round(tp_mo, 4),
        "total_mo": round(tot, 4),
        "total_hr": round(tot / HOURS_PER_MONTH, 6),
    }


def fetch_tokyo_billing_and_cache(internal_ip: str) -> dict[str, Any] | None:
    if not internal_ip:
        return None
    try:
        conn = http.client.HTTPConnection(internal_ip, TARGET_PANEL_PORT, timeout=2.5)
        conn.request("GET", "/api/billing", headers={"X-MC-Token": PORTAL_TOKEN})
        resp = conn.getresponse()
        raw = resp.read()
        conn.close()
        if resp.status == 200:
            data = json.loads(raw.decode("utf-8"))
            data["cached_at"] = int(time.time())
            data["source"] = "tokyo_live"
            try:
                atomic_write_text(BILLING_CACHE_FILE, json.dumps(data, ensure_ascii=False, indent=2), mode=0o600)
            except OSError:
                pass
            return data
    except Exception:
        pass
    return None


def project_sleeping_billing(
    cached: dict[str, Any] | None,
    vm_info: dict[str, Any],
    disk_info: dict[str, Any],
    has_static_ip: bool = False,
    now: int | None = None,
) -> dict[str, Any]:
    """東京 VM 停止中でも 1秒精度でディスク・Wake IP 累積消費額と残高を正確に算出"""
    now_ts = int(time.time()) if now is None else int(now)

    hw = {
        "machine_type": vm_info.get("machine_type") or "c4d-standard-4",
        "zone": vm_info.get("zone") or TARGET_ZONE,
        "is_spot": bool(vm_info.get("is_spot", False)),
        "disk_type": disk_info.get("disk_type") or "hyperdisk-balanced",
        "disk_size_gb": int(disk_info.get("disk_size_gb") or 40),
        "disk_iops": int(disk_info.get("disk_iops") or 3000),
        "disk_throughput": int(disk_info.get("disk_throughput") or 140),
        "has_static_ip": bool(has_static_ip),
        "has_wake_gw": True,
        "meta_synced": True,
    }
    dm = disk_monthly_breakdown(hw)
    vm_hr = vm_hourly_rate(hw["machine_type"], hw["is_spot"])
    run_ip_hr = SKU_RATES["external_ip_in_use_hr"]
    stop_ip_hr = SKU_RATES["static_ip_unused_hr"] if hw["has_static_ip"] else 0.0
    wake_hr = SKU_RATES["wake_gw_ipv4_hr"]

    running_total_hr = vm_hr + dm["total_hr"] + run_ip_hr + wake_hr
    stopped_total_hr = dm["total_hr"] + stop_ip_hr + wake_hr
    extra_disk_mo = dm["iops_mo"] + dm["throughput_mo"]
    extra_disk_90d = extra_disk_mo * (90.0 / 30.4167)

    if cached and isinstance(cached, dict) and "breakdown" in cached:
        out = json.loads(json.dumps(cached))
        jpy = float(out.get("usd_jpy_rate") or 152.0)
        credit_total = float(out.get("credit_total_usd") or 300.0)
        cached_at = int(out.get("cached_at") or out.get("timestamp") or now_ts)
        delta_sec = max(0, now_ts - cached_at)
        delta_hr = delta_sec / 3600.0

        cap_add = delta_hr * (dm["capacity_mo"] / HOURS_PER_MONTH)
        iops_add = delta_hr * (dm["iops_mo"] / HOURS_PER_MONTH)
        tp_add = delta_hr * (dm["throughput_mo"] / HOURS_PER_MONTH)
        ip_add = delta_hr * stop_ip_hr
        wake_add = delta_hr * wake_hr
        delta_usd = cap_add + iops_add + tp_add + ip_add + wake_add

        bd = out["breakdown"]
        bd["disk_capacity_usd"] = round(float(bd.get("disk_capacity_usd", 0.0)) + cap_add, 6)
        bd["disk_iops_usd"] = round(float(bd.get("disk_iops_usd", 0.0)) + iops_add, 6)
        bd["disk_throughput_usd"] = round(float(bd.get("disk_throughput_usd", 0.0)) + tp_add, 6)
        bd["ip_usd"] = round(float(bd.get("ip_usd", 0.0)) + ip_add, 6)
        bd["wake_gw_usd"] = round(float(bd.get("wake_gw_usd", 0.0)) + wake_add, 6)
        bd["total_stopped_hours"] = round(float(bd.get("total_stopped_hours", 0.0)) + delta_hr, 2)

        total_usd = max(0.0, float(out.get("total_usd", 0.0)) + delta_usd)
        rem_usd = max(0.0, credit_total - total_usd)
        out["hardware"] = hw
        out["total_usd"] = round(total_usd, 4)
        out["total_jpy"] = round(total_usd * jpy, 1)
        out["remaining_usd"] = round(rem_usd, 4)
        out["remaining_jpy"] = round(rem_usd * jpy, 0)
        out["used_pct"] = round(min(100.0, (total_usd / max(0.01, credit_total)) * 100.0), 2)
        out["session_usd"] = 0.0
        out["session_jpy"] = 0.0
        out["session_running_sec"] = 0
        out["rates"] = {
            "vm_hr_usd": round(vm_hr, 4),
            "disk_mo_usd": round(dm["total_mo"], 2),
            "disk_hr_usd": round(dm["total_hr"], 5),
            "running_total_hr_usd": round(running_total_hr, 4),
            "running_total_hr_jpy": round(running_total_hr * jpy, 1),
            "stopped_total_hr_usd": round(stopped_total_hr, 5),
            "stopped_total_mo_usd": round(stopped_total_hr * HOURS_PER_MONTH, 2),
            "stopped_total_mo_jpy": round(stopped_total_hr * HOURS_PER_MONTH * jpy, 0),
            "extra_disk_90d_savings_usd": round(extra_disk_90d, 2),
            "extra_disk_90d_savings_jpy": round(extra_disk_90d * jpy, 0),
        }
        tr = out.get("trial") or {}
        if tr.get("start_epoch"):
            end_ep = int(tr["start_epoch"]) + 90 * 86400
            days_left = max(0.0, (end_ep - now_ts) / 86400.0)
            tr["days_left"] = round(days_left, 1)
            fixed_rem = stopped_total_hr * days_left * 24.0
            playable_hrs = max(0.0, (rem_usd - fixed_rem) / max(0.01, vm_hr + run_ip_hr + 0.015))
            tr["playable_hours_left"] = round(playable_hrs, 1)
            tr["playable_hours_per_day_left"] = round(playable_hrs / max(1.0, days_left), 1)
            out["trial"] = tr
        out["source"] = "wake_projected"
        out["sleeping_delta_usd"] = round(delta_usd, 5)
        out["cached_age_sec"] = delta_sec
        return out

    # キャッシュ未取得時: ライブ GCE VM/Disk メタデータから初期ベースラインを構築
    jpy = 152.0
    credit_total = 300.0
    start_iso = time.strftime("%Y-%m-%d", time.localtime(now_ts))
    end_iso = time.strftime("%Y-%m-%d", time.localtime(now_ts + 90 * 86400))
    forecasts = []
    for hpd in (1, 2, 4, 6, 8, 12, 24):
        run_h = hpd * 90.0
        stop_h = (24.0 - hpd) * 90.0
        tot90 = run_h * (running_total_hr + 0.015) + stop_h * stopped_total_hr
        forecasts.append({
            "hours_per_day": hpd,
            "total_90d_usd": round(tot90, 2),
            "total_90d_jpy": round(tot90 * jpy, 0),
            "fits_in_300": tot90 <= credit_total,
        })
    fixed_90d = stopped_total_hr * 90.0 * 24.0
    playable = max(0.0, (credit_total - fixed_90d) / max(0.01, vm_hr + run_ip_hr + 0.015))
    return {
        "timestamp": now_ts,
        "source": "gce_metadata_baseline",
        "usd_jpy_rate": jpy,
        "credit_total_usd": credit_total,
        "hardware": hw,
        "total_usd": 0.0,
        "total_jpy": 0.0,
        "remaining_usd": credit_total,
        "remaining_jpy": round(credit_total * jpy, 0),
        "used_pct": 0.0,
        "session_usd": 0.0,
        "session_jpy": 0.0,
        "session_running_sec": 0,
        "session_egress_mb": 0.0,
        "rates": {
            "vm_hr_usd": round(vm_hr, 4),
            "disk_mo_usd": round(dm["total_mo"], 2),
            "disk_hr_usd": round(dm["total_hr"], 5),
            "running_total_hr_usd": round(running_total_hr, 4),
            "running_total_hr_jpy": round(running_total_hr * jpy, 1),
            "stopped_total_hr_usd": round(stopped_total_hr, 5),
            "stopped_total_mo_usd": round(stopped_total_hr * HOURS_PER_MONTH, 2),
            "stopped_total_mo_jpy": round(stopped_total_hr * HOURS_PER_MONTH * jpy, 0),
            "extra_disk_90d_savings_usd": round(extra_disk_90d, 2),
            "extra_disk_90d_savings_jpy": round(extra_disk_90d * jpy, 0),
        },
        "breakdown": {
            "compute_usd": 0.0,
            "disk_capacity_usd": 0.0,
            "disk_iops_usd": 0.0,
            "disk_throughput_usd": 0.0,
            "ip_usd": 0.0,
            "egress_usd": 0.0,
            "egress_gb": 0.0,
            "wake_gw_usd": 0.0,
            "total_running_hours": 0.0,
            "total_stopped_hours": 0.0,
        },
        "trial": {
            "start_epoch": now_ts,
            "start_iso": start_iso,
            "end_iso": end_iso,
            "days_elapsed": 0.0,
            "days_left": 90.0,
            "playable_hours_left": round(playable, 1),
            "playable_hours_per_day_left": round(playable / 90.0, 1),
        },
        "forecasts_90d": forecasts,
        "sessions": [],
        "cached_age_sec": 0,
    }


def get_billing_summary(vm_info: dict[str, Any]) -> dict[str, Any]:
    if vm_info.get("status") == "RUNNING" and vm_info.get("internal_ip"):
        live = fetch_tokyo_billing_and_cache(vm_info["internal_ip"])
        if live is not None:
            return live
    cached = None
    if os.path.exists(BILLING_CACHE_FILE):
        try:
            cached = json.loads(open(BILLING_CACHE_FILE, encoding="utf-8").read())
        except Exception:
            cached = None
    dk = describe_tokyo_disk(vm_info.get("disk_name", TARGET_INSTANCE))
    has_static = check_tokyo_static_ip()
    return project_sleeping_billing(cached, vm_info, dk, has_static_ip=has_static)


def _billing_sync_loop() -> None:
    """東京 VM 稼働中のみ 60秒ごとに課金台帳をキャッシュ同期 (GET のため無人タイマーは絶対にリセットされない)"""
    while True:
        try:
            vm = describe_tokyo_vm()
            if vm.get("status") == "RUNNING" and vm.get("internal_ip"):
                fetch_tokyo_billing_and_cache(vm["internal_ip"])
        except Exception:
            pass
        time.sleep(60)


# ------------------------------------------------------------------------------
# 24時間 Switch / Wake-on-Join ステータス監視 & 制御
# ------------------------------------------------------------------------------
def _svc_state(name: str) -> str:
    try:
        r = subprocess.run(["systemctl", "is-active", name], capture_output=True, text=True, timeout=3)
        return r.stdout.strip() or "inactive"
    except Exception:
        return "unknown"


def _read_tail(path: str, max_bytes: int = 32_768) -> str:
    if not os.path.exists(path):
        return ""
    try:
        sz = os.path.getsize(path)
        with open(path, "rb") as f:
            if sz > max_bytes:
                f.seek(sz - max_bytes)
            return f.read().decode("utf-8", errors="replace")
    except OSError:
        return ""


def get_wake_gateway_status() -> dict[str, Any]:
    proxy_st = _svc_state("mc-wake-proxy.service")
    xbox_st = _svc_state("mc-wake-xbox.service")
    tail = _read_tail(XBOX_LOG_PATH, 32_768)
    lines = [ln for ln in tail.splitlines()[-40:]]

    gamertag = ""
    m_tags = list(RE_AUTH_TAG.finditer(tail))
    if m_tags:
        gamertag = m_tags[-1].group(1).strip()

    state = "stopped" if xbox_st != "active" else "initializing"
    device_url = ""
    device_code = ""
    if xbox_st == "active":
        # 最新のイベント順で判定
        last_ok = tail.rfind("Creation of Xbox LIVE session was successful!")
        m_codes = list(RE_DEVICE_CODE.finditer(tail))
        last_code_pos = m_codes[-1].start() if m_codes else -1
        if last_ok >= 0 and last_ok >= last_code_pos:
            state = "online"
        elif m_codes:
            state = "awaiting_auth"
            device_url = m_codes[-1].group(1)
            device_code = m_codes[-1].group(2)

    cache_exists = os.path.exists(os.path.join(WAKE_DIR, "cache")) or os.path.exists(os.path.join(WAKE_DIR, "cache.json"))
    return {
        "proxy_service": proxy_st,
        "xbox_service": xbox_st,
        "xbox_state": state,
        "gamertag": gamertag,
        "device_url": device_url,
        "device_code": device_code,
        "cached": cache_exists,
        "wake_ip": get_self_external_ip(),
        "portal_domain": get_portal_domain(),
        "recent_logs": lines[-25:],
    }


def run_wake_action(action: str) -> dict[str, Any]:
    if action == "restart_xbox":
        subprocess.run(["systemctl", "restart", "mc-wake-xbox.service"], check=False, timeout=15)
        return {"ok": True, "message": "🔄 24時間 Switch Bot (MCXboxBroadcast) を再接続しました！"}
    if action == "reauth_xbox":
        for p in (os.path.join(WAKE_DIR, "cache"), os.path.join(WAKE_DIR, "cache.json")):
            if os.path.isdir(p):
                shutil.rmtree(p, ignore_errors=True)
            elif os.path.isfile(p):
                try:
                    os.unlink(p)
                except OSError:
                    pass
        subprocess.run(["systemctl", "restart", "mc-wake-xbox.service"], check=False, timeout=15)
        return {"ok": True, "message": "🔑 Xbox 認証キャッシュを消去して再認証を開始しました（約10〜20秒後に新コードが表示されます）"}
    if action == "restart_proxy":
        subprocess.run(["systemctl", "restart", "mc-wake-proxy.service"], check=False, timeout=15)
        return {"ok": True, "message": "🔄 Wake-on-Join シグナリングプロキシを再起動しました！"}
    raise ValueError(f"不明なアクション: {action}")


# ------------------------------------------------------------------------------
# HTTP サーバー & ストリーム透過リバースプロキシ (/panel/* -> 東京 8765)
# ------------------------------------------------------------------------------
class ThreadedHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class WakePortalHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _client_ip(self) -> str:
        peer = self.client_address[0] if self.client_address else "unknown"
        if peer in ("127.0.0.1", "::1"):
            xff = self.headers.get("X-Forwarded-For", "").strip()
            if xff:
                return xff.split(",")[0].strip()
        return peer

    def _is_https(self) -> bool:
        if os.environ.get("MC_PORTAL_SECURE_COOKIE", "").strip() == "1":
            return True
        return self.headers.get("X-Forwarded-Proto", "").lower() == "https"

    def _cookie_header(self, value: str, max_age: int = COOKIE_MAX_AGE) -> str:
        sec = "; Secure" if self._is_https() else ""
        return f"mc_panel_token={value}; HttpOnly; SameSite=Lax; Path=/; Max-Age={max_age}{sec}"

    def _add_security_headers(self, frame_opts: str = "DENY") -> None:
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", frame_opts)
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Robots-Tag", "noindex, nofollow")
        self.send_header("Cache-Control", "no-store")

    def _send_json(self, obj: Any, status: int = 200, extra_headers: dict[str, str] | None = None):
        raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self._add_security_headers()
        self.send_header("Content-Length", str(len(raw)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(raw)

    def _send_html(self, html: str, status: int = 200, extra_headers: dict[str, str] | None = None, frame_opts: str = "DENY"):
        raw = html.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self._add_security_headers(frame_opts=frame_opts)
        self.send_header("Content-Length", str(len(raw)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(raw)

    def _send_redirect(self, location: str, extra_headers: dict[str, str] | None = None):
        self.send_response(302)
        self.send_header("Location", location)
        self._add_security_headers()
        self.send_header("Content-Length", "0")
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()

    def _extract_token(self, qs: dict[str, list[str]]) -> tuple[str, bool]:
        hdr = self.headers.get("X-MC-Token", "").strip()
        if hdr:
            return hdr, False
        if "token" in qs and qs["token"]:
            return qs["token"][0].strip(), True
        raw_cookie = self.headers.get("Cookie", "")
        if raw_cookie:
            c = http.cookies.SimpleCookie()
            try:
                c.load(raw_cookie)
                if "mc_panel_token" in c:
                    return c["mc_panel_token"].value.strip(), False
            except Exception:
                pass
        return "", False

    def _verify_auth(self, qs: dict[str, list[str]]) -> tuple[bool, bool, bool, int]:
        """(authed, from_query, blocked, retry_after)"""
        ip = self._client_ip()
        blocked, retry = RATE_LIMITER.is_blocked(ip)
        if blocked:
            return False, False, True, retry
        tok, from_query = self._extract_token(qs)
        if not tok:
            return False, False, False, 0
        if hmac.compare_digest(tok, PORTAL_TOKEN):
            RATE_LIMITER.record_success(ip)
            return True, from_query, False, 0
        # 無効なトークン提示のみ失敗カウント
        now_blocked, retry = RATE_LIMITER.record_failure(ip)
        return False, from_query, now_blocked, retry

    def _read_body(self, max_bytes: int = 2_000_000) -> bytes:
        length = int(self.headers.get("Content-Length", "0") or 0)
        if length <= 0 or length > max_bytes:
            return b""
        return self.rfile.read(length)

    def _proxy_to_tokyo(self, method: str, sub_path: str, query: str) -> None:
        vm = describe_tokyo_vm()
        internal_ip = vm.get("internal_ip", "")
        status = vm.get("status", "UNKNOWN")
        is_api = sub_path.startswith("/api/")

        if status != "RUNNING" or not internal_ip:
            if is_api:
                self._send_json({"error": "東京メインサーバーは現在スリープ中または起動中です", "sleeping": True, "vm_status": status}, status=503)
            else:
                self._send_html(self._sleeping_panel_html(status), status=503)
            return

        target_path = sub_path + (f"?{query}" if query else "")
        body = self._read_body(max_bytes=4_000_000) if method in ("POST", "PUT", "PATCH") else b""

        conn = None
        try:
            conn = http.client.HTTPConnection(internal_ip, TARGET_PANEL_PORT, timeout=30)
            fwd_hdrs = {
                k: v for k, v in self.headers.items()
                if k.lower() not in HOP_BY_HOP and k.lower() not in ("host", "cookie", "content-length")
            }
            fwd_hdrs["Host"] = f"{internal_ip}:{TARGET_PANEL_PORT}"
            fwd_hdrs["X-MC-Token"] = PORTAL_TOKEN
            fwd_hdrs["X-Forwarded-Prefix"] = "/panel"
            fwd_hdrs["Connection"] = "close"
            if body:
                fwd_hdrs["Content-Length"] = str(len(body))
            conn.request(method, target_path, body=body if body else None, headers=fwd_hdrs)
            resp = conn.getresponse()

            self.send_response(resp.status, resp.reason)
            for hk, hv in resp.getheaders():
                low = hk.lower()
                if low in HOP_BY_HOP or low in ("set-cookie", "x-frame-options"):
                    continue
                self.send_header(hk, hv)
            self.send_header("X-Robots-Tag", "noindex, nofollow")
            self.send_header("Connection", "close")
            self.end_headers()

            # OOM 防止: 巨大バックアップ DL も 64 KiB チャンクでストリーム転送
            while True:
                chunk = resp.read(65536)
                if not chunk:
                    break
                self.wfile.write(chunk)
        except Exception:
            if is_api:
                self._send_json({"error": "東京メインパネルの応答を待機中です（起動直後または停止中）", "sleeping": True, "vm_status": status}, status=503)
            else:
                self._send_html(self._sleeping_panel_html(status), status=503)
        finally:
            if conn is not None:
                try:
                    conn.close()
                except Exception:
                    pass

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        if path == "/robots.txt":
            raw = b"User-agent: *\nDisallow: /\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return

        if path == "/portal/api/healthz":
            self._send_json({"ok": True, "version": "4.7", "role": "wake-portal"})
            return

        authed, from_query, blocked, retry = self._verify_auth(qs)
        if blocked:
            self._send_json(
                {"error": f"認証失敗が多すぎます。{retry} 秒後に再試行してください。"},
                status=429,
                extra_headers={"Retry-After": str(retry)},
            )
            return

        # クエリトークン付き初回アクセス -> Cookie 保存して URL からトークンを即座に消去 (履歴・スクショ漏洩防止)
        if authed and from_query:
            clean_dest = "/panel/" if path.startswith("/panel") else "/"
            self._send_redirect(clean_dest, extra_headers={"Set-Cookie": self._cookie_header(PORTAL_TOKEN)})
            return

        if path in ("/", "/index.html"):
            if not authed:
                self._send_html(self._login_html(), status=200)
                return
            if os.path.exists(PORTAL_UI_PATH):
                self._send_html(open(PORTAL_UI_PATH, encoding="utf-8").read(), status=200)
            else:
                self._send_html("<h1>mc-wake-portal-ui.html not found</h1>", status=500)
            return

        if not authed:
            if path.startswith("/portal/api/") or path.startswith("/panel/api/"):
                self._send_json({"error": "認証が必要です"}, status=401)
            else:
                self._send_redirect("/")
            return

        if path == "/panel":
            self._send_redirect("/panel/")
            return

        if path.startswith("/panel/"):
            sub = path[len("/panel"):]
            if not sub:
                sub = "/"
            self._proxy_to_tokyo("GET", sub, parsed.query)
            return

        try:
            if path == "/portal/api/status":
                force = (qs.get("force") or ["0"])[0] == "1"
                vm = describe_tokyo_vm(force_refresh=force)
                dk = describe_tokyo_disk(vm.get("disk_name", TARGET_INSTANCE), force_refresh=force)
                panel_ready = check_tokyo_panel_ready(vm["internal_ip"]) if vm.get("status") == "RUNNING" else False
                bill = get_billing_summary(vm)
                wake = get_wake_gateway_status()
                self._send_json({
                    "version": "4.7",
                    "timestamp": int(time.time()),
                    "vm": vm,
                    "disk": dk,
                    "panel_ready": panel_ready,
                    "billing": bill,
                    "wake": wake,
                })
                return

            self._send_json({"error": "Not found"}, status=404)
        except Exception as e:
            self._send_json({"error": str(e)}, status=500)

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        # ログイン処理 (フォーム / JSON 両対応)
        if path == "/portal/login":
            ip = self._client_ip()
            blocked, retry = RATE_LIMITER.is_blocked(ip)
            if blocked:
                self._send_json({"error": f"認証ロック中です ({retry}秒後に再試行)"}, status=429, extra_headers={"Retry-After": str(retry)})
                return
            raw = self._read_body(max_bytes=16_384)
            ctype = self.headers.get("Content-Type", "").lower()
            cand = ""
            is_form = "application/x-www-form-urlencoded" in ctype
            if is_form:
                form = urllib.parse.parse_qs(raw.decode("utf-8", errors="ignore"))
                cand = (form.get("token") or [""])[0].strip()
            else:
                try:
                    cand = str(json.loads(raw.decode("utf-8") or "{}").get("token", "")).strip()
                except Exception:
                    cand = ""

            if cand and hmac.compare_digest(cand, PORTAL_TOKEN):
                RATE_LIMITER.record_success(ip)
                ck = self._cookie_header(PORTAL_TOKEN)
                if is_form:
                    self._send_redirect("/", extra_headers={"Set-Cookie": ck})
                else:
                    self._send_json({"ok": True}, extra_headers={"Set-Cookie": ck})
                return
            now_blocked, retry = RATE_LIMITER.record_failure(ip)
            if is_form:
                msg = f"認証失敗が多すぎます。{retry}秒後に再試行してください。" if now_blocked else "アクセストークンが一致しません。"
                self._send_html(self._login_html(error_msg=msg), status=429 if now_blocked else 401)
            else:
                self._send_json({"error": "トークンが一致しません"}, status=429 if now_blocked else 401)
            return

        if path == "/portal/logout":
            self._send_json({"ok": True, "message": "ログアウトしました"}, extra_headers={"Set-Cookie": self._cookie_header("", max_age=0)})
            return

        authed, _, blocked, retry = self._verify_auth(qs)
        if blocked:
            self._send_json({"error": f"認証ロック中 ({retry}秒後に再試行)"}, status=429, extra_headers={"Retry-After": str(retry)})
            return
        if not authed:
            self._send_json({"error": "認証が必要です"}, status=401)
            return

        if path.startswith("/panel/"):
            sub = path[len("/panel"):]
            self._proxy_to_tokyo("POST", sub, parsed.query)
            return

        try:
            body = json.loads(self._read_body().decode("utf-8") or "{}")
            if path == "/portal/api/vm/start":
                self._send_json(start_tokyo_vm())
                return
            if path == "/portal/api/vm/stop":
                self._send_json(stop_tokyo_vm())
                return
            if path == "/portal/api/disk":
                mode = str(body.get("mode", "eco"))
                if mode not in ("eco", "boost"):
                    self._send_json({"error": "mode は eco または boost を指定してください"}, status=400)
                    return
                self._send_json(set_tokyo_disk_mode(mode))
                return
            if path == "/portal/api/wake-action":
                act = str(body.get("action", ""))
                self._send_json(run_wake_action(act))
                return
            self._send_json({"error": "Not found"}, status=404)
        except Exception as e:
            self._send_json({"error": str(e)}, status=500)

    def _login_html(self, error_msg: str = "") -> str:
        err_html = f'<div class="err">{error_msg}</div>' if error_msg else ""
        return f"""<!DOCTYPE html><html lang="ja"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex,nofollow">
<meta name="theme-color" content="#090d1a">
<title>⚡ GCE Hyper Minecraft 24h ポータル</title>
<style>
body{{margin:0;min-height:100vh;display:grid;place-items:center;background:#090d1a;color:#e8eefc;font-family:system-ui,-apple-system,sans-serif;padding:16px}}
.box{{width:min(430px,100%);background:#151f38;border:1px solid #243356;border-radius:18px;padding:28px;box-shadow:0 24px 60px rgba(0,0,0,.55)}}
h1{{margin:0 0 8px;font-size:20px}}
p{{color:#93a4c8;font-size:13px;line-height:1.6;margin:0 0 14px}}
input{{width:100%;box-sizing:border-box;padding:12px 14px;border-radius:10px;border:1px solid #334155;background:#090d1a;color:#fff;font-family:ui-monospace,monospace;font-size:14px;margin-bottom:12px}}
input:focus{{outline:none;border-color:#38bdf8}}
button{{width:100%;padding:12px;border-radius:10px;border:none;background:#22c55e;color:#042412;font-weight:800;cursor:pointer;font-size:15px}}
.err{{background:rgba(239,68,68,.16);border:1px solid rgba(239,68,68,.5);color:#fca5a5;padding:10px 12px;border-radius:10px;font-size:13px;margin-bottom:12px}}
.note{{margin-top:14px;font-size:12px;color:#64748b}}
</style></head><body><div class="box">
<h1>⚡ Minecraft 24h 管理ポータル</h1>
<p>アクセストークンを入力してログインしてください。一度ログインすると同じ端末では 30 日間自動で開きます。</p>
{err_html}
<form method="POST" action="/portal/login">
<input type="password" name="token" placeholder="アクセストークンを貼り付け" required autofocus autocomplete="current-password">
<button type="submit">ログイン</button>
</form>
<div class="note">※ トークン確認: Cloud Shell で <code>bash mc-gce.sh portal</code></div>
</div></body></html>"""

    def _sleeping_panel_html(self, vm_status: str) -> str:
        starting = vm_status in ("PROVISIONING", "STAGING", "RUNNING")
        title = "🚀 東京サーバー起動中..." if starting else "💤 東京メインサーバーはスリープ中です"
        desc = (
            "東京 Zen 5 サーバーのフル管理パネルを起動準備しています。数秒後に自動で再読み込みします..."
            if starting
            else "15分無人自動停止により CPU/RAM 課金は完全に止まっています。24h ポータルから 1タップで起動できます！"
        )
        auto_js = "setTimeout(()=>location.reload(), 4000);" if starting else ""
        return f"""<!DOCTYPE html><html lang="ja"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex,nofollow">
<title>{title}</title>
<style>
body{{margin:0;min-height:100vh;display:grid;place-items:center;background:#090d1a;color:#e8eefc;font-family:system-ui,sans-serif;padding:16px}}
.box{{width:min(460px,100%);background:#151f38;border:1px solid #243356;border-radius:18px;padding:28px;text-align:center}}
h1{{margin:0 0 10px;font-size:20px}}
p{{color:#93a4c8;font-size:14px;line-height:1.6}}
.row{{display:flex;gap:10px;justify-content:center;flex-wrap:wrap;margin-top:18px}}
a,button{{padding:11px 18px;border-radius:10px;font-weight:700;font-size:14px;text-decoration:none;border:none;cursor:pointer}}
.ok{{background:#22c55e;color:#042412}}
.pri{{background:#38bdf8;color:#041524}}
</style></head><body><div class="box">
<h1>{title}</h1>
<p>{desc}</p>
<div class="row">
  <a href="/" class="pri">🏠 24h ポータルに戻る</a>
  {'' if starting else '<button class="ok" onclick="wake()">🚀 今すぐ東京サーバーを起動</button>'}
</div>
</div>
<script>
async function wake(){{
  const r = await fetch('/portal/api/vm/start', {{method:'POST', credentials:'same-origin', headers:{{'Content-Type':'application/json'}}, body:'{{}}'}});
  if(r.ok) location.href = '/';
}}
{auto_js}
</script></body></html>"""


def main():
    os.makedirs(WAKE_DIR, exist_ok=True)
    threading.Thread(target=_billing_sync_loop, daemon=True).start()
    print(
        f"[PORTAL] 24時間常駐 Web ポータル起動: http://{PORTAL_HOST}:{PORTAL_PORT} "
        f"(target={TARGET_PROJECT}/{TARGET_ZONE}/{TARGET_INSTANCE}:{TARGET_PANEL_PORT})",
        flush=True,
    )
    httpd = ThreadedHTTPServer((PORTAL_HOST, PORTAL_PORT), WakePortalHandler)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
