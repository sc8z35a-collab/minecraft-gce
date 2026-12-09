#!/usr/bin/env bash
# ==============================================================================
# Google Cloud 24時間常駐 Wake-on-Join & 永続 Web ポータル (e2-micro 常時無料枠用)
# - サーバー停止中でも Switch フレンド欄に「プレイ中 (参加で自動起動!)」を表示
# - フレンド追加後 20 秒以内に自動承認＆自動でワールド招待を送信
# - プレイヤー参加を検知した瞬間だけ東京メイン VM を GCE API で自動起動！
# - Caddy 2 自動 HTTPS + 24h ブックマーク可能管理ポータル (mc-wake-portal.service)
# ==============================================================================
set -euo pipefail

LOG_FILE="/var/log/mc-wake-startup.log"
if [[ "${MC_WAKE_MANUAL:-0}" != "1" ]]; then
  exec > >(tee -a "$LOG_FILE") 2>&1
fi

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

# e2-micro (1GB RAM) の安定稼働のため 1GB スワップを安全確保
if [[ -z "$(swapon --show --noheadings 2>/dev/null || true)" ]] && [[ ! -f /swapfile ]]; then
  echo "[SWAP] e2-micro 安定化のため 1GB スワップを作成中..."
  fallocate -l 1G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
  sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
  echo 'vm.swappiness=10' >/etc/sysctl.d/99-mc-wake-swap.conf
fi

export DEBIAN_FRONTEND=noninteractive
if ! command -v java >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq openjdk-21-jre-headless curl python3 ca-certificates gnupg debian-keyring debian-archive-keyring apt-transport-https
fi

# Caddy 2 (公式安定版リポジトリ: 自動 Let's Encrypt / ZeroSSL HTTPS リバースプロキシ)
if ! command -v caddy >/dev/null 2>&1; then
  echo "[CADDY] 自動 HTTPS サーバー Caddy 2 を導入中..."
  apt-get update -qq || true
  apt-get install -y -qq debian-keyring debian-archive-keyring apt-transport-https curl gnupg >/dev/null 2>&1 || true
  if curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg 2>/dev/null; then
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' >/etc/apt/sources.list.d/caddy-stable.list 2>/dev/null || true
    apt-get update -qq || true
    apt-get install -y -qq caddy || true
  fi
fi

mkdir -p "$WAKE_DIR"

# MCXboxBroadcastStandalone.jar ダウンロード (GitHub SHA-256 検証 + Modrinth フォールバック)
if [[ ! -f "${WAKE_DIR}/MCXboxBroadcastStandalone.jar" ]]; then
  python3 - "$WAKE_DIR" <<'PYEOF'
import hashlib, json, os, sys, urllib.request

wake_dir = sys.argv[1]
dest = os.path.join(wake_dir, "MCXboxBroadcastStandalone.jar")
ua = "minecraft-gce-wake/4.7"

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

# 24h 自動 HTTPS 構成ヘルパー (sslip.io -> nip.io -> 自己署名TLS 3段自動フォールバック)
cat >"${WAKE_DIR}/configure-caddy.sh" <<'CADDY_HELPER'
#!/usr/bin/env bash
set -euo pipefail

CUSTOM_DOMAIN="${1:-}"
WAKE_DIR="/opt/mc-wake"
EXT_IP=$(curl -fsS --max-time 3 -H "Metadata-Flavor: Google" \
  "http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip" 2>/dev/null || true)

if [[ -z "$EXT_IP" ]]; then
  echo "[ERROR] mc-wake の外部 IP が取得できませんでした。" >&2
  exit 1
fi

if ! command -v caddy >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >&2
  apt-get install -y -qq debian-keyring debian-archive-keyring apt-transport-https curl gnupg >&2
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' >/etc/apt/sources.list.d/caddy-stable.list
  apt-get update -qq >&2
  apt-get install -y -qq caddy >&2
fi

write_caddy_domain() {
  local dom="$1" tls_line="$2"
  cat >/etc/caddy/Caddyfile <<EOF
{
  admin off
}

${dom} {
  ${tls_line}
  encode zstd gzip
  reverse_proxy 127.0.0.1:8780 {
    flush_interval -1
    header_up X-Forwarded-Proto https
  }
}
EOF
  systemctl enable caddy.service >/dev/null 2>&1 || true
  systemctl restart caddy.service >&2
}

# まずローカルの mc-wake-portal.service (127.0.0.1:8780) の起動を確認
for _ in $(seq 1 10); do
  if curl -fsS --max-time 2 "http://127.0.0.1:8780/portal/api/healthz" 2>/dev/null | grep -qE '"ok":[[:space:]]*true'; then
    break
  fi
  sleep 1
done

test_https_domain() {
  local dom="$1"
  echo "  ... https://${dom} の SSL 証明書取得＆疎通を確認中..." >&2
  for i in $(seq 1 8); do
    if curl -fsS --max-time 3 --resolve "${dom}:443:127.0.0.1" "https://${dom}/portal/api/healthz" 2>/dev/null | grep -qE '"ok":[[:space:]]*true'; then
      return 0
    fi
    sleep 2
  done
  return 1
}

IP_DASH="${EXT_IP//./-}"
CANDIDATES=()
if [[ -n "$CUSTOM_DOMAIN" ]]; then
  CANDIDATES=("$CUSTOM_DOMAIN")
else
  CANDIDATES=("${IP_DASH}.sslip.io" "${IP_DASH}.nip.io")
fi

for dom in "${CANDIDATES[@]}"; do
  write_caddy_domain "$dom" ""
  if test_https_domain "$dom"; then
    printf '%s\n' "$dom" >"${WAKE_DIR}/portal.domain"
    echo "HTTPS_TRUSTED|${dom}"
    exit 0
  fi
  echo "  ... ${dom} の公開証明書発行がタイムアウトしたため次候補へ切替..." >&2
done

# フォールバック: パブリック ACME 制限時は自己署名 TLS (HTTPS 暗号化は維持)
echo "  ... 自己署名 HTTPS (https://${EXT_IP}) へフォールバック構成中..." >&2
write_caddy_domain "https://${EXT_IP}" "tls internal"
printf '%s\n' "$EXT_IP" >"${WAKE_DIR}/portal.domain"
echo "HTTPS_INTERNAL|${EXT_IP}"
CADDY_HELPER
chmod +x "${WAKE_DIR}/configure-caddy.sh"

# systemd サービス群登録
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

cat >/etc/systemd/system/mc-wake-portal.service <<EOF
[Unit]
Description=Minecraft GCE 24/7 Always-On Web Command Portal (127.0.0.1:8780)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${WAKE_DIR}
Environment="TARGET_PROJECT=${TARGET_PROJECT}"
Environment="TARGET_ZONE=${TARGET_ZONE}"
Environment="TARGET_INSTANCE=${TARGET_INSTANCE}"
Environment="TARGET_PANEL_PORT=8765"
Environment="MC_PORTAL_HOST=127.0.0.1"
Environment="MC_PORTAL_PORT=8780"
Environment="MC_WAKE_DIR=${WAKE_DIR}"
Environment="MC_PORTAL_UI=${WAKE_DIR}/mc-wake-portal-ui.html"
Environment="MC_PORTAL_SECURE_COOKIE=1"
ExecStart=/usr/bin/python3 ${WAKE_DIR}/mc-wake-portal.py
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
if [[ -f "${WAKE_DIR}/mc-wake-portal.py" ]]; then
  systemctl enable --now mc-wake-portal.service
fi
systemctl enable --now mc-wake-xbox.service
touch "${WAKE_DIR}/.ready"
echo "[OK] Wake-on-Join & 24h Portal ゲートウェイ準備完了！"
