#!/usr/bin/env bash
# ==============================================================================
# minecraft-gce v4.7 総合自動検証テスト (全 17 スイート)
# ==============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "[TEST 1] vm-startup.sh & cloudshell-bundle.sh 再生成 + 全シェルスクリプト構文検証..."
chmod +x "$ROOT_DIR/deploy.sh" "$ROOT_DIR/mc-gce.sh" \
  "$ROOT_DIR/scripts/build-vm-startup.sh" "$ROOT_DIR/scripts/build-bundle.sh" \
  "$ROOT_DIR/scripts/vm-shutdown.sh" "$ROOT_DIR/scripts/wake-gateway-startup.sh"

bash "$ROOT_DIR/scripts/build-bundle.sh"

for f in \
  "$ROOT_DIR/deploy.sh" \
  "$ROOT_DIR/mc-gce.sh" \
  "$ROOT_DIR/scripts/vm-startup.sh" \
  "$ROOT_DIR/scripts/vm-shutdown.sh" \
  "$ROOT_DIR/scripts/wake-gateway-startup.sh" \
  "$ROOT_DIR/scripts/build-vm-startup.sh" \
  "$ROOT_DIR/scripts/build-bundle.sh" \
  "$ROOT_DIR/cloudshell-bundle.sh"; do
  bash -n "$f"
  echo "  OK: $(basename "$f")"
done

STARTUP_BYTES=$(wc -c <"$ROOT_DIR/scripts/vm-startup.sh")
[[ "$STARTUP_BYTES" -lt 240000 ]] || { echo "[FAIL] vm-startup.sh exceeds 240KB: $STARTUP_BYTES" >&2; exit 1; }
echo "  OK: vm-startup.sh size = ${STARTUP_BYTES} bytes (< 256 KiB GCE limit)"

echo "[TEST 2] vm-files/ 全 12 Python モジュール構文コンパイル + vm-startup.sh 埋め込みシェルスクリプト検証..."
python3 - "$ROOT_DIR" "$TMP_DIR" <<'PYEOF'
import glob, os, py_compile, re, subprocess, sys

root, tmp = sys.argv[1], sys.argv[2]
py_files = sorted(glob.glob(os.path.join(root, "vm-files", "*.py")))
assert len(py_files) == 12, f"Expected 12 python modules in vm-files/, found {len(py_files)}"
for p in py_files:
    py_compile.compile(p, doraise=True)
    print(f"  OK (py): {os.path.basename(p)}")

src = open(os.path.join(root, "scripts", "vm-startup.sh"), encoding="utf-8").read()
sh_blocks = re.findall(r"cat >/usr/local/bin/([a-zA-Z0-9._-]+) <<'([A-Z_]+)'\n(.*?)\n\2", src, re.S)
assert len(sh_blocks) >= 10, f"Expected >=10 bash helper scripts, found {len(sh_blocks)}"
for name, _delim, code in sh_blocks:
    out_p = os.path.join(tmp, name)
    with open(out_p, "w", encoding="utf-8") as f:
        f.write(code + "\n")
    subprocess.run(["bash", "-n", out_p], check=True)
    print(f"  OK (sh): {name}")
PYEOF

echo "[TEST 3] mc_download_core.py: Purpur MD5 / Paper Fill v3 / Modrinth / MCXboxBroadcast (GitHub+Modrinth) + .prev ロールバック退避..."
python3 - "$ROOT_DIR/vm-files" "$TMP_DIR" <<'PYEOF'
import hashlib, http.server, io, json, os, socketserver, sys, threading, zipfile

sys.path.insert(0, sys.argv[1])
tmp = sys.argv[2]
import mc_download_core as dl

def make_valid_jar(tag: bytes, pad: int) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_STORED) as zf:
        zf.writestr("META-INF/MANIFEST.MF", "Manifest-Version: 1.0\n")
        zf.writestr("payload.bin", tag + b"0" * pad)
    return buf.getvalue()

purpur_bytes = make_valid_jar(b"PURPUR", 5_100_000)
purpur_md5 = hashlib.md5(purpur_bytes).hexdigest()
paper_bytes = make_valid_jar(b"PAPER", 5_050_000)
paper_sha256 = hashlib.sha256(paper_bytes).hexdigest()
geyser_bytes = make_valid_jar(b"GEYSER", 1_050_000)
floodgate_bytes = make_valid_jar(b"FLOOD", 250_000)
chunky_bytes = make_valid_jar(b"CHUNKY", 80_000)
chunky_sha512 = hashlib.sha512(chunky_bytes).hexdigest()
via_bytes = make_valid_jar(b"VIA", 80_000)
via_sha512 = hashlib.sha512(via_bytes).hexdigest()
mcxbox_gh_bytes = make_valid_jar(b"XBOXGH", 1_050_000)
mcxbox_gh_sha256 = hashlib.sha256(mcxbox_gh_bytes).hexdigest()
mcxbox_mr_bytes = make_valid_jar(b"XBOXMR", 1_060_000)
mcxbox_mr_sha512 = hashlib.sha512(mcxbox_mr_bytes).hexdigest()

state = {"fail_purpur": False, "fail_gh_mcxbox": False}

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_GET(self):
        base = f"http://127.0.0.1:{self.server.server_address[1]}"
        path = self.path.split("?", 1)[0]
        if path == "/purpur" and not state["fail_purpur"]:
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps({"versions": ["26.3"]}).encode())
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
            self.wfile.write(json.dumps({"versions": [{"version": {"id": "26.3"}}]}).encode())
        elif path == "/v3/projects/paper/versions/26.3/builds":
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps([{"id": 175, "channel": "STABLE", "downloads": {"server:default": {"url": base + "/paper.jar", "checksums": {"sha256": paper_sha256}}}}]).encode())
        elif path == "/paper.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(paper_bytes)
        elif path == "/geyser.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(geyser_bytes)
        elif path == "/floodgate.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(floodgate_bytes)
        elif path == "/modrinth/project/chunky/version":
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps([{"version_number": "1.5.66", "version_type": "release", "game_versions": ["26.3"], "files": [{"primary": True, "filename": "Chunky.jar", "url": base + "/chunky.jar", "hashes": {"sha512": chunky_sha512}}]}]).encode())
        elif path == "/modrinth/project/viaversion/version":
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps([{"version_number": "5.9.0", "version_type": "release", "game_versions": ["26.3"], "files": [{"primary": True, "filename": "Via.jar", "url": base + "/via.jar", "hashes": {"sha512": via_sha512}}]}]).encode())
        elif path == "/chunky.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(chunky_bytes)
        elif path == "/via.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(via_bytes)
        elif path == "/gh/mcxbox/latest" and not state["fail_gh_mcxbox"]:
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps({"tag_name": "167", "assets": [{"name": "MCXboxBroadcastExtension.jar", "digest": f"sha256:{mcxbox_gh_sha256}", "browser_download_url": base + "/mcxbox-gh.jar"}]}).encode())
        elif path == "/mcxbox-gh.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(mcxbox_gh_bytes)
        elif path == "/modrinth/project/mcxboxbroadcast/version":
            self.send_response(200); self.end_headers()
            self.wfile.write(json.dumps([{"version_number": "167-mr", "version_type": "release", "files": [{"primary": True, "filename": "MCXboxBroadcastExtension.jar", "url": base + "/mcxbox-mr.jar", "hashes": {"sha512": mcxbox_mr_sha512}}]}]).encode())
        elif path == "/mcxbox-mr.jar":
            self.send_response(200); self.end_headers(); self.wfile.write(mcxbox_mr_bytes)
        else:
            self.send_response(503); self.end_headers()

with socketserver.TCPServer(("127.0.0.1", 0), Handler) as httpd:
    port = httpd.server_address[1]
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{port}"
    dl.PURPUR_API_BASE = f"{base}/purpur"
    dl.PAPER_API_BASE = f"{base}/v3/projects/paper"
    dl.MODRINTH_API_BASE = f"{base}/modrinth"
    dl.GEYSER_URL = f"{base}/geyser.jar"
    dl.FLOODGATE_URL = f"{base}/floodgate.jar"
    dl.MCXBOX_GITHUB_API = f"{base}/gh/mcxbox/latest"

    mc_a = os.path.join(tmp, "mc_a")
    sys.argv = ["mc_download_core.py", mc_a, "purpur", "latest", "true", "true"]
    dl.main()
    assert os.path.getsize(os.path.join(mc_a, "server.jar")) == len(purpur_bytes)
    assert os.path.getsize(os.path.join(mc_a, "plugins", "Geyser-Spigot", "extensions", "MCXboxBroadcastExtension.jar")) == len(mcxbox_gh_bytes)

    # 再ダウンロードで .prev バックアップが作られ、障害フォールバックが動作すること
    state["fail_purpur"] = True
    state["fail_gh_mcxbox"] = True
    orig_get = dl.http_get
    dl.http_get = lambda url, retries=1, timeout=10, extra_headers=None: orig_get(url, retries=1, timeout=10, extra_headers=extra_headers)
    dl.repair_component(mc_a, "server", "purpur", "latest")
    assert os.path.exists(os.path.join(mc_a, "server.jar.prev"))
    assert os.path.getsize(os.path.join(mc_a, "server.jar")) == len(paper_bytes)
    dl.repair_component(mc_a, "mcxbox")
    assert os.path.getsize(os.path.join(mc_a, "plugins", "Geyser-Spigot", "extensions", "MCXboxBroadcastExtension.jar")) == len(mcxbox_mr_bytes)
    httpd.shutdown()
    print("  OK: 実 ZIP CRC 検証 + 全フォールバック + .prev 退避テスト合格！")
PYEOF

echo "[TEST 4] mc_tune_configs.py: 全 7 設定エンジン極限チューニング (LZ4 / paper-global / paper-world / pufferfish / spigot / Geyser / 20秒招待)..."
python3 - "$ROOT_DIR/vm-files" "$TMP_DIR" <<'PYEOF'
import os, sys
sys.path.insert(0, sys.argv[1])
import mc_tune_configs as tune

mc_dir = os.path.join(sys.argv[2], "mc_tune")
os.makedirs(os.path.join(mc_dir, "config"), exist_ok=True)
os.makedirs(os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions", "mcxboxbroadcast"), exist_ok=True)
props = os.path.join(mc_dir, "server.properties")
pglobal = os.path.join(mc_dir, "config", "paper-global.yml")
pworld = os.path.join(mc_dir, "config", "paper-world-defaults.yml")
puffer = os.path.join(mc_dir, "pufferfish.yml")
spigot = os.path.join(mc_dir, "spigot.yml")
geyser = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "config.yml")
mcxbox = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions", "mcxboxbroadcast", "config.yml")

open(props, "w").write("server-port=25565\nsync-chunk-writes=true\nnetwork-compression-threshold=256\n")
open(pglobal, "w").write(
    "chunk-system:\n  io-threads: -1\n  worker-threads: -1\n"
    "chunk-loading-basic:\n  player-max-chunk-generate-rate: -1.0\n  player-max-chunk-load-rate: 100.0\n  player-max-chunk-send-rate: 75.0\n"
    "chunk-loading-advanced:\n  auto-config-send-distance: false\n"
    "misc:\n  region-file-cache-size: 256\n  max-joins-per-tick: 5\n"
)
open(pworld, "w").write(
    "chunks:\n  delay-chunk-unloads-by: 10s\n  flush-regions-on-save: true\n  max-auto-save-chunks-per-tick: 24\n  prevent-moving-into-unloaded-chunks: false\n"
    "collisions:\n  max-entity-collisions: 8\n"
    "entities:\n  armor-stands:\n    do-collision-entity-lookups: true\n  spawning:\n    alt-item-despawn-rate:\n      enabled: false\n    per-player-mob-spawns: false\n"
    "environment:\n  optimize-explosions: false\n"
    "hopper:\n  disable-move-event: false\n  ignore-occluding-blocks: false\n"
    "misc:\n  redstone-implementation: VANILLA\n"
)
open(puffer, "w").write(
    "dab:\n  enabled: false\n  start-distance: 12\n  max-tick-freq: 20\n  activation-dist-mod: 7\n"
    "enable-async-mob-spawning: false\nenable-suffocation-optimization: false\ninactive-goal-selector-throttle: false\n"
    "misc:\n  disable-method-profiler: false\n"
)
open(spigot, "w").write(
    "settings:\n  netty-threads: 4\n"
    "world-settings:\n  default:\n    hanging-tick-frequency: 100\n    merge-radius:\n      item: 2.5\n      exp: 3.0\n"
)
open(geyser, "w").write("bedrock:\n  port: 19132\n  compression-level: 6\n  signaling:\n    advertise-addresses: []\njava:\n  auth-type: online\n")
open(mcxbox, "w").write("session:\n  remote-address: 1.2.3.4\nfriend-sync:\n  update-interval: 60\n  auto-friend: false\n  initial-invite: false\n  expiry:\n    enabled: true\nnotifications:\n  enabled: false\n")

assert tune.tune_all(mc_dir, external_ip="34.84.1.2", bedrock_port=19133, ncpu=8) is True
assert tune.tune_all(mc_dir, external_ip="34.84.1.2", bedrock_port=19133, ncpu=8) is False
assert os.path.exists(props + ".bak") and os.path.exists(pglobal + ".bak") and os.path.exists(puffer + ".bak")
assert "region-file-compression=lz4\n" in open(props).read()
assert "network-compression-threshold=512\n" in open(props).read()
ptxt = open(pglobal).read()
assert "  worker-threads: 6\n" in ptxt and "  io-threads: 4\n" in ptxt
assert "  player-max-chunk-load-rate: -1.0\n" in ptxt and "  player-max-chunk-send-rate: 300.0\n" in ptxt
assert "  region-file-cache-size: 1024\n" in ptxt
wtxt = open(pworld).read()
assert "  redstone-implementation: ALTERNATE_CURRENT\n" in wtxt
assert "  disable-move-event: true\n" in wtxt and "  max-entity-collisions: 2\n" in wtxt
pftxt = open(puffer).read()
assert "  enabled: true\n" in pftxt and "enable-async-mob-spawning: true\n" in pftxt and "  disable-method-profiler: true\n" in pftxt
stxt = open(spigot).read()
assert "  netty-threads: 8\n" in stxt and "      item: 3.5\n" in stxt
gtxt = open(geyser).read()
assert 'advertise-addresses: ["34.84.1.2"]' in gtxt and "  port: 19133\n" in gtxt and "  compression-level: 1\n" in gtxt
mtxt = open(mcxbox).read()
assert "  update-interval: 20\n" in mtxt and "  initial-invite: true\n" in mtxt and "    enabled: false\n" in mtxt
print("  OK: 全 7 設定エンジン極限チューニング (LZ4/6worker/4io/300send/DAB/Netty8/Geyser1/20s招待) 合格！")
PYEOF

echo "[TEST 5] mc_watchdog.py: 15分無操作自動停止 (サーバー停止/クラッシュ中も確実にカウント!) & SLP テスト..."
python3 - "$ROOT_DIR/vm-files" "$TMP_DIR" <<'PYEOF'
import json, os, socket, sys, threading, time
sys.path.insert(0, sys.argv[1])
tmp = sys.argv[2]
import mc_lib as lib
import mc_watchdog as wd

lib.STATE_DIR = os.path.join(tmp, "wd_state")
lib.WATCHDOG_ENV = os.path.join(tmp, "wd.env")
lib.EVENTS_LOG = os.path.join(tmp, "wd_events.jsonl")
wd.WARN5_FILE = os.path.join(lib.STATE_DIR, "warned_5m")
wd.WARN1_FILE = os.path.join(lib.STATE_DIR, "warned_1m")
wd.IDLE_WARN5_FILE = os.path.join(lib.STATE_DIR, "idle_warned_5m")
wd.IDLE_WARN1_FILE = os.path.join(lib.STATE_DIR, "idle_warned_1m")
os.makedirs(lib.STATE_DIR, exist_ok=True)
lib.save_env_file(lib.WATCHDOG_ENV, {"IDLE_STOP_MIN": "15", "AUTO_STOP_MIN": "65", "STARTUP_GRACE_MIN": "5"})
# グレース期間経過済み & 最終操作は2分前 & サーバー停止中 (SLP=None)
old_ts = int(time.time()) - 600
lib.atomic_write(os.path.join(lib.STATE_DIR, "boot_epoch"), f"{old_ts}\n")
lib.atomic_write(os.path.join(lib.STATE_DIR, "last_activity_epoch"), f"{old_ts}\n")
lib.atomic_write(os.path.join(lib.STATE_DIR, "idle_minutes"), "0\n")
lib.load_slots = lambda: [{"id": "main", "dir": tmp, "java_port": 59999, "tmux_socket": "none", "service": "none"}]
lib.slot_tmux_alive = lambda s: False

for i in range(1, 15):
    r = wd.check_once(dry_run=True)
    assert r == f"idle:{i}/15", f"tick {i}: got {r}"
r15 = wd.check_once(dry_run=True)
assert r15 == "shutdown:idle", f"Expected shutdown:idle on 15th min, got {r15}"

# 実 SLP モックサーバーでプレイヤー>0 時にアイドルリセット確認
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.bind(("127.0.0.1", 0))
srv.listen(1)
p = srv.getsockname()[1]
def serve():
    c, _ = srv.accept()
    with c:
        h = lib.read_varint(c); lib.recv_exact(c, h)
        s = lib.read_varint(c); lib.recv_exact(c, s)
        pay = json.dumps({"players": {"max": 20, "online": 3, "sample": [{"name": "Alice"}]}}).encode()
        b = lib.pack_varint(0x00) + lib.pack_varint(len(pay)) + pay
        c.sendall(lib.pack_varint(len(b)) + b)
    srv.close()
t = threading.Thread(target=serve, daemon=True); t.start()
lib.load_slots = lambda: [{"id": "main", "dir": tmp, "java_port": p, "tmux_socket": "none", "service": "none"}]
res_act = wd.check_once(dry_run=True)
t.join(timeout=2)
assert res_act == "active:players=3", f"Expected active:players=3, got {res_act}"
assert open(os.path.join(lib.STATE_DIR, "idle_minutes")).read().strip() == "0"
print("  OK: 15分無操作自動停止 (停止中含む) & SLP プレイヤーリセットテスト合格！")
PYEOF

echo "[TEST 6] mc_healer.py: 破損JARロールバック / 破損YAML復元 / 孤立session.lock除去 / プラグイン自動隔離 / 10項目診断..."
python3 - "$ROOT_DIR/vm-files" "$TMP_DIR" <<'PYEOF'
import io, os, sys, zipfile
sys.path.insert(0, sys.argv[1])
tmp = sys.argv[2]
import mc_lib as lib
import mc_healer as healer

lib.STATE_DIR = os.path.join(tmp, "h_state")
lib.EVENTS_LOG = os.path.join(tmp, "h_events.jsonl")
healer.HEALER_STATE_FILE = os.path.join(lib.STATE_DIR, "healer_state.json")
mc = os.path.join(tmp, "mc_heal")
os.makedirs(os.path.join(mc, "plugins", "Geyser-Spigot"), exist_ok=True)
os.makedirs(os.path.join(mc, "world"), exist_ok=True)
os.makedirs(os.path.join(mc, "logs"), exist_ok=True)

def write_good_jar(path, pad=200_000):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_STORED) as zf:
        zf.writestr("META-INF/MANIFEST.MF", "Manifest-Version: 1.0\n")
        zf.writestr("a.class", b"x" * pad)
    open(path, "wb").write(buf.getvalue())

# 破損した server.jar + 正常な .good バックアップ -> 自動ロールバック検証
write_good_jar(os.path.join(mc, "server.jar.good"), pad=5_050_000)
open(os.path.join(mc, "server.jar"), "wb").write(b"CORRUPTED_BYTES")
write_good_jar(os.path.join(mc, "plugins", "Geyser-Spigot.jar"), pad=1_050_000)
write_good_jar(os.path.join(mc, "plugins", "floodgate-spigot.jar"), pad=250_000)
slot = {"id": "main", "dir": mc, "java_port": 25565, "bedrock_port": 19132, "tmux_socket": "mc-srv", "service": "minecraft.service"}

acts = healer.check_and_heal_jars(slot, dry_run=False)
assert any("jar_rollback:server:.good" in a for a in acts), f"Expected rollback, got {acts}"
ok, _ = lib.verify_jar_integrity(os.path.join(mc, "server.jar"), 5_000_000)
assert ok, "server.jar should be valid after rollback"

# 破損 YAML -> .bak 自動復元 + eula.txt 自動修復
open(os.path.join(mc, "eula.txt"), "w").write("eula=false\n")
open(os.path.join(mc, "purpur.yml"), "w").write("broken: [yaml")
open(os.path.join(mc, "purpur.yml.bak"), "w").write("settings:\n  use-alternate-keepalive: true\n")
open(os.path.join(mc, "logs", "latest.log"), "w").write("[ERROR] org.yaml.snakeyaml.scanner.ScannerException: mapping values\n")
cacts = healer.check_and_heal_configs(slot, dry_run=False)
assert "fix_eula" in cacts and "restore_yaml:purpur.yml" in cacts
assert "eula=true" in open(os.path.join(mc, "eula.txt")).read()
assert "use-alternate-keepalive: true" in open(os.path.join(mc, "purpur.yml")).read()

# 孤立 session.lock 自動除去
open(os.path.join(mc, "world", "session.lock"), "wb").write(b"1234")
removed = healer.cleanup_stale_session_locks(mc, "main")
assert "world/session.lock" in removed and not os.path.exists(os.path.join(mc, "world", "session.lock"))

# クラッシュ原因プラグイン自動特定 & 隔離
write_good_jar(os.path.join(mc, "plugins", "Chunky.jar"), pad=30_000)
open(os.path.join(mc, "logs", "latest.log"), "w").write("[ERROR] Error occurred while enabling Chunky\njava.lang.NoSuchMethodError at org.pop4959.chunky.Chunky.onEnable\n")
bad = healer.detect_offending_optional_plugin(mc)
assert bad == "Chunky.jar", f"Expected Chunky.jar, got {bad}"
assert healer.quarantine_plugin(mc, bad, "main") is True
assert not os.path.exists(os.path.join(mc, "plugins", "Chunky.jar"))
assert len(os.listdir(os.path.join(mc, "plugins", ".quarantine"))) == 1

# 10項目レポート検証
rep = healer.build_health_report(slot, {"circuit_open": False})
assert len(rep["checks"]) == 10
print("  OK: 自己修復エンジン (ロールバック/YAML復元/lock除去/自動隔離/10項目診断) 完全合格！")
PYEOF

echo "[TEST 7] mc_multi.py: 最大4並列サーバー作成・ポート自動割当・main保護テスト..."
python3 - "$ROOT_DIR/vm-files" "$TMP_DIR" <<'PYEOF'
import io, os, sys, zipfile
sys.path.insert(0, sys.argv[1])
tmp = sys.argv[2]
import mc_lib as lib
import mc_multi as multi

lib.STATE_DIR = os.path.join(tmp, "m_state")
lib.EVENTS_LOG = os.path.join(tmp, "m_events.jsonl")
lib.MC_MAIN_DIR = os.path.join(tmp, "mc_main")
lib.MC_INSTANCES_DIR = os.path.join(tmp, "mc_inst")
lib.SLOTS_REGISTRY = os.path.join(tmp, "slots.json")
os.makedirs(os.path.join(lib.MC_MAIN_DIR, "plugins", "Geyser-Spigot"), exist_ok=True)
buf = io.BytesIO()
with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_STORED) as zf:
    zf.writestr("META-INF/MANIFEST.MF", "Manifest-Version: 1.0\n")
    zf.writestr("a.bin", b"A" * 5_050_000)
open(os.path.join(lib.MC_MAIN_DIR, "server.jar"), "wb").write(buf.getvalue())
open(os.path.join(lib.MC_MAIN_DIR, "plugins", "Geyser-Spigot", "config.yml"), "w").write("bedrock:\n  port: 19132\n  signaling:\n    advertise-addresses: []\n")

s2 = multi.create_slot("creative", memory_gb=4, gamemode="creative", auto_start=False)
s3 = multi.create_slot("pvp", memory_gb=4, gamemode="survival", auto_start=False)
s4 = multi.create_slot("event", memory_gb=4, gamemode="adventure", auto_start=False)
assert (s2["java_port"], s2["bedrock_port"]) == (25566, 19133)
assert (s3["java_port"], s3["bedrock_port"]) == (25567, 19134)
assert (s4["java_port"], s4["bedrock_port"]) == (25568, 19135)
assert "  port: 19133\n" in open(os.path.join(s2["dir"], "plugins", "Geyser-Spigot", "config.yml")).read()

try:
    multi.create_slot("sub5", memory_gb=4, auto_start=False)
    raise AssertionError("5th slot should fail")
except RuntimeError:
    pass

try:
    multi.delete_slot("main")
    raise AssertionError("main delete should fail")
except ValueError:
    pass
print("  OK: 4並列スロット生成・Geyserポート自動分離・上限/main保護テスト合格！")
PYEOF

echo "[TEST 8] mc_panel.py: Web管理サイト実HTTP起動・256bit認証・API・パストラバーサル防御テスト..."
python3 - "$ROOT_DIR/vm-files" "$TMP_DIR" <<'PYEOF'
import json, os, sys, threading, urllib.error, urllib.request
sys.path.insert(0, sys.argv[1])
tmp = sys.argv[2]
import mc_lib as lib
import mc_panel as panel

lib.STATE_DIR = os.path.join(tmp, "p_state")
lib.WATCHDOG_ENV = os.path.join(tmp, "p_wd.env")
lib.EVENTS_LOG = os.path.join(tmp, "p_events.jsonl")
lib.MC_MAIN_DIR = os.path.join(tmp, "p_mc")
lib.SLOTS_REGISTRY = os.path.join(tmp, "p_slots.json")
os.makedirs(os.path.join(lib.MC_MAIN_DIR, "logs"), exist_ok=True)
os.makedirs(os.path.join(lib.MC_MAIN_DIR, "backups"), exist_ok=True)
lib.write_properties(os.path.join(lib.MC_MAIN_DIR, "server.properties"), {"motd": "Panel Test", "difficulty": "normal"})
lib.save_env_file(lib.WATCHDOG_ENV, {"IDLE_STOP_MIN": "15", "AUTO_STOP_MIN": "65"})
panel.PANEL_TOKEN = "test-secret-token-256bit-value"
panel.UI_HTML_PATH = os.path.join(sys.argv[1], "mc-panel-ui.html")
panel.billing.LEDGER_FILE = os.path.join(tmp, "p_billing.json")
panel.billing.META_SYNC_FILE = os.path.join(tmp, "p_billing_meta.json")

httpd = panel.ThreadedHTTPServer(("127.0.0.1", 0), panel.PanelHandler)
port = httpd.server_address[1]
threading.Thread(target=httpd.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{port}"

try:
    # 1) 未認証 API は必ず 401
    try:
        urllib.request.urlopen(f"{base}/api/overview", timeout=3)
        raise AssertionError("Expected 401")
    except urllib.error.HTTPError as e:
        assert e.code == 401

    # 2) トークン付き GET / で HttpOnly Cookie 発行 & UI 返却
    with urllib.request.urlopen(f"{base}/?token={panel.PANEL_TOKEN}", timeout=3) as r:
        assert r.status == 200
        assert "HttpOnly" in (r.headers.get("Set-Cookie") or "")
        body_html = r.read().decode("utf-8")
        assert "GCE Hyper Minecraft Command Center" in body_html
        assert "tab-billing" in body_html

    # 3) 認証済み API: overview / billing / calibrate / config 保存 / turbo
    hdr = {"X-MC-Token": panel.PANEL_TOKEN, "Content-Type": "application/json"}
    ov = json.loads(urllib.request.urlopen(urllib.request.Request(f"{base}/api/overview", headers=hdr), timeout=3).read())
    assert "hardware" in ov and "slots" in ov and "billing" in ov and ov["activity"]["idle_stop_min"] == 15

    b_get = json.loads(urllib.request.urlopen(urllib.request.Request(f"{base}/api/billing", headers=hdr), timeout=3).read())
    assert b_get["credit_total_usd"] == 300.0 and "forecasts_90d" in b_get

    req_cal = urllib.request.Request(
        f"{base}/api/billing/calibrate",
        data=json.dumps({"actual_spent_usd": 12.34, "usd_jpy_rate": 150, "trial_start_iso": "2026-12-09"}).encode(),
        headers=hdr, method="POST"
    )
    res_cal = json.loads(urllib.request.urlopen(req_cal, timeout=3).read())
    assert res_cal["ok"] is True and abs(res_cal["billing"]["total_usd"] - 12.34) < 0.01

    req_cfg = urllib.request.Request(
        f"{base}/api/config",
        data=json.dumps({"slot": "main", "file": "server.properties", "properties": {"motd": "Updated MOTD", "difficulty": "hard"}}).encode(),
        headers=hdr, method="POST"
    )
    res_cfg = json.loads(urllib.request.urlopen(req_cfg, timeout=3).read())
    assert res_cfg["ok"] is True
    assert lib.read_properties(os.path.join(lib.MC_MAIN_DIR, "server.properties"))["difficulty"] == "hard"

    # 4) パストラバーサル攻撃拒否テスト (400)
    try:
        urllib.request.urlopen(urllib.request.Request(f"{base}/api/backups/download?slot=main&name=../../etc/passwd", headers=hdr), timeout=3)
        raise AssertionError("Expected 400 on traversal")
    except urllib.error.HTTPError as e:
        assert e.code == 400
finally:
    httpd.shutdown()
print("  OK: Web 管理サイト実 HTTP 認証・API・高精度課金/校正・設定保存・パストラバーサル防御すべて合格！")
PYEOF

echo "[TEST 9] mc_wake_proxy.py: 停止中 GET Ping は VM を起こさず、POST 参加時のみ自動起動するテスト..."
python3 - "$ROOT_DIR/vm-files" <<'PYEOF'
import http.server, socketserver, sys, threading, urllib.error, urllib.request
sys.path.insert(0, sys.argv[1])
import mc_wake_proxy as wp

# 上流モック Geyser サーバー
class UpstreamGeyser(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        self.send_response(200); self.send_header("Content-Length", "10"); self.end_headers()
        self.wfile.write(b"ICE_ANSWER")

up_srv = socketserver.TCPServer(("127.0.0.1", 0), UpstreamGeyser)
up_port = up_srv.server_address[1]
threading.Thread(target=up_srv.serve_forever, daemon=True).start()

wake_calls = {"count": 0, "running": False}
wp.TARGET_BEDROCK_PORT = up_port
wp.describe_target_vm = lambda force_refresh=False: ("RUNNING", "127.0.0.1") if wake_calls["running"] else ("TERMINATED", "")
def fake_start():
    wake_calls["count"] += 1
    wake_calls["running"] = True
    return True
wp.start_target_vm = fake_start

proxy_srv = wp.ThreadedHTTPServer(("127.0.0.1", 0), wp.WakeSignalingHandler)
p_port = proxy_srv.server_address[1]
threading.Thread(target=proxy_srv.serve_forever, daemon=True).start()

try:
    # 1) 停止中の GET Ping -> 503 を返し、VM は絶対に起動しない！
    try:
        urllib.request.urlopen(f"http://127.0.0.1:{p_port}/probe", timeout=3)
        raise AssertionError("Expected 503 while sleeping")
    except urllib.error.HTTPError as e:
        assert e.code == 503
    assert wake_calls["count"] == 0, "GET ping must NOT wake the VM!"

    # 2) Switch プレイヤー参加 (POST SDP Offer) -> 自動起動して上流へ透過転送！
    req = urllib.request.Request(f"http://127.0.0.1:{p_port}/signal", data=b"v=0\r\na=candidate:1", method="POST")
    with urllib.request.urlopen(req, timeout=5) as r:
        assert r.status == 200 and r.read() == b"ICE_ANSWER"
    assert wake_calls["count"] == 1, "POST join MUST wake the VM!"
finally:
    proxy_srv.shutdown()
    up_srv.shutdown()
print("  OK: Wake-on-Join プロキシ (GET スリープ維持 / POST 参加時自動起動＆転送) 完全合格！")
PYEOF

echo "[TEST 10] mc_watch_xbox_auth.py: ログローテーション対応・デバイスコード・認証完了テスト..."
python3 - "$ROOT_DIR/vm-files" "$TMP_DIR" <<'PYEOF'
import os, sys, threading, time
sys.path.insert(0, sys.argv[1])
tmp = sys.argv[2]
import mc_watch_xbox_auth as watch

log_file = os.path.join(tmp, "latest_xbox.log")
tag_file = os.path.join(tmp, "xbox_tag")
open(log_file, "w").write("OLD Creation of Xbox LIVE session was successful!\n")
st = os.stat(log_file)
def writer():
    time.sleep(0.1)
    os.unlink(log_file)
    open(log_file, "w").write(
        "To sign in, use a web browser to open the page https://www.microsoft.com/link and enter the code ZZZZ9999 to authenticate.\n"
        "Successfully authenticated as HyperBot01 (2535000000) with 1/2000 friends\n"
        "Creation of Xbox LIVE session was successful!\n"
    )
t = threading.Thread(target=writer, daemon=True); t.start()
rc = watch.watch_log(log_file, prev_inode=st.st_ino, prev_size=st.st_size, timeout_sec=4, gamertag_out=tag_file, poll_interval=0.05)
t.join(timeout=2)
assert rc == 0 and open(tag_file).read().strip() == "HyperBot01"
print("  OK: Xbox 認証リアルタイム監視テスト合格！")
PYEOF

echo "[TEST 11] deploy.sh: バリデーション拒否 & マシン/Hyperdisk 判定確認..."
! bash "$ROOT_DIR/deploy.sh" --name "BAD_NAME" --accept-eula >/dev/null 2>&1
! bash "$ROOT_DIR/deploy.sh" --idle-stop-min "abc" --accept-eula >/dev/null 2>&1
bash -c '
  eval "$(sed -n "/^disk_type_for_machine()/,/^}/p" "'"$ROOT_DIR/deploy.sh"'")"
  [[ "$(disk_type_for_machine c4d-standard-8)" == "hyperdisk-balanced" ]]
  [[ "$(disk_type_for_machine c3d-standard-8)" == "pd-ssd" ]]
'
echo "  OK: deploy.sh バリデーション & ディスク判定合格！"

echo "[TEST 12] mc-gce.sh: v4.7 ULTRA コマンド群ヘルプ確認..."
HELP_OUT=$(bash "$ROOT_DIR/mc-gce.sh" --help)
for sub in setup-ultimate setup-portal portal web turbo disk-eco disk-boost heal servers setup-switch setup-wake static-ip upgrade vms; do
  grep -q "$sub" <<<"$HELP_OUT"
done
echo "  OK: mc-gce.sh v4.7 ULTRA 全コマンド確認合格！"

echo "[TEST 13] cloudshell-bundle.sh: 自己展開 & 整合性確認..."
HOME="$TMP_DIR/fake_home" bash "$ROOT_DIR/cloudshell-bundle.sh" --extract-only >/dev/null
for rel in deploy.sh mc-gce.sh README.md scripts/vm-startup.sh scripts/vm-shutdown.sh scripts/wake-gateway-startup.sh vm-files/mc_wake_proxy.py vm-files/mc_wake_portal.py vm-files/mc-wake-portal-ui.html vm-files/mc_turbo.py; do
  [[ -f "$TMP_DIR/fake_home/minecraft-gce/$rel" ]]
done
echo "  OK: cloudshell-bundle.sh 展開合格！"

echo "[TEST 14] 個人情報・シークレット混入ゼロ確認..."
if grep -rnE "gmail\.com|AIza|ghp_|BEGIN PRIVATE KEY" "$ROOT_DIR" --exclude-dir=.git --exclude=verify.sh; then
  echo "[FAIL] 機密情報またはメールアドレスが検出されました！" >&2
  exit 1
fi
echo "  OK: 個人情報・シークレット混入ゼロ確認済み！"

echo "[TEST 15] mc_turbo.py: DDR5 PageCache 並列先読み・6層診断レポートテスト..."
python3 - "$ROOT_DIR/vm-files" "$TMP_DIR" <<'PYEOF'
import os, sys
sys.path.insert(0, sys.argv[1])
import mc_turbo as turbo

mc_dir = os.path.join(sys.argv[2], "mc_turbo_test")
os.makedirs(os.path.join(mc_dir, "world", "region"), exist_ok=True)
os.makedirs(os.path.join(mc_dir, "plugins"), exist_ok=True)
os.makedirs(os.path.join(mc_dir, "config"), exist_ok=True)
open(os.path.join(mc_dir, "server.jar"), "wb").write(b"PK\x03\x04" + b"A" * 512_000)
open(os.path.join(mc_dir, "world", "region", "r.0.0.mca"), "wb").write(b"Z" * 1_048_576)
open(os.path.join(mc_dir, "start-server.sh"), "w").write("java -XX:+UseZGC -XX:+UseCompactObjectHeaders --add-modules=jdk.incubator.vector -XX:+SegmentedCodeCache -jar server.jar\n")
open(os.path.join(mc_dir, "server.properties"), "w").write("region-file-compression=lz4\nsync-chunk-writes=false\nnetwork-compression-threshold=512\nview-distance=14\nsimulation-distance=8\n")
open(os.path.join(mc_dir, "config", "paper-global.yml"), "w").write("chunk-system:\n  worker-threads: 6\n  io-threads: 4\nchunk-loading-basic:\n  player-max-chunk-send-rate: 300.0\nmisc:\n  region-file-cache-size: 1024\n")
open(os.path.join(mc_dir, "pufferfish.yml"), "w").write("dab:\n  enabled: true\nenable-async-mob-spawning: true\n")
open(os.path.join(mc_dir, "spigot.yml"), "w").write("settings:\n  netty-threads: 8\n")

warm = turbo.warm_page_cache(mc_dir, max_mb=64, include_worlds=True)
assert warm["files_warmed"] == 2 and warm["warmed_mb"] >= 1.4
rep = turbo.collect_turbo_report(mc_dir)
assert rep["jvm"]["zgc"] is True
assert rep["jvm"]["compact_object_headers"] is True
assert rep["jvm"]["fast_boot_no_pretouch"] is True
assert rep["storage"]["region_file_compression"] == "lz4"
assert rep["engine"]["paper_worker_threads"] == "6"
assert rep["engine"]["paper_io_threads"] == "4"
assert rep["engine"]["paper_chunk_send_rate"] == "300.0"
assert rep["engine"]["pufferfish_async_spawn"] == "true"
assert rep["engine"]["spigot_netty_threads"] == "8"
turbo.print_report(rep, warm=warm)
print("  OK: DDR5 PageCache 並列先読み & 6層 ULTRA 診断レポート完全合格！")
PYEOF

echo "[TEST 16] mc_billing.py: 東京実SKU秒単位課金・停止中ギャップ・Egress・90日予測・公式額校正テスト..."
python3 - "$ROOT_DIR/vm-files" "$TMP_DIR" <<'PYEOF'
import os, sys
sys.path.insert(0, sys.argv[1])
tmp = sys.argv[2]
import mc_lib as lib
import mc_billing as b

lib.STATE_DIR = os.path.join(tmp, "b_state")
b.LEDGER_FILE = os.path.join(tmp, "b_ledger.json")
b.META_SYNC_FILE = os.path.join(tmp, "b_meta.json")

hw_eco = {
    "machine_type": "c4d-standard-8",
    "zone": "asia-northeast1-b",
    "is_spot": False,
    "disk_type": "hyperdisk-balanced",
    "disk_size_gb": 40,
    "disk_iops": 3000,
    "disk_throughput": 140,
    "has_static_ip": False,
    "has_wake_gw": False,
    "meta_synced": True,
}
t0 = 1800000000
# 1) セッション1: 1時間稼働 + 1 GiB 下り通信
s1 = b.tick_ledger(now=t0, hw_override=hw_eco, boot_id_override="boot-1", uptime_override=0.0, tx_bytes_override=0)
s1_end = b.tick_ledger(now=t0 + 3600, hw_override=hw_eco, boot_id_override="boot-1", uptime_override=3600.0, tx_bytes_override=1024**3)
# 1h compute ($0.4854) + 1h IP ($0.005) + 1h disk ($4/730=$0.0055) + 1GiB egress ($0.12) = ~$0.6159
assert abs(s1_end["breakdown"]["compute_usd"] - 0.4854) < 0.001
assert abs(s1_end["breakdown"]["egress_usd"] - 0.1200) < 0.001
assert abs(s1_end["total_usd"] - 0.6159) < 0.005

# 2) 24時間停止した後にセッション2起動 (停止中のディスク課金が正確に計上され、前回セッションが履歴に入る!)
s2 = b.tick_ledger(now=t0 + 3600 + 86400 + 60, hw_override=hw_eco, boot_id_override="boot-2", uptime_override=60.0, tx_bytes_override=0)
assert len(s2["sessions"]) == 1
assert s2["breakdown"]["total_stopped_hours"] >= 23.9
assert s2["breakdown"]["disk_capacity_usd"] > 0.13  # 25時間分の $4/月 = ~$0.137

# 3) Hyperdisk 10000 IOPS / 500 MB/s だと 90日節約警告額が > $150 になること
hw_boost = dict(hw_eco, disk_iops=10000, disk_throughput=500)
s_boost = b.tick_ledger(now=t0 + 3600 + 86400 + 120, hw_override=hw_boost, boot_id_override="boot-2", uptime_override=120.0, tx_bytes_override=0)
assert s_boost["rates"]["extra_disk_90d_savings_usd"] > 150.0

# 4) 毎日6時間 (eco) なら $300 以内、24時間つけっぱなし (c4d-standard-8) は $300 超過と正しく判定されること
f_map = {f["hours_per_day"]: f["fits_in_300"] for f in s2["forecasts_90d"]}
assert f_map[4] is True and f_map[24] is False

# 5) GCP 公式額校正で誤差 $0.00 に完全一致すること
cal = b.calibrate(actual_spent_usd=5.55, usd_jpy_rate=150.0)
assert abs(cal["total_usd"] - 5.55) < 0.01
print("  OK: 高精度東京実SKU課金・停止中ギャップ・Egress・90日予測・公式校正テスト完全合格！")
PYEOF

echo "[TEST 17] mc_wake_portal.py & mc_panel.py v4.7: 24時間永続ポータル・VPC限定ガード・総当たり保護・停止中課金加算・ストリーム透過プロキシテスト..."
python3 - "$ROOT_DIR/vm-files" "$TMP_DIR" <<'PYEOF'
import http.client, http.server, json, os, socketserver, sys, threading, time, urllib.error, urllib.request
sys.path.insert(0, sys.argv[1])
tmp = sys.argv[2]

import mc_panel as panel
import mc_wake_portal as portal

# 1) mc_panel.py プライベート VPC / ループバック IP ガード検証
assert panel.is_allowed_client_ip("127.0.0.1") is True
assert panel.is_allowed_client_ip("::1") is True
assert panel.is_allowed_client_ip("10.138.0.2") is True
assert panel.is_allowed_client_ip("172.16.5.4") is True
assert panel.is_allowed_client_ip("192.168.1.10") is True
assert panel.is_allowed_client_ip("34.82.100.1") is False
assert panel.is_allowed_client_ip("8.8.8.8") is False

# 2) 東京 mc-panel 模擬アップストリーム起動 (ストリームDL + 認証ヘッダ検証)
TEST_TOKEN = "super_secret_v47_portal_token_123456"
up_state = {"poweroff_called": False, "last_token": ""}
BIG_BLOB = b"GZDATA01" * 65536  # 512 KiB

class MockTokyoPanel(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        up_state["last_token"] = self.headers.get("X-MC-Token", "")
        if self.path == "/api/healthz":
            b = b'{"ok": true, "version": "4.7"}'
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b); return
        if up_state["last_token"] != TEST_TOKEN:
            self.send_response(401); self.end_headers(); return
        if self.path == "/":
            b = b"<html><body>TOKYO_FULL_PANEL_8TABS</body></html>"
            self.send_response(200); self.send_header("Content-Type", "text/html"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b); return
        if self.path == "/api/overview":
            b = json.dumps({"ok": True, "slots": [{"id": "main"}]}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b); return
        if self.path == "/api/billing":
            b = json.dumps({"total_usd": 1.25, "total_jpy": 190.0, "remaining_usd": 298.75, "remaining_jpy": 45410, "used_pct": 0.42, "usd_jpy_rate": 152, "credit_total_usd": 300, "breakdown": {"compute_usd": 1.0, "disk_capacity_usd": 0.1, "disk_iops_usd": 0.0, "disk_throughput_usd": 0.0, "ip_usd": 0.05, "egress_usd": 0.0, "wake_gw_usd": 0.1, "total_stopped_hours": 10.0}, "trial": {"start_epoch": int(time.time()) - 86400, "days_left": 89.0}, "rates": {"running_total_hr_usd": 0.25, "stopped_total_hr_usd": 0.0105, "stopped_total_mo_usd": 7.65}, "forecasts_90d": []}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b); return
        if self.path.startswith("/api/backups/download"):
            self.send_response(200); self.send_header("Content-Type", "application/gzip"); self.send_header("Content-Length", str(len(BIG_BLOB))); self.end_headers(); self.wfile.write(BIG_BLOB); return
        self.send_response(404); self.end_headers()
    def do_POST(self):
        if self.headers.get("X-MC-Token", "") != TEST_TOKEN:
            self.send_response(401); self.end_headers(); return
        if self.path == "/api/timer":
            up_state["poweroff_called"] = True
            b = b'{"ok": true}'
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b); return
        self.send_response(404); self.end_headers()

up_srv = socketserver.TCPServer(("127.0.0.1", 0), MockTokyoPanel)
up_port = up_srv.server_address[1]
threading.Thread(target=up_srv.serve_forever, daemon=True).start()

# 3) mc_wake_portal モック設定
portal.PORTAL_TOKEN = TEST_TOKEN
portal.TARGET_PANEL_PORT = up_port
portal.WAKE_DIR = os.path.join(tmp, "wake_dir")
os.makedirs(portal.WAKE_DIR, exist_ok=True)
portal.BILLING_CACHE_FILE = os.path.join(portal.WAKE_DIR, "billing_cache.json")
portal.XBOX_LOG_PATH = os.path.join(portal.WAKE_DIR, "mc-wake-xbox.log")
portal.RATE_LIMITER = portal.AuthRateLimiter(max_fails=3, window_sec=300, lock_sec=600)

open(portal.XBOX_LOG_PATH, "w").write(
    "To sign in, use a web browser to open the page https://www.microsoft.com/link and enter the code ABCD-1234 to authenticate.\n"
)
# 24時間前にキャッシュされた課金台帳を用意
now_ts = int(time.time())
open(portal.BILLING_CACHE_FILE, "w").write(json.dumps({
    "cached_at": now_ts - 86400,
    "usd_jpy_rate": 152.0,
    "credit_total_usd": 300.0,
    "total_usd": 1.0000,
    "breakdown": {"compute_usd": 0.9, "disk_capacity_usd": 0.05, "disk_iops_usd": 0.0, "disk_throughput_usd": 0.0, "ip_usd": 0.0, "egress_usd": 0.0, "wake_gw_usd": 0.05, "total_stopped_hours": 0.0},
    "trial": {"start_epoch": now_ts - 86400 * 5},
    "forecasts_90d": [],
}))

vm_state = {"status": "TERMINATED"}
portal.describe_tokyo_vm = lambda force_refresh=False: {
    "project": "test-proj", "zone": "asia-northeast1-b", "instance": "mc-hyper",
    "status": vm_state["status"], "machine_type": "c4d-standard-4",
    "external_ip": "34.146.1.2" if vm_state["status"] == "RUNNING" else "",
    "internal_ip": "127.0.0.1" if vm_state["status"] == "RUNNING" else "",
    "is_spot": False, "disk_name": "mc-hyper", "error": "",
}
portal.describe_tokyo_disk = lambda disk_name="", force_refresh=False: {
    "disk_name": "mc-hyper", "disk_type": "hyperdisk-balanced",
    "disk_size_gb": 40, "disk_iops": 3000, "disk_throughput": 140,
}
portal.check_tokyo_static_ip = lambda force_refresh=False: False
portal.get_self_external_ip = lambda: "34.82.99.88"
portal._svc_state = lambda name: "active"
def fake_start():
    vm_state["status"] = "RUNNING"
    return {"ok": True, "message": "started"}
portal.start_tokyo_vm = fake_start

p_srv = portal.ThreadedHTTPServer(("127.0.0.1", 0), portal.WakePortalHandler)
p_port = p_srv.server_address[1]
threading.Thread(target=p_srv.serve_forever, daemon=True).start()

def raw_req(method, path, headers=None, body=None):
    c = http.client.HTTPConnection("127.0.0.1", p_port, timeout=5)
    c.request(method, path, body=body, headers=headers or {})
    r = c.getresponse()
    data = r.read()
    hdrs = dict(r.getheaders())
    c.close()
    return r.status, hdrs, data

try:
    # a) robots.txt & healthz
    st, _, bd = raw_req("GET", "/robots.txt")
    assert st == 200 and b"Disallow: /" in bd
    st, _, bd = raw_req("GET", "/portal/api/healthz")
    assert st == 200 and json.loads(bd)["version"] == "4.7"

    # b) 未認証アクセス拒否 (401)
    st, _, _ = raw_req("GET", "/portal/api/status")
    assert st == 401
    st, _, _ = raw_req("GET", "/panel/api/overview")
    assert st == 401

    # c) 総当たり攻撃ロックアウト (3回失敗 -> 429)
    for _ in range(3):
        st, _, _ = raw_req("GET", "/portal/api/status", headers={"X-MC-Token": "wrong", "X-Forwarded-For": "203.0.113.99"})
    assert st == 429, f"Expected 429 lockout, got {st}"
    # ロックされた IP は正しいトークンでもブロック
    st, _, _ = raw_req("GET", "/portal/api/status", headers={"X-MC-Token": TEST_TOKEN, "X-Forwarded-For": "203.0.113.99"})
    assert st == 429

    # d) ?token=... 初回アクセス -> 302 で URL からトークン消去 + HttpOnly Cookie 付与
    st, hdrs, _ = raw_req("GET", f"/?token={TEST_TOKEN}", headers={"X-Forwarded-Proto": "https"})
    assert st == 302 and hdrs.get("Location") == "/"
    ck = hdrs.get("Set-Cookie", "")
    assert "HttpOnly" in ck and "Secure" in ck and f"mc_panel_token={TEST_TOKEN}" in ck
    cookie_hdr = {"Cookie": f"mc_panel_token={TEST_TOKEN}"}

    # e) 停止中の 24h ポータル API: 停止中24h分のディスク($0.1315) + Wake IP($0.12) = +$0.2515 自動加算 & Xbox コード抽出
    st, _, bd = raw_req("GET", "/portal/api/status", headers=cookie_hdr)
    assert st == 200
    obj = json.loads(bd)
    assert obj["vm"]["status"] == "TERMINATED" and obj["panel_ready"] is False
    assert obj["billing"]["source"] == "wake_projected"
    assert abs(obj["billing"]["total_usd"] - 1.2515) < 0.01, f"Unexpected projected total: {obj['billing']['total_usd']}"
    assert obj["wake"]["xbox_state"] == "awaiting_auth" and obj["wake"]["device_code"] == "ABCD-1234"

    # f) 停止中の /panel/ -> 503 スリープ案内画面、/panel/api/* -> 503 sleeping JSON
    st, _, bd = raw_req("GET", "/panel/", headers=cookie_hdr)
    assert st == 503 and "スリープ中".encode("utf-8") in bd
    st, _, bd = raw_req("GET", "/panel/api/overview", headers=cookie_hdr)
    assert st == 503 and json.loads(bd)["sleeping"] is True

    # g) 1クリック起動 -> /panel リダイレクト & ストリーム透過プロキシ (HTML / API / 512KB バックアップDL)
    st, _, _ = raw_req("POST", "/portal/api/vm/start", headers=cookie_hdr, body=b"{}")
    assert st == 200 and vm_state["status"] == "RUNNING"
    st, hdrs, _ = raw_req("GET", "/panel", headers=cookie_hdr)
    assert st == 302 and hdrs.get("Location") == "/panel/"
    st, hdrs, bd = raw_req("GET", "/panel/", headers=cookie_hdr)
    assert st == 200 and b"TOKYO_FULL_PANEL_8TABS" in bd and hdrs.get("X-Robots-Tag") == "noindex, nofollow"
    st, _, bd = raw_req("GET", "/panel/api/overview", headers=cookie_hdr)
    assert st == 200 and json.loads(bd)["ok"] is True and up_state["last_token"] == TEST_TOKEN
    st, _, bd = raw_req("GET", "/panel/api/backups/download?name=big.tar.gz", headers=cookie_hdr)
    assert st == 200 and bd == BIG_BLOB

    # h) 安全停止 (東京 mc-panel へ graceful poweroff 連携) & ログアウト
    st, _, bd = raw_req("POST", "/portal/api/vm/stop", headers=cookie_hdr, body=b"{}")
    assert st == 200 and up_state["poweroff_called"] is True
    st, hdrs, _ = raw_req("POST", "/portal/logout", headers=cookie_hdr)
    assert st == 200 and "Max-Age=0" in hdrs.get("Set-Cookie", "")
finally:
    p_srv.shutdown()
    up_srv.shutdown()

print("  OK: 24h永続ポータル・VPC限定ガード・総当たり保護・停止中課金加算・ストリームプロキシ完全合格！")
PYEOF

echo "=================================================================="
echo " ✅ 全 17 スイートの v4.7 ULTRA + 24h永続ポータル 総合自動検証テストに完全合格しました！"
echo "=================================================================="
