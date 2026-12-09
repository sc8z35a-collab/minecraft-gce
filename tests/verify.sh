#!/usr/bin/env bash
# ==============================================================================
# minecraft-gce v2 総合自動検証テスト (全 8 スイート)
# ==============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "[TEST 1] 全シェルスクリプトの構文チェック & バンドル再生成..."
chmod +x "$ROOT_DIR/deploy.sh" "$ROOT_DIR/mc-gce.sh" \
  "$ROOT_DIR/scripts/vm-startup.sh" "$ROOT_DIR/scripts/vm-shutdown.sh" \
  "$ROOT_DIR/scripts/build-bundle.sh"

bash "$ROOT_DIR/scripts/build-bundle.sh"

for f in \
  "$ROOT_DIR/deploy.sh" \
  "$ROOT_DIR/mc-gce.sh" \
  "$ROOT_DIR/scripts/vm-startup.sh" \
  "$ROOT_DIR/scripts/vm-shutdown.sh" \
  "$ROOT_DIR/scripts/build-bundle.sh" \
  "$ROOT_DIR/cloudshell-bundle.sh"; do
  bash -n "$f"
  echo "  OK: $(basename "$f")"
done

echo "[TEST 2] vm-startup.sh 埋め込み Python スクリプト抽出＆構文検証..."
python3 - "$ROOT_DIR/scripts/vm-startup.sh" "$TMP_DIR" <<'PYEOF'
import os, re, sys, py_compile

src = open(sys.argv[1], encoding="utf-8").read()
out_dir = sys.argv[2]

blocks = re.findall(r"cat >/usr/local/bin/([a-zA-Z0-9._-]+\.py) <<'PYEOF'\n(.*?)\nPYEOF", src, re.S)
assert len(blocks) == 3, f"Expected 3 python blocks, found {len(blocks)}"
for name, code in blocks:
    p = os.path.join(out_dir, name)
    with open(p, "w", encoding="utf-8") as f:
        f.write(code + "\n")
    py_compile.compile(p, doraise=True)
    print(f"  OK: {name} ({len(code.splitlines())} lines)")
PYEOF

echo "[TEST 3] mc-download-core.py: Purpur MD5 + Geyser + Floodgate + Modrinth(Chunky/ViaVersion SHA-512) テスト..."
python3 - "$TMP_DIR" <<'PYEOF'
import hashlib, http.server, importlib.util, json, os, socketserver, sys, threading

tmp = sys.argv[1]
spec = importlib.util.spec_from_file_location("dl", os.path.join(tmp, "mc-download-core.py"))
dl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dl)

purpur_bytes = b"PK\x03\x04" + b"U" * 5_200_000
purpur_md5 = hashlib.md5(purpur_bytes).hexdigest()
paper_bytes = b"PK\x03\x04" + b"P" * 5_100_000
paper_sha256 = hashlib.sha256(paper_bytes).hexdigest()
geyser_bytes = b"PK\x03\x04" + b"G" * 1_100_000
floodgate_bytes = b"PK\x03\x04" + b"F" * 300_000
chunky_bytes = b"PK\x03\x04" + b"C" * 120_000
chunky_sha512 = hashlib.sha512(chunky_bytes).hexdigest()
via_bytes = b"PK\x03\x04" + b"V" * 150_000
via_sha512 = hashlib.sha512(via_bytes).hexdigest()
seen_uas = []
fail_purpur = {"flag": False}

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_GET(self):
        seen_uas.append(self.headers.get("User-Agent", ""))
        base = f"http://127.0.0.1:{self.server.server_address[1]}"
        path = self.path.split("?", 1)[0]
        if path == "/purpur" and not fail_purpur["flag"]:
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps({"versions": ["1.21.11", "26.2", "26.3"]}).encode())
        elif path == "/purpur/26.3" and not fail_purpur["flag"]:
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps({"builds": {"latest": "2661"}}).encode())
        elif path == "/purpur/26.3/2661" and not fail_purpur["flag"]:
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps({"result": "SUCCESS", "md5": purpur_md5}).encode())
        elif path == "/purpur/26.3/2661/download" and not fail_purpur["flag"]:
            self.send_response(200); self.end_headers(); self.wfile.write(purpur_bytes)
        elif path == "/v3/projects/paper/versions":
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps({"versions": [{"version": {"id": "26.4"}}, {"version": {"id": "26.3"}}]}).encode())
        elif path == "/v3/projects/paper/versions/26.4/builds":
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps([{"id": 1, "channel": "ALPHA", "downloads": {"server:default": {"url": base + "/paper-alpha.jar", "checksums": {"sha256": paper_sha256}}}}]).encode())
        elif path == "/v3/projects/paper/versions/26.3/builds":
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps([{"id": 175, "channel": "STABLE", "downloads": {"server:default": {"url": base + "/paper-26.3.jar", "checksums": {"sha256": paper_sha256}}}}]).encode())
        elif path == "/paper-26.3.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(paper_bytes)
        elif path == "/geyser.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(geyser_bytes)
        elif path == "/floodgate.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(floodgate_bytes)
        elif path == "/modrinth/project/chunky/version":
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps([{"version_number": "1.5.66", "version_type": "release", "game_versions": ["26.3"], "files": [{"primary": True, "filename": "Chunky-1.5.66.jar", "url": base + "/chunky.jar", "hashes": {"sha512": chunky_sha512}}]}]).encode())
        elif path == "/modrinth/project/viaversion/version":
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps([{"version_number": "5.9.0", "version_type": "release", "game_versions": ["26.3"], "files": [{"primary": True, "filename": "ViaVersion-5.9.0.jar", "url": base + "/via.jar", "hashes": {"sha512": via_sha512}}]}]).encode())
        elif path == "/chunky.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(chunky_bytes)
        elif path == "/via.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(via_bytes)
        else:
            self.send_response(503); self.end_headers()

with socketserver.TCPServer(("127.0.0.1", 0), Handler) as httpd:
    port = httpd.server_address[1]
    t = threading.Thread(target=httpd.serve_forever, daemon=True)
    t.start()
    base = f"http://127.0.0.1:{port}"
    dl.PURPUR_API_BASE = f"{base}/purpur"
    dl.PAPER_API_BASE = f"{base}/v3/projects/paper"
    dl.MODRINTH_API_BASE = f"{base}/modrinth"
    dl.GEYSER_URL = f"{base}/geyser.jar"
    dl.FLOODGATE_URL = f"{base}/floodgate.jar"

    # ケースA: Purpur 正常取得 + Geyser + Floodgate + Chunky + ViaVersion
    mc_a = os.path.join(tmp, "mc_purpur")
    os.makedirs(mc_a, exist_ok=True)
    sys.argv = ["mc-download-core.py", mc_a, "purpur", "latest", "true"]
    dl.main()
    assert open(os.path.join(mc_a, ".server_version")).read().strip() == "Purpur 26.3 (build #2661)"
    assert os.path.getsize(os.path.join(mc_a, "server.jar")) == len(purpur_bytes)
    assert os.path.getsize(os.path.join(mc_a, "plugins", "Chunky.jar")) == len(chunky_bytes)
    assert os.path.getsize(os.path.join(mc_a, "plugins", "ViaVersion.jar")) == len(via_bytes)

    # ケースB: Purpur API 障害時 -> Paper Fill v3 STABLE 自動フォールバック検証
    fail_purpur["flag"] = True
    # リトライ待機時間をテスト高速化のため短縮
    orig_get = dl.http_get
    dl.http_get = lambda url, retries=1, timeout=10: orig_get(url, retries=1, timeout=10)
    mc_b = os.path.join(tmp, "mc_fallback")
    os.makedirs(mc_b, exist_ok=True)
    sys.argv = ["mc-download-core.py", mc_b, "purpur", "latest", "false"]
    dl.main()
    assert open(os.path.join(mc_b, ".server_version")).read().strip() == "Paper 26.3 (build #175)"
    assert os.path.getsize(os.path.join(mc_b, "server.jar")) == len(paper_bytes)
    assert all("minecraft-gce-hyper/" in ua for ua in seen_uas)
    httpd.shutdown()
    print("  OK: Purpur MD5 / Paper Fill v3 自動フォールバック SHA-256 / Modrinth SHA-512 すべて合格！")
PYEOF

echo "[TEST 4] mc-tune-configs.py: Paper/Purpur/Geyser YAML インデント保持＆冪等性テスト..."
python3 - "$TMP_DIR" <<'PYEOF'
import importlib.util, os, sys

tmp = sys.argv[1]
spec = importlib.util.spec_from_file_location("tune", os.path.join(tmp, "mc-tune-configs.py"))
tune = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tune)

mc_dir = os.path.join(tmp, "mc_tune")
os.makedirs(os.path.join(mc_dir, "config"), exist_ok=True)
os.makedirs(os.path.join(mc_dir, "plugins", "Geyser-Spigot"), exist_ok=True)

with open(os.path.join(mc_dir, "config", "paper-world-defaults.yml"), "w") as f:
    f.write("""chunks:
  delay-chunk-unloads-by: 10s
  max-auto-save-chunks-per-tick: 24
  prevent-moving-into-unloaded-chunks: false
environment:
  optimize-explosions: false
misc:
  redstone-implementation: VANILLA # default
""")

with open(os.path.join(mc_dir, "purpur.yml"), "w") as f:
    f.write("settings:\n  use-alternate-keepalive: false\n")

with open(os.path.join(mc_dir, "plugins", "Geyser-Spigot", "config.yml"), "w") as f:
    f.write("""remote:
  auth-type: online
show-cooldown: false
emote-offhand-workaround: disabled
passthrough-motd: false
compression-level: 6
""")

assert tune.tune_all(mc_dir) is True, "初回チューニングで変更が検知されるべき"
assert tune.tune_all(mc_dir) is False, "2回目は冪等（変更なし）であるべき"

paper_txt = open(os.path.join(mc_dir, "config", "paper-world-defaults.yml")).read()
assert "  redstone-implementation: ALTERNATE_CURRENT # default\n" in paper_txt
assert "  max-auto-save-chunks-per-tick: 8\n" in paper_txt
assert "  optimize-explosions: true\n" in paper_txt
assert "  prevent-moving-into-unloaded-chunks: true\n" in paper_txt

geyser_txt = open(os.path.join(mc_dir, "plugins", "Geyser-Spigot", "config.yml")).read()
assert "  auth-type: floodgate\n" in geyser_txt
assert "emote-offhand-workaround: emotes-and-offhand\n" in geyser_txt
assert "compression-level: 4\n" in geyser_txt
print("  OK: YAML 安全チューニング＆コメント保持＆冪等性テスト合格！")
PYEOF

echo "[TEST 5] mc-watchdog.py: Minecraft Server List Ping (SLP) プロトコル実通信テスト..."
python3 - "$TMP_DIR" <<'PYEOF'
import importlib.util, json, os, socket, sys, threading

tmp = sys.argv[1]
spec = importlib.util.spec_from_file_location("wd", os.path.join(tmp, "mc-watchdog.py"))
wd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wd)

def start_mock_slp(online_count: int):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.bind(("127.0.0.1", 0))
    srv.listen(1)
    port = srv.getsockname()[1]

    def serve():
        conn, _ = srv.accept()
        with conn:
            hlen = wd.read_varint(conn); wd.recv_exact(conn, hlen)
            slen = wd.read_varint(conn); wd.recv_exact(conn, slen)
            payload = json.dumps({"players": {"max": 20, "online": online_count}}).encode("utf-8")
            body = wd.pack_varint(0x00) + wd.pack_varint(len(payload)) + payload
            conn.sendall(wd.pack_varint(len(body)) + body)
        srv.close()

    t = threading.Thread(target=serve, daemon=True)
    t.start()
    return port, t

for expected in (0, 12):
    p, t = start_mock_slp(expected)
    got = wd.query_online_players("127.0.0.1", p, timeout=2.0)
    t.join(timeout=2)
    assert got == expected, f"Expected {expected}, got {got}"
print("  OK: SLP オンライン人数取得 (0人 / 12人) 合格！")
PYEOF

echo "[TEST 6] deploy.sh: マシンタイプ別ディスク判定 & 第1候補 c4d-standard-8 確認..."
bash -c '
  eval "$(sed -n "/^disk_type_for_machine()/,/^}/p" "'"$ROOT_DIR/deploy.sh"'")"
  [[ "$(disk_type_for_machine c4d-standard-8)" == "hyperdisk-balanced" ]]
  [[ "$(disk_type_for_machine c4-standard-8)" == "hyperdisk-balanced" ]]
  [[ "$(disk_type_for_machine n4d-standard-8)" == "hyperdisk-balanced" ]]
  [[ "$(disk_type_for_machine c3d-standard-8)" == "pd-ssd" ]]
  [[ "$(disk_type_for_machine c3-standard-8)" == "pd-ssd" ]]
  [[ "$(disk_type_for_machine c2-standard-8)" == "pd-ssd" ]]
'
grep -q '"c4d-standard-8|"' "$ROOT_DIR/deploy.sh"
grep -q '"c4-standard-8|Intel Granite Rapids"' "$ROOT_DIR/deploy.sh"
echo "  OK: 第1候補 c4d-standard-8 (Zen 5) & 第2候補 c4 Granite Rapids & Hyperdisk 判定合格！"

echo "[TEST 7] cloudshell-bundle.sh: 自己展開テスト..."
HOME="$TMP_DIR/fake_home" bash "$ROOT_DIR/cloudshell-bundle.sh" --extract-only >/dev/null
for rel in deploy.sh mc-gce.sh README.md scripts/vm-startup.sh scripts/vm-shutdown.sh; do
  [[ -f "$TMP_DIR/fake_home/minecraft-gce/$rel" ]]
done
bash -n "$TMP_DIR/fake_home/minecraft-gce/deploy.sh"
echo "  OK: cloudshell-bundle.sh 展開＆整合性チェック合格！"

echo "[TEST 8] 個人情報・シークレット混入ゼロ確認..."
if grep -rnE "gmail\.com|AIza|ghp_|BEGIN PRIVATE KEY" "$ROOT_DIR" --exclude-dir=.git --exclude=verify.sh; then
  echo "[FAIL] 機密情報またはメールアドレスが検出されました！" >&2
  exit 1
fi
echo "  OK: 個人情報・シークレット混入ゼロ確認済み！"

echo "=================================================================="
echo " ✅ 全 8 スイートの自動検証テストに完全合格しました！"
echo "=================================================================="
