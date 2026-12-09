#!/usr/bin/env python3
"""
minecraft-gce v4 24時間常駐 Wake-on-Join ゲートウェイプロキシ (mc-wake / e2-micro 常時無料枠用)
- サーバー停止中でも Switch フレンド欄に「プレイ中」表示を維持 (MCXboxBroadcastStandalone 連携)
- GET/HEAD (定期ステータス確認) ではメイン VM を起こさない (クレジット浪費ゼロ)
- POST (Switch/統合版プレイヤーの実参加 WebRTC Offer) または Java ログイン接続を検知した瞬間のみ
  GCE Compute Engine REST API で東京メイン VM (mc-hyper) を自動起動！
- 起動後は NetherNet HTTP シグナリングを東京 VM へ透過転送 (ゲーム本体の UDP 通信は
  Switch <-> 東京 VM 間で直接通信するため米国経由のラグは一切なし！)
"""
import http.client
import http.server
import json
import os
import socket
import socketserver
import struct
import sys
import threading
import time
import urllib.error
import urllib.request

TARGET_PROJECT = os.environ.get("TARGET_PROJECT", "")
TARGET_ZONE = os.environ.get("TARGET_ZONE", "asia-northeast1-b")
TARGET_INSTANCE = os.environ.get("TARGET_INSTANCE", "mc-hyper")
TARGET_BEDROCK_PORT = int(os.environ.get("TARGET_BEDROCK_PORT", "19132"))
LISTEN_HOST = os.environ.get("WAKE_LISTEN_HOST", "127.0.0.1")
LISTEN_PORT = int(os.environ.get("WAKE_LISTEN_PORT", "19132"))
JAVA_WAKE_PORT = int(os.environ.get("WAKE_JAVA_PORT", "25565"))
WAKE_COOLDOWN_SEC = int(os.environ.get("WAKE_COOLDOWN_SEC", "45"))

_state_lock = threading.Lock()
_last_wake_ts = 0.0
_cached_vm_info = {"ts": 0.0, "status": "UNKNOWN", "ip": ""}


def get_gce_access_token() -> str:
    url = "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token"
    req = urllib.request.Request(url, headers={"Metadata-Flavor": "Google"})
    with urllib.request.urlopen(req, timeout=3) as resp:
        data = json.loads(resp.read().decode("utf-8"))
        return data["access_token"]


def describe_target_vm(force_refresh: bool = False) -> tuple[str, str]:
    """(status, external_ip) を GCE Compute API から取得 (5秒キャッシュ)"""
    now = time.time()
    with _state_lock:
        if not force_refresh and (now - _cached_vm_info["ts"]) < 5.0:
            return _cached_vm_info["status"], _cached_vm_info["ip"]

    if not TARGET_PROJECT or not TARGET_INSTANCE:
        return "UNKNOWN", ""

    token = get_gce_access_token()
    url = (
        f"https://compute.googleapis.com/compute/v1/projects/{TARGET_PROJECT}"
        f"/zones/{TARGET_ZONE}/instances/{TARGET_INSTANCE}"
    )
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(req, timeout=5) as resp:
        obj = json.loads(resp.read().decode("utf-8"))
    status = str(obj.get("status", "UNKNOWN"))
    ip = ""
    try:
        ip = obj["networkInterfaces"][0]["accessConfigs"][0].get("natIP", "")
    except Exception:
        ip = ""
    with _state_lock:
        _cached_vm_info.update({"ts": time.time(), "status": status, "ip": ip})
    return status, ip


def start_target_vm() -> bool:
    """東京メイン VM を GCE Compute API で自動起動 (クールダウン保護付き)"""
    global _last_wake_ts
    now = time.time()
    with _state_lock:
        if now - _last_wake_ts < WAKE_COOLDOWN_SEC:
            return False
        _last_wake_ts = now

    if not TARGET_PROJECT or not TARGET_INSTANCE:
        return False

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
        print(f"[WAKE] 東京メイン VM ({TARGET_INSTANCE} @ {TARGET_ZONE}) の起動 API 送信成功 (HTTP {resp.status})", flush=True)
        return True


def wait_for_target_ready(max_wait_sec: float = 35.0) -> str:
    """メイン VM が起動して Geyser HTTP シグナリングポートが応答するまで待機し外部 IP を返す"""
    deadline = time.time() + max_wait_sec
    while time.time() < deadline:
        try:
            status, ip = describe_target_vm(force_refresh=True)
            if status == "RUNNING" and ip:
                try:
                    with socket.create_connection((ip, TARGET_BEDROCK_PORT), timeout=2.0):
                        return ip
                except OSError:
                    pass
        except Exception:
            pass
        time.sleep(2.5)
    return ""


def is_join_request(method: str, body: bytes) -> bool:
    """NetherNet 定期 ping (GET/HEAD) とプレイヤー実参加 (POST / SDP Offer) を厳密区別"""
    if method.upper() == "POST":
        return True
    if body and (b"v=0" in body or b"a=candidate" in body or b"CONNECTREQUEST" in body):
        return True
    return False


class ThreadedHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class WakeSignalingHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _proxy(self):
        length = int(self.headers.get("Content-Length", "0") or 0)
        body = self.rfile.read(length) if length > 0 else b""
        join_req = is_join_request(self.command, body)

        try:
            status, ip = describe_target_vm(force_refresh=join_req)
        except Exception as e:
            print(f"[WARN] VM 状態照会エラー: {e}", flush=True)
            status, ip = "UNKNOWN", ""

        if join_req:
            print(f"[WAKE] プレイヤー参加リクエスト検知 ({self.command} {self.path}) | target={status} ip={ip or 'none'}", flush=True)
            if status != "RUNNING" or not ip:
                try:
                    start_target_vm()
                except Exception as e:
                    print(f"[ERROR] VM 起動 API 失敗: {e}", flush=True)
                ip = wait_for_target_ready(max_wait_sec=35.0)
                if not ip:
                    self._send_simple(503, b"Server is waking up, please join again in 20 seconds.")
                    return
        else:
            # 定期 Ping プローブ (GET/HEAD): 停止中なら VM を絶対に起こさず 503 を返してスリープ表示を維持
            if status != "RUNNING" or not ip:
                self._send_simple(503, b"Server sleeping")
                return

        # 稼働中の東京 VM へ透過プロキシ
        try:
            conn = http.client.HTTPConnection(ip, TARGET_BEDROCK_PORT, timeout=8)
            fwd_headers = {
                k: v for k, v in self.headers.items()
                if k.lower() not in ("host", "connection", "keep-alive", "transfer-encoding")
            }
            fwd_headers["Host"] = f"{ip}:{TARGET_BEDROCK_PORT}"
            fwd_headers["Connection"] = "close"
            conn.request(self.command, self.path, body=body if body else None, headers=fwd_headers)
            resp = conn.getresponse()
            resp_body = resp.read()
            self.send_response(resp.status, resp.reason)
            for hk, hv in resp.getheaders():
                if hk.lower() in ("transfer-encoding", "connection", "keep-alive", "content-length"):
                    continue
                self.send_header(hk, hv)
            self.send_header("Content-Length", str(len(resp_body)))
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command.upper() != "HEAD":
                self.wfile.write(resp_body)
            conn.close()
        except Exception as e:
            if join_req:
                print(f"[WARN] 東京 VM 転送失敗 ({ip}:{TARGET_BEDROCK_PORT}): {e}", flush=True)
            self._send_simple(503, b"Upstream unavailable")

    def _send_simple(self, code: int, payload: bytes):
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command.upper() != "HEAD":
            self.wfile.write(payload)

    def do_GET(self): self._proxy()
    def do_HEAD(self): self._proxy()
    def do_POST(self): self._proxy()
    def do_PUT(self): self._proxy()
    def do_OPTIONS(self): self._proxy()


# ------------------------------------------------------------------------------
# Java 版 TCP 25565 向け Wake-on-Join リスナー (SLP 状態応答 + ログイン時自動起動)
# ------------------------------------------------------------------------------
def _pv(v: int) -> bytes:
    o = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        o.append(b | 0x80 if v else b)
        if not v:
            break
    return bytes(o)


def _rv(sock: socket.socket) -> int:
    num = 0
    for i in range(5):
        b = sock.recv(1)
        if not b:
            raise EOFError()
        byte = b[0]
        num |= (byte & 0x7F) << (7 * i)
        if not (byte & 0x80):
            return num
    raise ValueError("VarInt overflow")


def _handle_java_client(conn: socket.socket):
    with conn:
        conn.settimeout(4.0)
        try:
            pkt_len = _rv(conn)
            if pkt_len <= 0 or pkt_len > 2048:
                return
            data = b""
            while len(data) < pkt_len:
                c = conn.recv(pkt_len - len(data))
                if not c:
                    return
                data += c
            # Handshake packet: [pkt_id=0][proto_ver][str_len][host][port:2][next_state]
            idx = 0
            def read_v(buf, pos):
                n = 0
                for i in range(5):
                    b = buf[pos]; pos += 1
                    n |= (b & 0x7F) << (7 * i)
                    if not (b & 0x80):
                        return n, pos
                raise ValueError()
            pkt_id, idx = read_v(data, idx)
            if pkt_id != 0:
                return
            _proto, idx = read_v(data, idx)
            hlen, idx = read_v(data, idx)
            idx += hlen + 2
            next_state, idx = read_v(data, idx)

            status, ip = describe_target_vm()
            if next_state == 1:  # Status Ping
                _ = _rv(conn)
                motd = (
                    f"🟢 稼働中！東京サーバー {ip}:25565 へ直接接続してください"
                    if status == "RUNNING" and ip
                    else "💤 スリープ中 - 接続すると東京Zen5サーバーが自動起動します！"
                )
                payload = json.dumps({
                    "version": {"name": "GCE Wake Gateway", "protocol": 767},
                    "players": {"max": 20, "online": 0},
                    "description": {"text": motd},
                }, ensure_ascii=False).encode("utf-8")
                body = _pv(0x00) + _pv(len(payload)) + payload
                conn.sendall(_pv(len(body)) + body)
            elif next_state == 2:  # Login -> Wake VM!
                if status != "RUNNING":
                    try:
                        start_target_vm()
                    except Exception as e:
                        print(f"[WARN] Java Wake 起動エラー: {e}", flush=True)
                    msg = "🚀 東京Zen5最強サーバーを自動起動しています！\n約 30〜45 秒後に東京サーバーへ接続してください！"
                else:
                    msg = f"🟢 サーバーは稼働中です！\n東京サーバー ({ip}:25565) へ直接接続してください。"
                reason = json.dumps({"text": msg}, ensure_ascii=False).encode("utf-8")
                body = _pv(0x00) + _pv(len(reason)) + reason
                conn.sendall(_pv(len(body)) + body)
        except Exception:
            return


def start_java_wake_listener():
    if JAVA_WAKE_PORT <= 0:
        return
    try:
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("0.0.0.0", JAVA_WAKE_PORT))
        srv.listen(16)
        print(f"[WAKE] Java Wake-on-Join リスナー待機開始: 0.0.0.0:{JAVA_WAKE_PORT}", flush=True)
        while True:
            c, _ = srv.accept()
            threading.Thread(target=_handle_java_client, args=(c,), daemon=True).start()
    except Exception as e:
        print(f"[WARN] Java Wake リスナー起動スキップ: {e}", flush=True)


def main():
    print(
        f"[WAKE] Wake-on-Join ゲートウェイ起動: http://{LISTEN_HOST}:{LISTEN_PORT} -> "
        f"{TARGET_PROJECT}/{TARGET_ZONE}/{TARGET_INSTANCE}:{TARGET_BEDROCK_PORT}",
        flush=True,
    )
    threading.Thread(target=start_java_wake_listener, daemon=True).start()
    httpd = ThreadedHTTPServer((LISTEN_HOST, LISTEN_PORT), WakeSignalingHandler)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
