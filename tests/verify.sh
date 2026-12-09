#!/usr/bin/env bash
# ==============================================================================
# minecraft-gce v3 総合自動検証テスト (全 10 スイート)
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

echo "[TEST 2] vm-startup.sh 埋め込み Python & Bash スクリプト抽出＆構文検証..."
python3 - "$ROOT_DIR/scripts/vm-startup.sh" "$TMP_DIR" <<'PYEOF'
import os, re, subprocess, sys, py_compile

src = open(sys.argv[1], encoding="utf-8").read()
out_dir = sys.argv[2]

py_blocks = re.findall(r"cat >/usr/local/bin/([a-zA-Z0-9._-]+\.py) <<'PYEOF'\n(.*?)\nPYEOF", src, re.S)
assert len(py_blocks) == 4, f"Expected 4 python blocks, found {len(py_blocks)}: {[b[0] for b in py_blocks]}"
for name, code in py_blocks:
    p = os.path.join(out_dir, name)
    with open(p, "w", encoding="utf-8") as f:
        f.write(code + "\n")
    py_compile.compile(p, doraise=True)
    print(f"  OK (py): {name} ({len(code.splitlines())} lines)")

sh_blocks = re.findall(r"cat >/usr/local/bin/([a-zA-Z0-9._-]+) <<'EOF'\n(.*?)\nEOF", src, re.S)
assert len(sh_blocks) >= 10, f"Expected >=10 bash helper blocks, found {len(sh_blocks)}"
for name, code in sh_blocks:
    p = os.path.join(out_dir, name)
    with open(p, "w", encoding="utf-8") as f:
        f.write(code + "\n")
    subprocess.run(["bash", "-n", p], check=True)
    print(f"  OK (sh): {name} ({len(code.splitlines())} lines)")
PYEOF

echo "[TEST 3] mc-download-core.py: Purpur MD5 / Paper Fill v3 / Modrinth / MCXboxBroadcast (GitHub SHA-256 + Modrinth SHA-512)..."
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
mcxbox_gh_bytes = b"PK\x03\x04" + b"X" * 1_200_000
mcxbox_gh_sha256 = hashlib.sha256(mcxbox_gh_bytes).hexdigest()
mcxbox_mr_bytes = b"PK\x03\x04" + b"M" * 1_150_000
mcxbox_mr_sha512 = hashlib.sha512(mcxbox_mr_bytes).hexdigest()

seen_uas = []
state = {"fail_purpur": False, "fail_gh_mcxbox": False}

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_GET(self):
        seen_uas.append(self.headers.get("User-Agent", ""))
        base = f"http://127.0.0.1:{self.server.server_address[1]}"
        path = self.path.split("?", 1)[0]
        if path == "/purpur" and not state["fail_purpur"]:
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps({"versions": ["1.21.11", "26.2", "26.3"]}).encode())
        elif path == "/purpur/26.3" and not state["fail_purpur"]:
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps({"builds": {"latest": "2661"}}).encode())
        elif path == "/purpur/26.3/2661" and not state["fail_purpur"]:
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps({"result": "SUCCESS", "md5": purpur_md5}).encode())
        elif path == "/purpur/26.3/2661/download" and not state["fail_purpur"]:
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
        elif path == "/gh/mcxbox/latest" and not state["fail_gh_mcxbox"]:
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps({
                "tag_name": "167",
                "assets": [
                    {"name": "MCXboxBroadcastStandalone.jar", "browser_download_url": base + "/wrong.jar"},
                    {"name": "MCXboxBroadcastExtension.jar", "digest": f"sha256:{mcxbox_gh_sha256}", "browser_download_url": base + "/mcxbox-gh.jar"},
                ],
            }).encode())
        elif path == "/mcxbox-gh.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(mcxbox_gh_bytes)
        elif path == "/modrinth/project/mcxboxbroadcast/version":
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps([{
                "version_number": "167-mr",
                "version_type": "release",
                "files": [
                    {"primary": False, "filename": "MCXboxBroadcastStandalone.jar", "url": base + "/wrong.jar", "hashes": {}},
                    {"primary": True, "filename": "MCXboxBroadcastExtension.jar", "url": base + "/mcxbox-mr.jar", "hashes": {"sha512": mcxbox_mr_sha512}},
                ],
            }]).encode())
        elif path == "/mcxbox-mr.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(mcxbox_mr_bytes)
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
    dl.MCXBOX_GITHUB_API = f"{base}/gh/mcxbox/latest"

    # ケースA: Purpur + Geyser + Floodgate + Chunky + ViaVersion + MCXboxBroadcast (GitHub SHA-256)
    mc_a = os.path.join(tmp, "mc_purpur")
    os.makedirs(mc_a, exist_ok=True)
    sys.argv = ["mc-download-core.py", mc_a, "purpur", "latest", "true", "true"]
    dl.main()
    assert open(os.path.join(mc_a, ".server_version")).read().strip() == "Purpur 26.3 (build #2661)"
    assert os.path.getsize(os.path.join(mc_a, "server.jar")) == len(purpur_bytes)
    assert os.path.getsize(os.path.join(mc_a, "plugins", "Chunky.jar")) == len(chunky_bytes)
    assert os.path.getsize(os.path.join(mc_a, "plugins", "ViaVersion.jar")) == len(via_bytes)
    ext_jar = os.path.join(mc_a, "plugins", "Geyser-Spigot", "extensions", "MCXboxBroadcastExtension.jar")
    assert os.path.getsize(ext_jar) == len(mcxbox_gh_bytes)
    assert "build #167 (GitHub)" in open(os.path.join(mc_a, "plugins", "Geyser-Spigot", "extensions", ".mcxbox_version")).read()

    # ケースB: Purpur 障害時 -> Paper Fill v3 STABLE 自動フォールバック + MCXboxBroadcast GitHub障害 -> Modrinth SHA-512 フォールバック
    state["fail_purpur"] = True
    state["fail_gh_mcxbox"] = True
    orig_get = dl.http_get
    dl.http_get = lambda url, retries=1, timeout=10, extra_headers=None: orig_get(url, retries=1, timeout=10, extra_headers=extra_headers)

    mc_b = os.path.join(tmp, "mc_fallback")
    os.makedirs(mc_b, exist_ok=True)
    sys.argv = ["mc-download-core.py", mc_b, "purpur", "latest", "false", "false"]
    dl.main()
    assert open(os.path.join(mc_b, ".server_version")).read().strip() == "Paper 26.3 (build #175)"
    assert os.path.getsize(os.path.join(mc_b, "server.jar")) == len(paper_bytes)

    sys.argv = ["mc-download-core.py", "--mcxbox-only", mc_b]
    dl.main()
    ext_jar_b = os.path.join(mc_b, "plugins", "Geyser-Spigot", "extensions", "MCXboxBroadcastExtension.jar")
    assert os.path.getsize(ext_jar_b) == len(mcxbox_mr_bytes)
    assert "167-mr (Modrinth)" in open(os.path.join(mc_b, "plugins", "Geyser-Spigot", "extensions", ".mcxbox_version")).read()
    assert all("minecraft-gce-hyper/" in ua for ua in seen_uas)
    httpd.shutdown()
    print("  OK: Purpur/Paper/Modrinth/MCXboxBroadcast(GitHub SHA-256 + Modrinth SHA-512) すべて合格！")
PYEOF

echo "[TEST 4] mc-tune-configs.py: Paper/Purpur/Geyser(advertise-addresses)/MCXboxBroadcast 階層YAML＆冪等性テスト..."
python3 - "$TMP_DIR" <<'PYEOF'
import importlib.util, os, sys

tmp = sys.argv[1]
spec = importlib.util.spec_from_file_location("tune", os.path.join(tmp, "mc-tune-configs.py"))
tune = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tune)

mc_dir = os.path.join(tmp, "mc_tune")
os.makedirs(os.path.join(mc_dir, "config"), exist_ok=True)
os.makedirs(os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions", "mcxboxbroadcast"), exist_ok=True)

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
    f.write("""bedrock:
  address: 0.0.0.0
  port: 19132
  signaling:
    mode: builtin
    advertise-addresses: []
    stun-discovery: true
java:
  auth-type: online
gameplay:
  cooldown-type: disabled
motd:
  passthrough-motd: false
advanced:
  bedrock:
    compression-level: 6
""")

with open(os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions", "mcxboxbroadcast", "config.yml"), "w") as f:
    f.write("""session:
  remote-address: 1.2.3.4
  remote-port: auto
friend-sync:
  update-interval: 60
  auto-friend: false
  initial-invite: true
  expiry:
    enabled: true
    days: 15
notifications:
  enabled: false
  webhook-url: ''
""")

assert tune.tune_all(mc_dir, external_ip="34.84.10.20") is True, "初回チューニングで変更が検知されるべき"
assert tune.tune_all(mc_dir, external_ip="34.84.10.20") is False, "同一IPの2回目は冪等（変更なし）であるべき"

geyser_txt = open(os.path.join(mc_dir, "plugins", "Geyser-Spigot", "config.yml")).read()
assert '    advertise-addresses: ["34.84.10.20"]\n' in geyser_txt
assert "    stun-discovery: true\n" in geyser_txt
assert "  auth-type: floodgate\n" in geyser_txt
assert "  cooldown-type: crosshair\n" in geyser_txt
assert "    compression-level: 4\n" in geyser_txt

mcxbox_txt = open(os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions", "mcxboxbroadcast", "config.yml")).read()
assert "  remote-address: auto\n" in mcxbox_txt
assert "  auto-friend: true\n" in mcxbox_txt
assert "    enabled: false\n" in mcxbox_txt
assert "notifications:\n  enabled: false\n" in mcxbox_txt

# 複数行ブロックリスト形式からの IP 更新テスト（次行のコメント・キーを壊さないこと）
with open(os.path.join(mc_dir, "plugins", "Geyser-Spigot", "config.yml"), "w") as f:
    f.write("""bedrock:
  signaling:
    advertise-addresses:
      - 34.84.10.20
    # keep this comment
    stun-discovery: true
""")
assert tune.tune_all(mc_dir, external_ip="35.200.99.88") is True
geyser_txt2 = open(os.path.join(mc_dir, "plugins", "Geyser-Spigot", "config.yml")).read()
assert '    advertise-addresses: ["35.200.99.88"]\n' in geyser_txt2
assert "    # keep this comment\n    stun-discovery: true\n" in geyser_txt2
assert "34.84.10.20" not in geyser_txt2
print("  OK: YAML チューニング (advertise-addresses インライン/ブロック + 階層 friend-sync.expiry) 合格！")
PYEOF

echo "[TEST 5] mc-watch-xbox-auth.py: ログローテーション対応・デバイスコード抽出・認証完了・エラー検知テスト..."
python3 - "$TMP_DIR" <<'PYEOF'
import importlib.util, os, sys, threading, time

tmp = sys.argv[1]
spec = importlib.util.spec_from_file_location("watch", os.path.join(tmp, "mc-watch-xbox-auth.py"))
watch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(watch)

# テストA: ログローテーション (旧ファイル削除→新規作成) + Device Code + Auth OK + Privacy Warning + Session OK
log_file = os.path.join(tmp, "latest.log")
tag_file = os.path.join(tmp, "mcxbox", ".gamertag")
with open(log_file, "w") as f:
    f.write("[00:00:01 INFO]: OLD SESSION Creation of Xbox LIVE session was successful!\n")
st = os.stat(log_file)

def writer_ok():
    time.sleep(0.15)
    os.unlink(log_file)  # Paper/Purpur の再起動ローテーションを模擬 (新 inode)
    with open(log_file, "w") as f:
        f.write("[12:00:01 INFO]: Starting MCXboxBroadcast Extension\n")
        f.flush()
    time.sleep(0.15)
    with open(log_file, "a") as f:
        f.write("[12:00:02 INFO]: To sign in, use a web browser to open the page https://www.microsoft.com/link and enter the code ABCD1234 to authenticate.\n")
        f.flush()
    time.sleep(0.15)
    with open(log_file, "a") as f:
        f.write("[12:00:10 INFO]: Successfully authenticated as SwitchBot99 (2535412345678901) with 3/2000 friends\n")
        f.write("[12:00:11 INFO]: NetherNet signaling started on ID: 1234567890\n")
        f.write("[12:00:12 INFO]: Creation of Xbox LIVE session was successful!\n")
        f.flush()

t = threading.Thread(target=writer_ok, daemon=True)
t.start()
rc = watch.watch_log(log_file, prev_inode=st.st_ino, prev_size=st.st_size, timeout_sec=5, gamertag_out=tag_file, poll_interval=0.05)
t.join(timeout=2)
assert rc == 0, f"Expected rc=0, got {rc}"
assert open(tag_file).read().strip() == "SwitchBot99"

# テストB: 年齢確認エラー (rc=2) 検知
log_age = os.path.join(tmp, "latest_age.log")
with open(log_age, "w") as f:
    f.write("[12:01:00 ERROR]: Authentication failed due to the account requiring age verification.\n")
rc_age = watch.watch_log(log_age, prev_inode=0, prev_size=0, timeout_sec=3, poll_interval=0.05)
assert rc_age == 2, f"Expected rc=2, got {rc_age}"
print("  OK: Xbox Live 認証監視 (ローテーション/Device Code/Gamertag保存/年齢確認検知) 合格！")
PYEOF

echo "[TEST 6] mc-watchdog.py: Minecraft Server List Ping (SLP) プロトコル実通信テスト..."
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

echo "[TEST 7] deploy.sh: マシンタイプ別ディスク判定 & 第1候補 c4d-standard-8 & 新オプション確認..."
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
bash "$ROOT_DIR/deploy.sh" --help | grep -q -- "--static-ip"
bash "$ROOT_DIR/deploy.sh" --help | grep -q -- "--switch-friend"
echo "  OK: deploy.sh 候補順・Hyperdisk 判定・--static-ip / --switch-friend 合格！"

echo "[TEST 8] mc-gce.sh: ヘルプ & setup-switch / static-ip コマンド確認..."
bash "$ROOT_DIR/mc-gce.sh" --help | grep -q "setup-switch"
bash "$ROOT_DIR/mc-gce.sh" --help | grep -q "static-ip"
echo "  OK: mc-gce.sh コマンドインタフェース合格！"

echo "[TEST 9] cloudshell-bundle.sh: 自己展開テスト..."
HOME="$TMP_DIR/fake_home" bash "$ROOT_DIR/cloudshell-bundle.sh" --extract-only >/dev/null
for rel in deploy.sh mc-gce.sh README.md scripts/vm-startup.sh scripts/vm-shutdown.sh; do
  [[ -f "$TMP_DIR/fake_home/minecraft-gce/$rel" ]]
done
bash -n "$TMP_DIR/fake_home/minecraft-gce/deploy.sh"
bash -n "$TMP_DIR/fake_home/minecraft-gce/mc-gce.sh"
echo "  OK: cloudshell-bundle.sh 展開＆整合性チェック合格！"

echo "[TEST 10] 個人情報・シークレット混入ゼロ確認..."
if grep -rnE "gmail\.com|AIza|ghp_|BEGIN PRIVATE KEY" "$ROOT_DIR" --exclude-dir=.git --exclude=verify.sh; then
  echo "[FAIL] 機密情報またはメールアドレスが検出されました！" >&2
  exit 1
fi
echo "  OK: 個人情報・シークレット混入ゼロ確認済み！"

echo "=================================================================="
echo " ✅ 全 10 スイートの自動検証テストに完全合格しました！"
echo "=================================================================="
