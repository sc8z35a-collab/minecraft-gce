#!/usr/bin/env python3
"""
minecraft-gce v4.7 サーバー総合管理 Web サイト バックエンド API (ローカル / VPC プライベート専用 :8765)
- 外部インターネット公開ゼロ: ループバック (127.0.0.1) & GCP プライベート VPC (RFC1918) のみ許可 + 256-bit トークン認証
- SSH トンネル (bash mc-gce.sh web) と 24時間常駐 mc-wake HTTPS ポータル双方に完全対応
- リアルタイム監視 / 高精度課金 / 並列マルチサーバー管理 / コンソール / 自己修復センター / 設定エディタ /
  Switch 配信管理 / バックアップ作成・DL・復元 / プラグイン有効化・隔離解除 / 自動停止タイマー制御
"""
import glob
import hmac
import http.cookies
import http.server
import ipaddress
import json
import os
import re
import secrets
import shutil
import socketserver
import subprocess
import sys
import threading
import time
import urllib.parse
from typing import Any

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPT_DIR)
import mc_lib as lib  # noqa: E402
import mc_multi as multi  # noqa: E402
import mc_healer as healer  # noqa: E402
import mc_turbo as turbo  # noqa: E402
import mc_billing as billing  # noqa: E402

PANEL_HOST = os.environ.get("MC_PANEL_HOST", "127.0.0.1")
PANEL_PORT = int(os.environ.get("MC_PANEL_PORT", "8765"))
UI_HTML_PATH = os.environ.get("MC_PANEL_UI", os.path.join(SCRIPT_DIR, "mc-panel-ui.html"))

RE_DEVICE_CODE = re.compile(r"open the page\s+(https?://\S+)\s+and enter the code\s+([A-Z0-9-]+)", re.IGNORECASE)
RE_AUTH_TAG = re.compile(r"Successfully authenticated as\s+(.+?)\s+\((\d+)\)")
SAFE_FILENAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")


def load_or_create_token() -> str:
    env_tok = os.environ.get("MC_PANEL_TOKEN", "").strip()
    if env_tok:
        return env_tok
    if os.path.exists(lib.PANEL_TOKEN_FILE):
        try:
            tok = open(lib.PANEL_TOKEN_FILE, encoding="utf-8").read().strip()
            if len(tok) >= 16:
                return tok
        except OSError:
            pass
    tok = secrets.token_urlsafe(32)
    try:
        lib.atomic_write(lib.PANEL_TOKEN_FILE, tok + "\n", mode=0o600)
    except OSError:
        pass
    return tok


PANEL_TOKEN = load_or_create_token()


def get_switch_status(slot: dict[str, Any] | None = None) -> dict[str, Any]:
    s = slot or lib.default_main_slot()
    mc_dir = s["dir"]
    ext_dir = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions")
    jar = os.path.join(ext_dir, "MCXboxBroadcastExtension.jar")
    data_dir = os.path.join(ext_dir, "mcxboxbroadcast")
    cache_json = os.path.join(data_dir, "cache.json")
    ver_file = os.path.join(ext_dir, ".mcxbox_version")
    tag_file = os.path.join(data_dir, ".gamertag")
    log_path = os.path.join(mc_dir, "logs", "latest.log")

    installed = os.path.exists(jar)
    version = open(ver_file, encoding="utf-8").read().strip() if os.path.exists(ver_file) else ""
    gamertag = open(tag_file, encoding="utf-8").read().strip() if os.path.exists(tag_file) else ""
    cached = os.path.exists(cache_json)

    state = "not_installed"
    device_url = ""
    device_code = ""
    if installed:
        state = "initializing"
        tail = healer._read_tail_text(log_path, 32_768)
        m_tag = list(RE_AUTH_TAG.finditer(tail))
        if m_tag:
            gamertag = m_tag[-1].group(1).strip()
        if "Creation of Xbox LIVE session was successful!" in tail:
            state = "online"
        else:
            m_codes = list(RE_DEVICE_CODE.finditer(tail))
            if m_codes:
                state = "awaiting_auth"
                device_url = m_codes[-1].group(1)
                device_code = m_codes[-1].group(2)

    return {
        "installed": installed,
        "version": version,
        "cached": cached,
        "gamertag": gamertag,
        "state": state,
        "device_url": device_url,
        "device_code": device_code,
    }


def resolve_config_path(slot: dict[str, Any], file_key: str) -> tuple[str, str]:
    mc_dir = slot["dir"]
    mapping = {
        "server.properties": (os.path.join(mc_dir, "server.properties"), "properties"),
        "paper": (os.path.join(mc_dir, "config", "paper-world-defaults.yml"), "yaml"),
        "purpur": (os.path.join(mc_dir, "purpur.yml"), "yaml"),
        "geyser": (os.path.join(mc_dir, "plugins", "Geyser-Spigot", "config.yml"), "yaml"),
        "mcxbox": (os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions", "mcxboxbroadcast", "config.yml"), "yaml"),
        "watchdog": (lib.WATCHDOG_ENV, "env"),
    }
    if file_key not in mapping:
        raise ValueError(f"未対応の設定ファイルキー: {file_key}")
    return mapping[file_key]


def list_backups(slot: dict[str, Any]) -> list[dict[str, Any]]:
    bdir = os.path.join(slot["dir"], "backups")
    if not os.path.isdir(bdir):
        return []
    out = []
    for path in sorted(glob.glob(os.path.join(bdir, "worlds_*.tar.gz")), key=os.path.getmtime, reverse=True):
        st = os.stat(path)
        out.append({
            "name": os.path.basename(path),
            "size_mb": round(st.st_size / (1024 * 1024), 2),
            "mtime": int(st.st_mtime),
            "iso": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(st.st_mtime)),
        })
    return out


def create_slot_backup(slot: dict[str, Any]) -> str:
    mc_dir = slot["dir"]
    bdir = os.path.join(mc_dir, "backups")
    os.makedirs(bdir, exist_ok=True)
    disk = lib.get_disk_info("/")
    if disk["free_gb"] < 1.5:
        raise RuntimeError(f"ディスク空き不足のためバックアップ中止 (空き {disk['free_gb']} GB)")
    worlds = [w for w in ("world", "world_nether", "world_the_end") if os.path.isdir(os.path.join(mc_dir, w))]
    if not worlds:
        raise RuntimeError("バックアップ対象のワールドディレクトリがまだ存在しません。")
    ts = time.strftime("%Y%m%d_%H%M%S")
    name = f"worlds_{ts}.tar.gz"
    out = os.path.join(bdir, name)
    alive = lib.slot_tmux_alive(slot)
    if alive:
        lib.send_console_cmd(slot, "save-off")
        lib.send_console_cmd(slot, "save-all flush")
        time.sleep(2)
    try:
        subprocess.run(["tar", "-czf", out, "-C", mc_dir] + worlds, check=True, timeout=180)
    finally:
        if alive:
            lib.send_console_cmd(slot, "save-on")
    if os.geteuid() == 0:
        subprocess.run(["chown", f"{lib.MC_USER}:{lib.MC_USER}", out], check=False)
    # 最新 5 件を保持
    old_list = sorted(glob.glob(os.path.join(bdir, "worlds_*.tar.gz")), key=os.path.getmtime, reverse=True)[5:]
    for old_p in old_list:
        try:
            os.unlink(old_p)
        except OSError:
            pass
    lib.log_event("backup", "info", f"ワールドバックアップを作成しました: {name}", slot=slot["id"])
    return name


def list_plugins(slot: dict[str, Any]) -> dict[str, Any]:
    pdir = os.path.join(slot["dir"], "plugins")
    items = []
    if os.path.isdir(pdir):
        for fn in sorted(os.listdir(pdir)):
            if not (fn.endswith(".jar") or fn.endswith(".jar.disabled")):
                continue
            full = os.path.join(pdir, fn)
            if not os.path.isfile(full):
                continue
            enabled = fn.endswith(".jar")
            ok, msg = lib.verify_jar_integrity(full, min_bytes=5_000) if enabled else (True, "無効化中")
            items.append({
                "name": fn,
                "enabled": enabled,
                "size_kb": round(os.path.getsize(full) / 1024, 1),
                "ok": ok,
                "detail": msg,
                "protected": fn.lower().startswith(("geyser-", "floodgate-")),
            })
    qdir = os.path.join(pdir, ".quarantine")
    quarantined = sorted(os.listdir(qdir)) if os.path.isdir(qdir) else []
    return {"plugins": items, "quarantined": quarantined}


def list_crash_reports(slot: dict[str, Any]) -> list[dict[str, Any]]:
    cdir = os.path.join(slot["dir"], "crash-reports")
    if not os.path.isdir(cdir):
        return []
    out = []
    for p in sorted(glob.glob(os.path.join(cdir, "crash-*.txt")), key=os.path.getmtime, reverse=True)[:5]:
        txt = healer._read_tail_text(p, 4096)
        first_lines = "\n".join(txt.splitlines()[:25])
        out.append({
            "name": os.path.basename(p),
            "mtime": int(os.path.getmtime(p)),
            "preview": first_lines,
        })
    return out


def is_allowed_client_ip(ip_str: str) -> bool:
    """ループバック (127.0.0.1 / ::1) または GCP 内部 VPC プライベート IP (RFC1918) のみ許可"""
    try:
        addr = ipaddress.ip_address(ip_str)
        if isinstance(addr, ipaddress.IPv6Address) and addr.ipv4_mapped:
            addr = addr.ipv4_mapped
        return bool(addr.is_loopback or addr.is_private)
    except ValueError:
        return False


class ThreadedHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class PanelHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _check_client_ip(self) -> bool:
        cip = self.client_address[0] if self.client_address else ""
        if is_allowed_client_ip(cip):
            return True
        self._send_json({"error": "Forbidden: private VPC or localhost only"}, status=403)
        return False

    def _extract_token(self, query_params: dict[str, list[str]]) -> tuple[str, bool]:
        """(token, from_query)"""
        hdr = self.headers.get("X-MC-Token", "").strip()
        if hdr:
            return hdr, False
        if "token" in query_params and query_params["token"]:
            return query_params["token"][0].strip(), True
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

    def _is_authorized(self, query_params: dict[str, list[str]]) -> tuple[bool, bool]:
        tok, from_query = self._extract_token(query_params)
        ok = bool(tok) and hmac.compare_digest(tok, PANEL_TOKEN)
        return ok, from_query

    def _send_json(self, obj: Any, status: int = 200, extra_headers: dict[str, str] | None = None):
        raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(raw)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(raw)

    def _send_html(self, html: str, status: int = 200, extra_headers: dict[str, str] | None = None):
        raw = html.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "SAMEORIGIN")
        self.send_header("Content-Length", str(len(raw)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(raw)

    def _read_json_body(self) -> dict[str, Any]:
        length = int(self.headers.get("Content-Length", "0") or 0)
        if length <= 0 or length > 2_000_000:
            return {}
        raw = self.rfile.read(length)
        return json.loads(raw.decode("utf-8"))

    def do_GET(self):
        if not self._check_client_ip():
            return
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)
        authed, from_query = self._is_authorized(qs)

        if path in ("/", "/index.html"):
            if not authed:
                self._send_html(self._login_html(), status=200)
                return
            extra = {}
            if from_query:
                extra["Set-Cookie"] = f"mc_panel_token={PANEL_TOKEN}; HttpOnly; SameSite=Lax; Path=/"
            if os.path.exists(UI_HTML_PATH):
                self._send_html(open(UI_HTML_PATH, encoding="utf-8").read(), extra_headers=extra)
            else:
                self._send_html("<h1>mc-panel-ui.html not found</h1>", status=500)
            return

        if path == "/api/healthz":
            self._send_json({"ok": True, "version": "4.7"})
            return

        if not authed:
            self._send_json({"error": "認証が必要です (トークン不一致)"}, status=401)
            return

        try:
            if path == "/api/overview":
                hw = lib.get_hardware_summary()
                mem = lib.get_memory_info()
                disk = lib.get_disk_info("/")
                cpu_pct = lib.sample_cpu_percent()
                slots = multi.describe_all_slots()
                act = lib.get_activity_state()
                sw = get_switch_status()
                hst = healer.load_healer_state()
                healer_reports = [healer.build_health_report(s, healer._slot_state(hst, s["id"])) for s in lib.load_slots()]
                cost = lib.estimate_cost(hw["machine_type"], act["uptime_sec"])
                bill = billing.tick_ledger()
                self._send_json({
                    "hardware": hw,
                    "cpu_percent": cpu_pct,
                    "memory": mem,
                    "disk": disk,
                    "heap_budget": {
                        "running_mb": multi.total_allocated_heap_mb(only_running=True),
                        "allocated_mb": multi.total_allocated_heap_mb(only_running=False),
                        "safe_max_mb": multi.max_safe_heap_mb(),
                        "max_slots": lib.MAX_SLOTS,
                    },
                    "slots": slots,
                    "activity": act,
                    "switch": sw,
                    "healer_summary": {
                        "all_ok": all(r["overall_ok"] for r in healer_reports),
                        "reports": healer_reports,
                        "recent_events": lib.read_events(12),
                    },
                    "cost": cost,
                    "billing": bill,
                })
                return

            if path == "/api/billing":
                self._send_json(billing.tick_ledger())
                return

            if path == "/api/logs":
                slot_id = (qs.get("slot") or ["main"])[0]
                lines_n = max(10, min(1000, int((qs.get("lines") or ["200"])[0])))
                slot = lib.get_slot(slot_id)
                if not slot:
                    self._send_json({"error": "不明なスロット"}, status=404)
                    return
                log_path = os.path.join(slot["dir"], "logs", "latest.log")
                lines = []
                if os.path.exists(log_path):
                    with open(log_path, "r", encoding="utf-8", errors="replace") as f:
                        lines = [ln.rstrip("\r\n") for ln in f.readlines()[-lines_n:]]
                self._send_json({"slot": slot_id, "lines": lines})
                return

            if path == "/api/config":
                slot_id = (qs.get("slot") or ["main"])[0]
                fkey = (qs.get("file") or ["server.properties"])[0]
                slot = lib.get_slot(slot_id)
                if not slot:
                    self._send_json({"error": "不明なスロット"}, status=404)
                    return
                fpath, ftype = resolve_config_path(slot, fkey)
                raw = open(fpath, encoding="utf-8", errors="replace").read() if os.path.exists(fpath) else ""
                props = lib.read_properties(fpath) if ftype == "properties" else (lib.load_env_file(fpath) if ftype == "env" else {})
                self._send_json({"slot": slot_id, "file": fkey, "type": ftype, "exists": os.path.exists(fpath), "raw": raw, "properties": props})
                return

            if path == "/api/healer":
                hst = healer.load_healer_state()
                slots = lib.load_slots()
                reports = [healer.build_health_report(s, healer._slot_state(hst, s["id"])) for s in slots]
                crashes = {s["id"]: list_crash_reports(s) for s in slots}
                self._send_json({"reports": reports, "events": lib.read_events(80), "crashes": crashes})
                return

            if path == "/api/backups":
                slot_id = (qs.get("slot") or ["main"])[0]
                slot = lib.get_slot(slot_id)
                if not slot:
                    self._send_json({"error": "不明なスロット"}, status=404)
                    return
                self._send_json({"slot": slot_id, "backups": list_backups(slot)})
                return

            if path == "/api/backups/download":
                slot_id = (qs.get("slot") or ["main"])[0]
                name = os.path.basename((qs.get("name") or [""])[0])
                slot = lib.get_slot(slot_id)
                if not slot or not SAFE_FILENAME_RE.match(name) or not name.endswith(".tar.gz"):
                    self._send_json({"error": "不正なバックアップ名"}, status=400)
                    return
                full = os.path.realpath(os.path.join(slot["dir"], "backups", name))
                broot = os.path.realpath(os.path.join(slot["dir"], "backups"))
                if not full.startswith(broot + os.sep) or not os.path.isfile(full):
                    self._send_json({"error": "ファイルが見つかりません"}, status=404)
                    return
                sz = os.path.getsize(full)
                self.send_response(200)
                self.send_header("Content-Type", "application/gzip")
                self.send_header("Content-Disposition", f'attachment; filename="{name}"')
                self.send_header("Content-Length", str(sz))
                self.end_headers()
                with open(full, "rb") as f:
                    shutil.copyfileobj(f, self.wfile)
                return

            if path == "/api/plugins":
                slot_id = (qs.get("slot") or ["main"])[0]
                slot = lib.get_slot(slot_id)
                if not slot:
                    self._send_json({"error": "不明なスロット"}, status=404)
                    return
                self._send_json(list_plugins(slot))
                return

            if path == "/api/switch":
                self._send_json(get_switch_status())
                return

            if path == "/api/turbo":
                self._send_json(turbo.collect_turbo_report(lib.MC_MAIN_DIR))
                return

            self._send_json({"error": "Not found"}, status=404)
        except Exception as e:
            self._send_json({"error": str(e)}, status=500)

    def do_POST(self):
        if not self._check_client_ip():
            return
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)
        authed, _ = self._is_authorized(qs)
        if not authed:
            self._send_json({"error": "認証が必要です"}, status=401)
            return

        try:
            body = self._read_json_body()
            lib.touch_activity(f"web:{path}")

            if path == "/api/console":
                slot = lib.get_slot(str(body.get("slot", "main")))
                if not slot:
                    self._send_json({"error": "不明なスロット"}, status=404)
                    return
                ok, msg = lib.send_console_cmd(slot, str(body.get("command", "")))
                self._send_json({"ok": ok, "message": msg}, status=200 if ok else 400)
                return

            if path == "/api/slot/action":
                slot_id = str(body.get("slot", "main"))
                action = str(body.get("action", ""))
                slot = lib.get_slot(slot_id)
                if not slot:
                    self._send_json({"error": "不明なスロット"}, status=404)
                    return
                if action == "start":
                    multi.start_slot(slot_id)
                    msg = f"{slot_id} を起動しました"
                elif action == "stop":
                    multi.stop_slot(slot_id)
                    msg = f"{slot_id} を安全停止しました"
                elif action == "restart":
                    multi.restart_slot(slot_id)
                    msg = f"{slot_id} を再起動しました"
                elif action == "backup":
                    bname = create_slot_backup(slot)
                    msg = f"バックアップ作成完了: {bname}"
                elif action == "pregen":
                    radius = max(100, min(10000, int(body.get("radius", 2000))))
                    lib.send_console_cmd(slot, "chunky world world")
                    lib.send_console_cmd(slot, "chunky center 0 0")
                    lib.send_console_cmd(slot, f"chunky radius {radius}")
                    lib.send_console_cmd(slot, "chunky start")
                    msg = f"半径 {radius} のチャンク事前生成を開始しました"
                elif action == "pregen_stop":
                    lib.send_console_cmd(slot, "chunky cancel")
                    msg = "チャンク事前生成をキャンセルしました"
                elif action == "update":
                    threading.Thread(
                        target=lambda: subprocess.run(["/usr/local/bin/mc-update"], check=False),
                        daemon=True,
                    ).start()
                    msg = "バックグラウンドで最新ビルドへの安全更新を開始しました"
                elif action == "repair":
                    with lib.file_lock("healer", timeout=15.0):
                        st = healer.load_healer_state()
                        res = healer.heal_slot(slot, st, force=True)
                        healer.save_healer_state(st)
                    self._send_json({"ok": True, "message": f"自己修復を実行しました ({res['status']})", "result": res})
                    return
                else:
                    self._send_json({"error": f"不明なアクション: {action}"}, status=400)
                    return
                self._send_json({"ok": True, "message": msg})
                return

            if path == "/api/slot/create":
                slot_obj = multi.create_slot(
                    slot_id=str(body.get("id", "")),
                    memory_gb=int(body.get("memory_gb", 6)),
                    engine=str(body.get("engine", "purpur")),
                    gamemode=str(body.get("gamemode", "survival")),
                    difficulty=str(body.get("difficulty", "normal")),
                    view_distance=int(body.get("view_distance", 16)),
                    motd=str(body.get("motd", "")),
                    seed=str(body.get("seed", "")),
                    auto_start=bool(body.get("auto_start", True)),
                )
                self._send_json({"ok": True, "slot": slot_obj, "message": f"並列サーバー '{slot_obj['id']}' を作成しました"})
                return

            if path == "/api/slot/delete":
                multi.delete_slot(str(body.get("slot", "")))
                self._send_json({"ok": True, "message": "並列サーバーを削除しました"})
                return

            if path == "/api/config":
                slot = lib.get_slot(str(body.get("slot", "main")))
                if not slot:
                    self._send_json({"error": "不明なスロット"}, status=404)
                    return
                fkey = str(body.get("file", "server.properties"))
                fpath, ftype = resolve_config_path(slot, fkey)
                if ftype == "properties" and isinstance(body.get("properties"), dict):
                    lib.write_properties(fpath, {str(k): str(v) for k, v in body["properties"].items()})
                elif ftype == "env" and isinstance(body.get("properties"), dict):
                    lib.save_env_file(fpath, {str(k): str(v) for k, v in body["properties"].items()})
                elif isinstance(body.get("raw"), str):
                    lib.atomic_write(fpath, body["raw"], backup=True)
                else:
                    self._send_json({"error": "保存データが不正です"}, status=400)
                    return
                if os.geteuid() == 0 and fpath.startswith(slot["dir"]):
                    subprocess.run(["chown", f"{lib.MC_USER}:{lib.MC_USER}", fpath], check=False)
                lib.log_event("config", "info", f"Web 管理画面から設定を保存しました: {fkey}", slot=slot["id"])
                if body.get("restart"):
                    multi.restart_slot(slot["id"])
                self._send_json({"ok": True, "message": f"{fkey} を安全に保存しました (.bak バックアップ済み)"})
                return

            if path == "/api/healer/run":
                target = str(body.get("slot", ""))
                force = bool(body.get("force", True))
                slots = [lib.get_slot(target)] if target else lib.load_slots()
                slots = [s for s in slots if s is not None]
                with lib.file_lock("healer", timeout=15.0):
                    st = healer.load_healer_state()
                    results = [healer.heal_slot(s, st, force=force) for s in slots]
                    healer.save_healer_state(st)
                self._send_json({"ok": True, "results": results, "message": "総合診断＆自己修復を実行しました"})
                return

            if path == "/api/healer/unquarantine":
                slot = lib.get_slot(str(body.get("slot", "main")))
                fn = os.path.basename(str(body.get("filename", "")))
                if not slot or not SAFE_FILENAME_RE.match(fn):
                    self._send_json({"error": "不正なファイル名"}, status=400)
                    return
                qpath = os.path.join(slot["dir"], "plugins", ".quarantine", fn)
                if not os.path.isfile(qpath):
                    self._send_json({"error": "隔離ファイルが見つかりません"}, status=404)
                    return
                base_jar = re.sub(r"\.\d+$", "", fn)
                dst = os.path.join(slot["dir"], "plugins", base_jar)
                shutil.move(qpath, dst)
                lib.log_event("healer", "info", f"隔離プラグインを復元しました: {base_jar}", slot=slot["id"])
                self._send_json({"ok": True, "message": f"{base_jar} を復元しました（再起動後に有効になります）"})
                return

            if path == "/api/backups/create":
                slot = lib.get_slot(str(body.get("slot", "main")))
                if not slot:
                    self._send_json({"error": "不明なスロット"}, status=404)
                    return
                name = create_slot_backup(slot)
                self._send_json({"ok": True, "name": name, "message": f"バックアップを作成しました: {name}"})
                return

            if path == "/api/backups/restore":
                slot = lib.get_slot(str(body.get("slot", "main")))
                name = os.path.basename(str(body.get("name", "")))
                if not slot or not SAFE_FILENAME_RE.match(name) or not name.endswith(".tar.gz"):
                    self._send_json({"error": "不正なバックアップ名"}, status=400)
                    return
                full = os.path.join(slot["dir"], "backups", name)
                if not os.path.isfile(full):
                    self._send_json({"error": "バックアップが見つかりません"}, status=404)
                    return
                # 復元前に安全退避バックアップを作成
                try:
                    create_slot_backup(slot)
                except Exception:
                    pass
                multi.stop_slot(slot["id"])
                for w in ("world", "world_nether", "world_the_end"):
                    wp = os.path.join(slot["dir"], w)
                    if os.path.isdir(wp):
                        shutil.rmtree(wp, ignore_errors=True)
                subprocess.run(["tar", "-xzf", full, "-C", slot["dir"]], check=True, timeout=180)
                if os.geteuid() == 0:
                    subprocess.run(["chown", "-R", f"{lib.MC_USER}:{lib.MC_USER}", slot["dir"]], check=False)
                multi.start_slot(slot["id"])
                lib.log_event("backup", "healed", f"バックアップ {name} からワールドを復元しました", slot=slot["id"])
                self._send_json({"ok": True, "message": f"{name} から復元してサーバーを起動しました"})
                return

            if path == "/api/backups/delete":
                slot = lib.get_slot(str(body.get("slot", "main")))
                name = os.path.basename(str(body.get("name", "")))
                if not slot or not SAFE_FILENAME_RE.match(name) or not name.endswith(".tar.gz"):
                    self._send_json({"error": "不正なバックアップ名"}, status=400)
                    return
                full = os.path.join(slot["dir"], "backups", name)
                if os.path.isfile(full):
                    os.unlink(full)
                self._send_json({"ok": True, "message": f"{name} を削除しました"})
                return

            if path == "/api/plugins/toggle":
                slot = lib.get_slot(str(body.get("slot", "main")))
                name = os.path.basename(str(body.get("name", "")))
                if not slot or not SAFE_FILENAME_RE.match(name):
                    self._send_json({"error": "不正なプラグイン名"}, status=400)
                    return
                if name.lower().startswith(("geyser-", "floodgate-")):
                    self._send_json({"error": "Geyser / Floodgate は保護プラグインのため無効化できません"}, status=400)
                    return
                src = os.path.join(slot["dir"], "plugins", name)
                if not os.path.isfile(src):
                    self._send_json({"error": "プラグインが見つかりません"}, status=404)
                    return
                dst = src + ".disabled" if name.endswith(".jar") else src[:-9]
                os.replace(src, dst)
                self._send_json({"ok": True, "message": f"{os.path.basename(dst)} に変更しました（再起動で反映）"})
                return

            if path == "/api/switch/action":
                act = str(body.get("action", ""))
                if act == "install":
                    threading.Thread(target=lambda: subprocess.run(["/usr/local/bin/mc-setup-switch", "--no-wait"], check=False), daemon=True).start()
                    msg = "MCXboxBroadcast の導入＆再起動を開始しました（約20秒後に認証コードが表示されます）"
                elif act == "reauth":
                    threading.Thread(target=lambda: subprocess.run(["/usr/local/bin/mc-setup-switch", "--reauth", "--no-wait"], check=False), daemon=True).start()
                    msg = "既存キャッシュを削除し再認証を開始しました（約20秒後に新コードが表示されます）"
                elif act == "restart":
                    lib.send_console_cmd(lib.default_main_slot(), "mcxboxbroadcast restart")
                    msg = "MCXboxBroadcast へ Xbox Live 再接続を送信しました"
                elif act == "disable":
                    threading.Thread(target=lambda: subprocess.run(["/usr/local/bin/mc-setup-switch", "--disable"], check=False), daemon=True).start()
                    msg = "MCXboxBroadcast を無効化しました"
                else:
                    self._send_json({"error": f"不明なアクション: {act}"}, status=400)
                    return
                self._send_json({"ok": True, "message": msg})
                return

            if path == "/api/timer":
                cfg = lib.load_env_file(lib.WATCHDOG_ENV)
                changed = False
                if "idle_stop_min" in body:
                    val = max(0, min(240, int(body["idle_stop_min"])))
                    cfg["IDLE_STOP_MIN"] = str(val)
                    changed = True
                if "auto_stop_min" in body:
                    val = max(0, min(1440, int(body["auto_stop_min"])))
                    cfg["AUTO_STOP_MIN"] = str(val)
                    changed = True
                if changed:
                    lib.save_env_file(lib.WATCHDOG_ENV, cfg)
                if "extend_min" in body:
                    ext = body["extend_min"]
                    now = int(time.time())
                    if str(ext) == "off" or int(ext) == 0:
                        lib.atomic_write(os.path.join(lib.STATE_DIR, "deadline_epoch"), "0\n")
                    else:
                        cur = lib.get_activity_state()["deadline_epoch"]
                        base = max(cur, now)
                        lib.atomic_write(os.path.join(lib.STATE_DIR, "deadline_epoch"), f"{base + int(ext) * 60}\n")
                if body.get("poweroff_now"):
                    lib.log_event("panel", "warn", "管理サイトから即座の安全停止 (VM Poweroff) が実行されました")
                    threading.Thread(
                        target=lambda: (
                            time.sleep(1),
                            [subprocess.run(["systemctl", "stop", s["service"]], check=False) for s in lib.load_slots()],
                            subprocess.run(["sync"], check=False),
                            subprocess.run(["systemctl", "poweroff"], check=False),
                        ),
                        daemon=True,
                    ).start()
                    self._send_json({"ok": True, "message": "全ワールドを保存して VM を安全停止します..."})
                    return
                self._send_json({"ok": True, "activity": lib.get_activity_state(), "message": "自動停止タイマーを更新しました"})
                return

            if path == "/api/turbo":
                k_res = turbo.apply_kernel_tuning()
                w_res = turbo.warm_page_cache(lib.MC_MAIN_DIR, include_worlds=True)
                rep = turbo.collect_turbo_report(lib.MC_MAIN_DIR)
                lib.log_event("turbo", "info", f"ULTRA高速化実行: DDR5先読み {w_res['warmed_mb']}MB ({w_res['files_warmed']}ファイル)")
                self._send_json({
                    "ok": True,
                    "kernel": k_res,
                    "warm": w_res,
                    "report": rep,
                    "message": f"⚡ ULTRA 最適化完了！(DDR5 先読み: {w_res['warmed_mb']} MB / {w_res['elapsed_sec']}秒)",
                })
                return

            if path == "/api/billing/calibrate":
                actual = float(body["actual_spent_usd"]) if body.get("actual_spent_usd") not in (None, "") else None
                rate = float(body["usd_jpy_rate"]) if body.get("usd_jpy_rate") not in (None, "") else None
                credit = float(body["credit_total_usd"]) if body.get("credit_total_usd") not in (None, "") else None
                start_iso = str(body.get("trial_start_iso") or "").strip() or None
                iops = int(body["disk_iops"]) if body.get("disk_iops") not in (None, "") else None
                tp = int(body["disk_throughput"]) if body.get("disk_throughput") not in (None, "") else None
                res = billing.calibrate(
                    actual_spent_usd=actual,
                    trial_start_iso=start_iso,
                    usd_jpy_rate=rate,
                    credit_total_usd=credit,
                    disk_iops=iops,
                    disk_throughput=tp,
                )
                lib.log_event("billing", "info", f"課金台帳を校正しました (累計: ${res['total_usd']:.4f} / 残高: ${res['remaining_usd']:.2f})")
                self._send_json({"ok": True, "billing": res, "message": f"💰 課金台帳を同期しました（累計 ${res['total_usd']:.4f} / 残高 ${res['remaining_usd']:.2f}）"})
                return

            self._send_json({"error": "Not found"}, status=404)
        except Exception as e:
            self._send_json({"error": str(e)}, status=500)

    def _login_html(self) -> str:
        return """<!DOCTYPE html><html lang="ja"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>MC Hyper Panel 認証</title>
<style>body{margin:0;min-height:100vh;display:grid;place-items:center;background:#0b1020;color:#e6edf7;font-family:system-ui,sans-serif}
.box{width:min(420px,92vw);background:#131b31;border:1px solid #253252;border-radius:16px;padding:28px;box-shadow:0 20px 60px rgba(0,0,0,.5)}
h1{margin:0 0 8px;font-size:20px}p{color:#94a3b8;font-size:13px;line-height:1.6}
input{width:100%;box-sizing:border-box;padding:11px 14px;border-radius:10px;border:1px solid #334155;background:#0b1020;color:#fff;font-family:monospace;margin:12px 0}
button{width:100%;padding:11px;border-radius:10px;border:none;background:#22c55e;color:#052e16;font-weight:700;cursor:pointer;font-size:14px}
</style></head><body><div class="box"><h1>⚡ GCE Hyper Minecraft 管理パネル</h1>
<p>Cloud Shell で <code>bash mc-gce.sh web</code> を実行した際に表示されるアクセストークンを入力するか、トークン付き URL から開いてください。</p>
<form method="GET" action="."><input name="token" placeholder="アクセストークンを入力" required autofocus><button type="submit">ログイン</button></form>
</div></body></html>"""


def main():
    lib.ensure_dirs()
    print(f"[PANEL] GCE Hyper Minecraft 管理サイト起動: http://{PANEL_HOST}:{PANEL_PORT}", flush=True)
    httpd = ThreadedHTTPServer((PANEL_HOST, PANEL_PORT), PanelHandler)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
