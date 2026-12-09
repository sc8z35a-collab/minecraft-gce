#!/usr/bin/env bash
# ==============================================================================
# Google Cloud 24時間常駐 Wake-on-Join ゲートウェイ (e2-micro 常時無料枠用)
# - サーバー停止中でも Switch フレンド欄に「プレイ中 (参加で自動起動!)」を表示
# - フレンド追加後 20 秒以内に自動承認＆自動でワールド招待を送信
# - プレイヤー参加を検知した瞬間だけ東京メイン VM を GCE API で自動起動！
# ==============================================================================
set -euo pipefail

LOG_FILE="/var/log/mc-wake-startup.log"
exec > >(tee -a "$LOG_FILE") 2>&1

get_meta() {
  local key="$1" default="$2" val
  val=$(curl -fsS --max-time 2 -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/instance/attributes/${key}" 2>/dev/null || true)
  printf '%s' "${val:-$default}"
}

TARGET_PROJECT="$(get_meta "target-project" "")"
TARGET_ZONE="$(get_meta "target-zone" "asia-northeast1-b")"
TARGET_INSTANCE="$(get_meta "target-instance" "mc-hyper")"
WORLD_SLEEP_TITLE="$(get_meta "sleep-title" "💤 スリープ中 - 参加で東京サーバー自動起動！")"
WAKE_DIR="/opt/mc-wake"

export DEBIAN_FRONTEND=noninteractive
if ! command -v java >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq openjdk-21-jre-headless curl python3 ca-certificates
fi

mkdir -p "$WAKE_DIR"

# MCXboxBroadcastStandalone.jar ダウンロード (GitHub SHA-256 検証 + Modrinth フォールバック)
if [[ ! -f "${WAKE_DIR}/MCXboxBroadcastStandalone.jar" ]]; then
  python3 - "$WAKE_DIR" <<'PYEOF'
import hashlib, json, os, sys, urllib.request

wake_dir = sys.argv[1]
dest = os.path.join(wake_dir, "MCXboxBroadcastStandalone.jar")
ua = "minecraft-gce-wake/4.0"

def get(url, hdrs=None):
    h = {"User-Agent": ua}
    if hdrs:
        h.update(hdrs)
    req = urllib.request.Request(url, headers=h)
    with urllib.request.urlopen(req, timeout=90) as r:
        return r.read()

try:
    rel = json.loads(get("https://api.github.com/repos/MCXboxBroadcast/Broadcaster/releases/latest", {"Accept": "application/vnd.github+json"}))
    asset = next(a for a in rel["assets"] if a["name"] == "MCXboxBroadcastStandalone.jar")
    raw = get(asset["browser_download_url"])
    digest = str(asset.get("digest") or "")
    if digest.startswith("sha256:"):
        exp = digest.split(":", 1)[1]
        act = hashlib.sha256(raw).hexdigest()
        assert exp.lower() == act.lower(), f"SHA256 mismatch: {exp} != {act}"
    tag = rel.get("tag_name")
except Exception as gh_err:
    print(f"[WARN] GitHub取得失敗({gh_err})、Modrinthへフォールバックします...")
    vers = json.loads(get("https://api.modrinth.com/v2/project/mcxboxbroadcast/version"))
    chosen = None
    for v in vers:
        for f in v.get("files", []):
            if "standalone" in f.get("filename", "").lower() and f["filename"].endswith(".jar"):
                chosen = (v, f)
                break
        if chosen:
            break
    assert chosen, "Modrinth Standalone JAR not found"
    v, f = chosen
    raw = get(f["url"])
    exp512 = f.get("hashes", {}).get("sha512")
    if exp512:
        assert hashlib.sha512(raw).hexdigest().lower() == exp512.lower(), "SHA512 mismatch"
    tag = v.get("version_number")
assert raw[:4] == b"PK\x03\x04" and len(raw) > 1_000_000
with open(dest + ".tmp", "wb") as f:
    f.write(raw)
os.replace(dest + ".tmp", dest)
print(f"[OK] MCXboxBroadcastStandalone build #{tag} 取得完了")
PYEOF
fi

if [[ ! -f "${WAKE_DIR}/config.yml" ]]; then
  cat >"${WAKE_DIR}/config.yml" <<EOF
session:
  remote-address: 127.0.0.1
  remote-port: '19132'
  update-interval: 25
  query-server: true
  config-fallback: true
  session-info:
    host-name: GCE Hyper Minecraft
    world-name: '${WORLD_SLEEP_TITLE}'
    game-mode: Survival
    players: 0
    max-players: 20
  hide-old-sessions: true
  allow-ipv6: false
friend-sync:
  update-interval: 20
  auto-friend: true
  initial-invite: true
  expiry:
    enabled: false
    days: 15
    check: 1800
notifications:
  enabled: false
  webhook-url: ''
debug-mode: false
suppress-session-update-message: true
config-version: 9
EOF
fi

# mc-wake-proxy.py が外部から配置されていれば systemd 登録
cat >/etc/systemd/system/mc-wake-proxy.service <<EOF
[Unit]
Description=Minecraft GCE Wake-on-Join Signaling Proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${WAKE_DIR}
Environment="TARGET_PROJECT=${TARGET_PROJECT}"
Environment="TARGET_ZONE=${TARGET_ZONE}"
Environment="TARGET_INSTANCE=${TARGET_INSTANCE}"
Environment="TARGET_BEDROCK_PORT=19132"
Environment="WAKE_LISTEN_HOST=127.0.0.1"
Environment="WAKE_LISTEN_PORT=19132"
Environment="WAKE_JAVA_PORT=25565"
ExecStart=/usr/bin/python3 ${WAKE_DIR}/mc-wake-proxy.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/systemd/system/mc-wake-xbox.service <<EOF
[Unit]
Description=MCXboxBroadcast Standalone 24/7 Switch Presence
After=mc-wake-proxy.service
Wants=mc-wake-proxy.service

[Service]
Type=simple
WorkingDirectory=${WAKE_DIR}
ExecStart=/usr/bin/java -Xms128M -Xmx384M -XX:+UseSerialGC -jar ${WAKE_DIR}/MCXboxBroadcastStandalone.jar
Restart=always
RestartSec=10
StandardOutput=append:/var/log/mc-wake-xbox.log
StandardError=append:/var/log/mc-wake-xbox.log

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
if [[ -f "${WAKE_DIR}/mc-wake-proxy.py" ]]; then
  systemctl enable --now mc-wake-proxy.service
fi
systemctl enable --now mc-wake-xbox.service
touch "${WAKE_DIR}/.ready"
echo "[OK] Wake-on-Join ゲートウェイ準備完了！"
