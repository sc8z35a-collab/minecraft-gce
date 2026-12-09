#!/usr/bin/env python3
"""
minecraft-gce v4 共通コアライブラリ
- 原子的ファイル書込 (tmp -> fsync -> os.replace) & ファイルロック (flock)
- マルチサーバー (最大4並列スロット) レジストリ & ポート管理
- Minecraft Server List Ping (SLP) 高精度プロトコルクライアント
- JAR ZIP 完全性検証 & 構造化 JSONL イベントログ
- CPU / RAM / Hyperdisk / ネットワーク / GCE メタデータ監視
"""
import contextlib
import fcntl
import json
import os
import re
import shutil
import socket
import struct
import subprocess
import time
import urllib.request
import zipfile
from typing import Any

MC_MAIN_DIR = "/opt/minecraft"
MC_INSTANCES_DIR = "/opt/minecraft-instances"
MC_USER = "minecraft"
STATE_DIR = "/run/minecraft"
WATCHDOG_ENV = "/etc/mc-watchdog.env"
EVENTS_LOG = "/var/log/mc-healer-events.jsonl"
SLOTS_REGISTRY = "/etc/mc-slots.json"
PANEL_TOKEN_FILE = "/etc/mc-panel.token"

MAX_SLOTS = 4
BASE_JAVA_PORT = 25565
BASE_BEDROCK_PORT = 19132

VALID_SLOT_ID_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,15}$")

# 東京リージョン (asia-northeast1) 2026年12月 オンデマンド時間単価目安 (USD/h)
MACHINE_HOURLY_USD = {
    "c4d-standard-8": 0.49,
    "c4d-standard-4": 0.245,
    "c4d-standard-2": 0.123,
    "c4-standard-8": 0.51,
    "c4-standard-4": 0.255,
    "c4-standard-2": 0.128,
    "c3d-standard-8": 0.44,
    "c3d-standard-4": 0.22,
    "c3-standard-8": 0.46,
    "c3-standard-4": 0.23,
    "c2-standard-8": 0.47,
    "c2-standard-4": 0.235,
    "n2-standard-8": 0.42,
    "n2-standard-4": 0.21,
}


def ensure_dirs():
    for d in (STATE_DIR, MC_INSTANCES_DIR, os.path.dirname(EVENTS_LOG)):
        try:
            os.makedirs(d, exist_ok=True)
        except OSError:
            pass


@contextlib.contextmanager
def file_lock(lock_name: str, timeout: float = 10.0):
    """flock ベースのプロセス間排他ロック"""
    ensure_dirs()
    lock_path = os.path.join(STATE_DIR, f"{lock_name}.lock")
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o660)
    deadline = time.time() + timeout
    try:
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.time() >= deadline:
                    raise TimeoutError(f"Lock timeout: {lock_name}")
                time.sleep(0.05)
        yield
    finally:
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


def atomic_write(path: str, content: str | bytes, mode: int | None = None, backup: bool = False):
    """クラッシュしてもファイルが破損しない原子的書き込み (temp -> fsync -> os.replace)"""
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    if backup and os.path.exists(path):
        try:
            shutil.copy2(path, path + ".bak")
        except OSError:
            pass
    tmp_path = f"{path}.tmp.{os.getpid()}.{int(time.time() * 1000)}"
    is_bytes = isinstance(content, (bytes, bytearray))
    open_mode = "wb" if is_bytes else "w"
    kwargs = {} if is_bytes else {"encoding": "utf-8"}
    try:
        with open(tmp_path, open_mode, **kwargs) as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
        if mode is not None:
            os.chmod(tmp_path, mode)
        elif os.path.exists(path):
            try:
                os.chmod(tmp_path, os.stat(path).st_mode & 0o777)
            except OSError:
                pass
        os.replace(tmp_path, path)
    finally:
        if os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def log_event(category: str, severity: str, message: str, slot: str = "system", details: dict | None = None):
    """構造化イベントログを /var/log/mc-healer-events.jsonl に追記 (最大500件自動ローテート)"""
    ensure_dirs()
    entry = {
        "ts": int(time.time()),
        "iso": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "category": category,
        "severity": severity,  # info | warn | error | healed
        "slot": slot,
        "message": message,
        "details": details or {},
    }
    line = json.dumps(entry, ensure_ascii=False) + "\n"
    try:
        with file_lock("events", timeout=3.0):
            with open(EVENTS_LOG, "a", encoding="utf-8") as f:
                f.write(line)
            # ファイルサイズ肥大防止 (直近 500 件を保持)
            if os.path.getsize(EVENTS_LOG) > 512_000:
                with open(EVENTS_LOG, "r", encoding="utf-8", errors="replace") as f:
                    lines = f.readlines()[-500:]
                atomic_write(EVENTS_LOG, "".join(lines))
    except Exception:
        pass


def read_events(limit: int = 100) -> list[dict[str, Any]]:
    if not os.path.exists(EVENTS_LOG):
        return []
    out = []
    try:
        with open(EVENTS_LOG, "r", encoding="utf-8", errors="replace") as f:
            lines = f.readlines()[-limit:]
        for line in reversed(lines):
            line = line.strip()
            if not line:
                continue
            try:
                out.append(json.loads(line))
            except json.JSONDecodeError:
                continue
    except OSError:
        pass
    return out


def load_env_file(path: str) -> dict[str, str]:
    env: dict[str, str] = {}
    if not os.path.exists(path):
        return env
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    k, v = line.split("=", 1)
                    env[k.strip()] = v.strip().strip('"').strip("'")
    except OSError:
        pass
    return env


def save_env_file(path: str, data: dict[str, str]):
    lines = [f'{k}="{v}"\n' for k, v in data.items()]
    atomic_write(path, "".join(lines), backup=True)


def get_gce_metadata(subpath: str, default: str = "", timeout: float = 1.5) -> str:
    url = f"http://metadata.google.internal/computeMetadata/v1/{subpath.lstrip('/')}"
    req = urllib.request.Request(url, headers={"Metadata-Flavor": "Google"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.read().decode("utf-8", errors="replace").strip()
    except Exception:
        return default


def get_external_ip() -> str:
    return get_gce_metadata("instance/network-interfaces/0/access-configs/0/external-ip", "")


def get_machine_type() -> str:
    raw = get_gce_metadata("instance/machine-type", "")
    return raw.rsplit("/", 1)[-1] if raw else "unknown"


def get_zone() -> str:
    raw = get_gce_metadata("instance/zone", "")
    return raw.rsplit("/", 1)[-1] if raw else "unknown"


# ------------------------------------------------------------------------------
# マルチサーバー・スロット管理 (Slot 1 = main, Slot 2..4 = 追加並列サーバー)
# ------------------------------------------------------------------------------
def default_main_slot() -> dict[str, Any]:
    return {
        "id": "main",
        "slot_index": 1,
        "dir": MC_MAIN_DIR,
        "java_port": BASE_JAVA_PORT,
        "bedrock_port": BASE_BEDROCK_PORT,
        "tmux_socket": "mc-srv",
        "service": "minecraft.service",
        "primary": True,
    }


def load_slots() -> list[dict[str, Any]]:
    slots = [default_main_slot()]
    if os.path.exists(SLOTS_REGISTRY):
        try:
            data = json.loads(open(SLOTS_REGISTRY, encoding="utf-8").read())
            if isinstance(data, list):
                for item in data:
                    if not isinstance(item, dict) or item.get("id") == "main":
                        continue
                    if os.path.isdir(item.get("dir", "")):
                        slots.append(item)
        except Exception:
            pass
    slots.sort(key=lambda s: int(s.get("slot_index", 99)))
    return slots


def save_slots(slots: list[dict[str, Any]]):
    extras = [s for s in slots if s.get("id") != "main"]
    atomic_write(SLOTS_REGISTRY, json.dumps(extras, ensure_ascii=False, indent=2) + "\n", backup=True)


def get_slot(slot_id: str) -> dict[str, Any] | None:
    for s in load_slots():
        if s["id"] == slot_id:
            return s
    return None


def parse_heap_mb(mc_dir: str) -> int:
    start_sh = os.path.join(mc_dir, "start-server.sh")
    if not os.path.exists(start_sh):
        return 0
    try:
        txt = open(start_sh, encoding="utf-8", errors="replace").read()
        m = re.search(r'HEAP="(\d+)([GMgm])"', txt)
        if m:
            val = int(m.group(1))
            return val * 1024 if m.group(2).upper() == "G" else val
    except OSError:
        pass
    return 0


def set_slot_heap_mb(mc_dir: str, new_mb: int) -> bool:
    start_sh = os.path.join(mc_dir, "start-server.sh")
    if not os.path.exists(start_sh):
        return False
    txt = open(start_sh, encoding="utf-8", errors="replace").read()
    new_label = f"{new_mb // 1024}G" if new_mb % 1024 == 0 and new_mb >= 1024 else f"{new_mb}M"
    new_txt, count = re.subn(r'HEAP="[^"]+"', f'HEAP="{new_label}"', txt, count=1)
    if count > 0 and new_txt != txt:
        atomic_write(start_sh, new_txt, mode=0o755, backup=True)
        return True
    return False


# ------------------------------------------------------------------------------
# Minecraft Server List Ping (SLP) プロトコル
# ------------------------------------------------------------------------------
def pack_varint(val: int) -> bytes:
    out = bytearray()
    while True:
        b = val & 0x7F
        val >>= 7
        if val:
            out.append(b | 0x80)
        else:
            out.append(b)
            break
    return bytes(out)


def read_varint(sock: socket.socket) -> int:
    num = 0
    for i in range(5):
        b = sock.recv(1)
        if not b:
            raise EOFError("unexpected EOF")
        byte = b[0]
        num |= (byte & 0x7F) << (7 * i)
        if not (byte & 0x80):
            return num
    raise ValueError("VarInt too big")


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("unexpected EOF")
        buf.extend(chunk)
    return bytes(buf)


def query_slp(host: str = "127.0.0.1", port: int = 25565, timeout: float = 2.5) -> dict[str, Any] | None:
    """SLP でオンライン人数・最大人数・レイテンシ・MOTD・バージョンを取得。未応答時は None"""
    t0 = time.monotonic()
    try:
        with socket.create_connection((host, port), timeout=timeout) as s:
            s.settimeout(timeout)
            host_b = host.encode("utf-8")
            handshake = (
                pack_varint(0x00)
                + pack_varint(767)
                + pack_varint(len(host_b))
                + host_b
                + struct.pack(">H", port)
                + pack_varint(1)
            )
            s.sendall(pack_varint(len(handshake)) + handshake)
            s.sendall(b"\x01\x00")
            _pkt_len = read_varint(s)
            pkt_id = read_varint(s)
            if pkt_id != 0x00:
                return None
            str_len = read_varint(s)
            payload = recv_exact(s, str_len).decode("utf-8", errors="replace")
            data = json.loads(payload)
            latency_ms = round((time.monotonic() - t0) * 1000, 1)
            players_obj = data.get("players") or {}
            sample = [p.get("name", "") for p in (players_obj.get("sample") or []) if isinstance(p, dict) and p.get("name")]
            desc = data.get("description", "")
            if isinstance(desc, dict):
                motd = str(desc.get("text", ""))
                if not motd and isinstance(desc.get("extra"), list):
                    motd = "".join(str(x.get("text", "")) if isinstance(x, dict) else str(x) for x in desc["extra"])
            else:
                motd = str(desc)
            return {
                "online": int(players_obj.get("online", 0)),
                "max": int(players_obj.get("max", 20)),
                "players": sample,
                "version": str((data.get("version") or {}).get("name", "")),
                "motd": motd.strip(),
                "latency_ms": latency_ms,
            }
    except Exception:
        return None


# ------------------------------------------------------------------------------
# JAR / 設定 / プロセス / アクティビティユーティリティ
# ------------------------------------------------------------------------------
def verify_jar_integrity(jar_path: str, min_bytes: int = 10_000) -> tuple[bool, str]:
    """JAR の存在・サイズ・ZIP 中央ディレクトリ・CRC 完全性検査"""
    if not os.path.exists(jar_path):
        return False, "ファイルが存在しません"
    size = os.path.getsize(jar_path)
    if size < min_bytes:
        return False, f"ファイルサイズ異常 ({size} bytes)"
    try:
        with open(jar_path, "rb") as f:
            if f.read(4) != b"PK\x03\x04":
                return False, "ZIP/JAR ヘッダ不正"
        with zipfile.ZipFile(jar_path, "r") as zf:
            bad = zf.testzip()
            if bad is not None:
                return False, f"破損エントリ検出: {bad}"
            if len(zf.namelist()) < 2:
                return False, "空の JAR アーカイブ"
        return True, "OK"
    except Exception as e:
        return False, f"ZIP 検証例外: {e}"


def touch_activity(reason: str = ""):
    """管理者操作・プレイヤー参加・チャンク事前生成などのアクティビティ時刻を記録"""
    ensure_dirs()
    now = int(time.time())
    try:
        atomic_write(os.path.join(STATE_DIR, "last_activity_epoch"), f"{now}\n")
        atomic_write(os.path.join(STATE_DIR, "idle_minutes"), "0\n")
        if reason:
            atomic_write(os.path.join(STATE_DIR, "last_activity_reason"), f"{reason}\n")
    except Exception:
        pass


def get_activity_state() -> dict[str, Any]:
    now = int(time.time())
    cfg = load_env_file(WATCHDOG_ENV)
    idle_limit = int(cfg.get("IDLE_STOP_MIN", "15") or 15)
    auto_stop_min = int(cfg.get("AUTO_STOP_MIN", "65") or 65)
    grace_min = int(cfg.get("STARTUP_GRACE_MIN", "5") or 5)

    def read_int(name: str, default: int = 0) -> int:
        p = os.path.join(STATE_DIR, name)
        try:
            return int(open(p, encoding="utf-8").read().strip())
        except Exception:
            return default

    boot_epoch = read_int("boot_epoch", now)
    deadline_epoch = read_int("deadline_epoch", 0)
    idle_minutes = read_int("idle_minutes", 0)
    last_activity = read_int("last_activity_epoch", boot_epoch)
    hard_rem_sec = max(0, deadline_epoch - now) if deadline_epoch > 0 else -1
    idle_rem_min = max(0, idle_limit - idle_minutes) if idle_limit > 0 else -1
    in_grace = (now - boot_epoch) < grace_min * 60
    return {
        "now_epoch": now,
        "boot_epoch": boot_epoch,
        "uptime_sec": max(0, now - boot_epoch),
        "deadline_epoch": deadline_epoch,
        "hard_rem_sec": hard_rem_sec,
        "auto_stop_min": auto_stop_min,
        "idle_stop_min": idle_limit,
        "idle_minutes": idle_minutes,
        "idle_rem_min": idle_rem_min,
        "startup_grace_min": grace_min,
        "in_grace": in_grace,
        "last_activity_epoch": last_activity,
    }


def _tmux_prefix(socket_name: str) -> list[str]:
    if os.geteuid() == 0:
        return ["sudo", "-u", MC_USER, "tmux", "-L", socket_name]
    return ["tmux", "-L", socket_name]


def slot_service_state(slot: dict[str, Any]) -> str:
    try:
        res = subprocess.run(
            ["systemctl", "is-active", slot["service"]],
            capture_output=True,
            text=True,
            timeout=3,
        )
        return (res.stdout or "inactive").strip()
    except Exception:
        return "unknown"


def slot_tmux_alive(slot: dict[str, Any]) -> bool:
    try:
        res = subprocess.run(
            _tmux_prefix(slot["tmux_socket"]) + ["has-session", "-t", "mc"],
            capture_output=True,
            timeout=3,
        )
        return res.returncode == 0
    except Exception:
        return False


def send_console_cmd(slot: dict[str, Any], command: str) -> tuple[bool, str]:
    cmd_clean = command.replace("\r", "").replace("\n", "").strip()
    if not cmd_clean:
        return False, "コマンドが空です"
    if not slot_tmux_alive(slot):
        return False, f"スロット {slot['id']} は起動していません"
    try:
        subprocess.run(
            _tmux_prefix(slot["tmux_socket"]) + ["send-keys", "-t", "mc", cmd_clean, "C-m"],
            check=True,
            capture_output=True,
            timeout=5,
        )
        touch_activity(f"console:{slot['id']}")
        return True, "送信しました"
    except Exception as e:
        return False, f"送信失敗: {e}"


def read_properties(path: str) -> dict[str, str]:
    props: dict[str, str] = {}
    if not os.path.exists(path):
        return props
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                s = line.strip()
                if not s or s.startswith("#") or "=" not in s:
                    continue
                k, v = s.split("=", 1)
                props[k.strip()] = v.strip()
    except OSError:
        pass
    return props


def write_properties(path: str, updates: dict[str, str]) -> bool:
    existing_lines: list[str] = []
    if os.path.exists(path):
        with open(path, encoding="utf-8", errors="replace") as f:
            existing_lines = f.readlines()

    remaining = dict(updates)
    out: list[str] = []
    changed = False
    for line in existing_lines:
        stripped = line.strip()
        if stripped and not stripped.startswith("#") and "=" in stripped:
            k, old_v = stripped.split("=", 1)
            k = k.strip()
            if k in remaining:
                new_v = str(remaining.pop(k)).replace("\n", "").replace("\r", "")
                if old_v.strip() != new_v:
                    changed = True
                out.append(f"{k}={new_v}\n")
                continue
        out.append(line)

    for k, v in remaining.items():
        new_v = str(v).replace("\n", "").replace("\r", "")
        out.append(f"{k}={new_v}\n")
        changed = True

    if changed or not os.path.exists(path):
        atomic_write(path, "".join(out), backup=True)
        return True
    return False


# ------------------------------------------------------------------------------
# システムメトリクス取得 (/proc ベース・外部依存ゼロ)
# ------------------------------------------------------------------------------
_LAST_CPU_SAMPLE: tuple[int, int] | None = None


def sample_cpu_percent() -> float:
    global _LAST_CPU_SAMPLE
    try:
        parts = open("/proc/stat", encoding="utf-8").readline().split()[1:]
        nums = [int(x) for x in parts[:8]]
        idle = nums[3] + nums[4]
        total = sum(nums)
        if _LAST_CPU_SAMPLE is None:
            _LAST_CPU_SAMPLE = (idle, total)
            time.sleep(0.1)
            parts2 = open("/proc/stat", encoding="utf-8").readline().split()[1:]
            nums2 = [int(x) for x in parts2[:8]]
            idle2 = nums2[3] + nums2[4]
            total2 = sum(nums2)
            d_idle = idle2 - idle
            d_total = max(1, total2 - total)
            _LAST_CPU_SAMPLE = (idle2, total2)
            return round((1.0 - d_idle / d_total) * 100.0, 1)
        prev_idle, prev_total = _LAST_CPU_SAMPLE
        d_idle = idle - prev_idle
        d_total = max(1, total - prev_total)
        _LAST_CPU_SAMPLE = (idle, total)
        return round(max(0.0, min(100.0, (1.0 - d_idle / d_total) * 100.0)), 1)
    except Exception:
        return 0.0


def get_memory_info() -> dict[str, Any]:
    mem: dict[str, int] = {}
    try:
        with open("/proc/meminfo", encoding="utf-8") as f:
            for line in f:
                if ":" in line:
                    k, v = line.split(":", 1)
                    tok = v.strip().split()
                    if tok and tok[0].isdigit():
                        mem[k.strip()] = int(tok[0])  # KiB
    except OSError:
        pass
    total_mb = mem.get("MemTotal", 0) // 1024
    avail_mb = mem.get("MemAvailable", 0) // 1024
    cached_mb = (mem.get("Cached", 0) + mem.get("Buffers", 0)) // 1024
    used_mb = max(0, total_mb - avail_mb)
    pct = round(used_mb / total_mb * 100.0, 1) if total_mb else 0.0
    return {
        "total_mb": total_mb,
        "used_mb": used_mb,
        "available_mb": avail_mb,
        "cached_mb": cached_mb,
        "used_percent": pct,
    }


def get_disk_info(path: str = "/") -> dict[str, Any]:
    st = shutil.disk_usage(path)
    total_gb = round(st.total / (1024 ** 3), 2)
    used_gb = round(st.used / (1024 ** 3), 2)
    free_gb = round(st.free / (1024 ** 3), 2)
    pct = round(st.used / st.total * 100.0, 1) if st.total else 0.0
    return {
        "total_gb": total_gb,
        "used_gb": used_gb,
        "free_gb": free_gb,
        "used_percent": pct,
    }


def get_hardware_summary() -> dict[str, Any]:
    cpu_model = "Unknown CPU"
    avx512 = False
    try:
        txt = open("/proc/cpuinfo", encoding="utf-8", errors="replace").read()
        m = re.search(r"model name\s*:\s*(.+)", txt)
        if m:
            cpu_model = m.group(1).strip()
        avx512 = bool(re.search(r"\bavx512f\b", txt))
    except OSError:
        pass
    thp = "unknown"
    try:
        thp = open("/sys/kernel/mm/transparent_hugepage/enabled", encoding="utf-8").read().strip()
    except OSError:
        pass
    bbr = "unknown"
    try:
        bbr = open("/proc/sys/net/ipv4/tcp_congestion_control", encoding="utf-8").read().strip()
    except OSError:
        pass
    java_ver = "unknown"
    try:
        res = subprocess.run(["java", "-version"], capture_output=True, text=True, timeout=3)
        line = (res.stderr or res.stdout).splitlines()[0] if (res.stderr or res.stdout) else ""
        java_ver = line.strip()
    except Exception:
        pass
    load1, load5, load15 = (0.0, 0.0, 0.0)
    try:
        load1, load5, load15 = os.getloadavg()
    except OSError:
        pass
    return {
        "cpu_model": cpu_model,
        "vcpus": os.cpu_count() or 1,
        "avx512": avx512,
        "thp": thp,
        "tcp_cc": bbr,
        "java_version": java_ver,
        "load_avg": [round(load1, 2), round(load5, 2), round(load15, 2)],
        "machine_type": get_machine_type(),
        "zone": get_zone(),
        "external_ip": get_external_ip(),
    }


def estimate_cost(machine_type: str, uptime_sec: int, has_static_ip: bool = False) -> dict[str, Any]:
    vm_hr = MACHINE_HOURLY_USD.get(machine_type, 0.49)
    disk_hr = 0.05  # Hyperdisk Balanced 40GB + 10k IOPS 稼働中目安
    ip_hr = 0.01 if has_static_ip else 0.0
    total_hr = round(vm_hr + disk_hr + ip_hr, 3)
    session_usd = round(total_hr * (uptime_sec / 3600.0), 4)
    return {
        "hourly_usd": total_hr,
        "hourly_jpy": round(total_hr * 150),
        "session_usd": session_usd,
        "session_jpy": round(session_usd * 150, 1),
        "daily_1h_90d_usd": round(total_hr * 90 + 18, 1),
        "trial_budget_usd": 300.0,
    }
