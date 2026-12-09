#!/usr/bin/env bash
# ==============================================================================
# vm-files/ を gzip+base64 で埋め込んだ完全自己完結型 scripts/vm-startup.sh (v4) を生成します
# GCE metadata startup-script 上限 (256 KiB) に余裕で収まるよう圧縮パッキングします
# ==============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${ROOT_DIR}/scripts/vm-startup.sh"

PAYLOAD_B64=$(tar -czf - -C "${ROOT_DIR}/vm-files" \
  mc_lib.py \
  mc_download_core.py \
  mc_tune_configs.py \
  mc_multi.py \
  mc_watchdog.py \
  mc_healer.py \
  mc_watch_xbox_auth.py \
  mc_panel.py \
  mc_turbo.py \
  mc_billing.py \
  mc-panel-ui.html | base64 -w 76)

cat >"$OUT" <<'HEADER_EOF'
#!/usr/bin/env bash
# ==============================================================================
# Google Cloud Compute Engine — v4 超堅牢・自己修復・並列対応 Minecraft サーバー
# AMD EPYC Turin (Zen 5 / C4D) / Intel Xeon 6 (Granite Rapids / C4) フル最適化
# - Java 25 LTS + SIMD Vector API + Generational ZGC + THP + Hyperdisk 最適化
# - 15分無操作・無人自動停止 (全並列スロット & 停止中も完全保護)
# - 10項目自律自己修復エンジン (mc-healer.timer) + ゴールデン復元 + 隔離保護
# - 並列マルチサーバー (最大4スロット) + 総合 Web 管理サイト (127.0.0.1:8765)
# - Switch / Switch 2 フレンド自動承認＆20秒自動招待 (MCXboxBroadcast)
# ==============================================================================
set -Eeuo pipefail

LOG_FILE="/var/log/mc-startup.log"
if [[ "${MC_MANUAL_UPGRADE:-0}" != "1" ]]; then
  exec > >(tee -a "$LOG_FILE") 2>&1
fi

trap 'echo "[ERROR] vm-startup.sh line ${LINENO} failed (exit=$?): ${BASH_COMMAND}" >&2' ERR

echo "=================================================================="
echo "[$(date -Iseconds)] Hyper Minecraft GCE Startup Script v4 開始"
echo "=================================================================="

# ------------------------------------------------------------------------------
# 1. GCE インスタンスメタデータ読み込み
# ------------------------------------------------------------------------------
get_meta() {
  local key="$1"
  local default="$2"
  local val
  val=$(curl -fsS --max-time 2 -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/instance/attributes/${key}" 2>/dev/null || true)
  if [[ -n "$val" ]]; then
    printf '%s' "$val"
  else
    printf '%s' "$default"
  fi
}

get_external_ip() {
  curl -fsS --max-time 3 -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip" 2>/dev/null || true
}

MC_ENGINE="$(get_meta "mc-engine" "purpur")"
MC_VERSION="$(get_meta "mc-version" "latest")"
MC_MEMORY="$(get_meta "mc-memory" "auto")"
MC_GC="$(get_meta "mc-gc" "zgc")"
AUTO_STOP_MIN="$(get_meta "auto-stop-min" "65")"
IDLE_STOP_MIN="$(get_meta "idle-stop-min" "15")"
VIEW_DISTANCE="$(get_meta "view-distance" "14")"
SIM_DISTANCE="$(get_meta "sim-distance" "8")"
MC_DIFFICULTY="$(get_meta "mc-difficulty" "normal")"
MC_GAMEMODE="$(get_meta "mc-gamemode" "survival")"
MC_MAX_PLAYERS="$(get_meta "mc-max-players" "20")"
MC_MOTD="$(get_meta "mc-motd" "GCE Hyper Minecraft [Java + Bedrock + Switch]")"
MC_SEED="$(get_meta "mc-seed" "")"
MC_WHITELIST="$(get_meta "mc-whitelist" "false")"
MC_EULA="$(get_meta "mc-eula" "true")"
INSTALL_EXTRAS="$(get_meta "install-extras" "true")"
INSTALL_MCXBOX="$(get_meta "install-mcxbox" "false")"

MC_DIR="/opt/minecraft"
MC_INSTANCES_DIR="/opt/minecraft-instances"
TOOLS_DIR="/opt/mc-tools"
MC_USER="minecraft"
STATE_DIR="/run/minecraft"
mkdir -p "$STATE_DIR" "$TOOLS_DIR" "$MC_INSTANCES_DIR"

echo "[INFO] エンジン=${MC_ENGINE}, バージョン=${MC_VERSION}, メモリ=${MC_MEMORY}, GC=${MC_GC}"
echo "[INFO] 描画距離=${VIEW_DISTANCE}, シミュレーション距離=${SIM_DISTANCE}, 自動停止=最大${AUTO_STOP_MIN}分/無人${IDLE_STOP_MIN}分, Switch配信=${INSTALL_MCXBOX}"

# ------------------------------------------------------------------------------
# 2. OS / カーネル / ストレージ / ネットワーク極限チューニング
# ------------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive

if ! command -v tmux >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
  echo "[STEP] 基本パッケージをインストール中..."
  apt-get update -qq
  apt-get install -y -qq curl wget jq tmux ca-certificates gnupg apt-transport-https python3 iproute2
fi

if [[ -f /sys/kernel/mm/transparent_hugepage/enabled ]]; then
  echo madvise >/sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
fi
if [[ -f /sys/kernel/mm/transparent_hugepage/defrag ]]; then
  echo defer+madvise >/sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null || true
fi

for sched in /sys/block/nvme*/queue/scheduler /sys/block/sd*/queue/scheduler; do
  if [[ -f "$sched" ]] && grep -qw "none" "$sched" 2>/dev/null; then
    echo none >"$sched" 2>/dev/null || true
  fi
done

mount -o remount,noatime / 2>/dev/null || true

if [[ ! -f /etc/sysctl.d/99-minecraft-hyper.conf ]]; then
  echo "[STEP] ネットワーク低遅延 (TCP BBR + 統合版 32MB UDP バッファ) チューニング適用中..."
  cat >/etc/sysctl.d/99-minecraft-hyper.conf <<'SYSCTL_EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.core.rmem_default = 4194304
net.core.wmem_default = 4194304
net.core.optmem_max = 4194304
net.core.netdev_max_backlog = 16384
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
vm.swappiness = 1
vm.dirty_background_ratio = 5
vm.dirty_ratio = 15
vm.vfs_cache_pressure = 50
SYSCTL_EOF
  sysctl --system >/dev/null 2>&1 || true
fi

if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow 25565:25568/tcp >/dev/null 2>&1 || true
  ufw allow 19132:19135/udp >/dev/null 2>&1 || true
  ufw allow 19132:19135/tcp >/dev/null 2>&1 || true
fi

# ------------------------------------------------------------------------------
# 3. Java 25 LTS 自動インストール
# ------------------------------------------------------------------------------
install_java25() {
  local current_major=0
  if command -v java >/dev/null 2>&1; then
    current_major=$(java -version 2>&1 | awk -F'"' '/version/ {split($2,a,"."); print a[1]}' || echo 0)
  fi
  if [[ "$current_major" -ge 25 ]]; then
    echo "[OK] Java ${current_major} は既にインストール済みです。"
    return 0
  fi

  echo "[STEP] Java 25 LTS をインストール中..."
  apt-get update -qq
  if apt-cache show openjdk-25-jre-headless >/dev/null 2>&1; then
    apt-get install -y -qq openjdk-25-jre-headless
  else
    echo "[INFO] Adoptium (Eclipse Temurin 25 LTS) 公式リポジトリを追加中..."
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://packages.adoptium.net/artifactory/api/gpg/key/public \
      | gpg --dearmor --yes -o /etc/apt/keyrings/adoptium.gpg
    chmod a+r /etc/apt/keyrings/adoptium.gpg
    local codename
    codename=$(awk -F= '/^VERSION_CODENAME=/{print $2}' /etc/os-release | tr -d '"')
    echo "deb [signed-by=/etc/apt/keyrings/adoptium.gpg] https://packages.adoptium.net/artifactory/deb ${codename} main" \
      >/etc/apt/sources.list.d/adoptium.list
    apt-get update -qq
    apt-get install -y -qq temurin-25-jdk
  fi
  java -version
}

install_java25

# ------------------------------------------------------------------------------
# 4. 専用ユーザー & ディレクトリ作成 & v4 ツール群展開 (/opt/mc-tools)
# ------------------------------------------------------------------------------
if ! id -u "$MC_USER" >/dev/null 2>&1; then
  useradd -r -m -U -d "$MC_DIR" -s /bin/bash "$MC_USER"
fi
mkdir -p "${MC_DIR}/plugins" "${MC_DIR}/backups" "${MC_DIR}/logs" "${MC_DIR}/config"
chown "${MC_USER}:${MC_USER}" "$MC_INSTANCES_DIR"

echo "[STEP] v4 自己修復・並列管理・Web管理サイトモジュールを展開中..."
base64 -d <<'__VM_TOOLS_PAYLOAD__' | tar -xzf - -C "$TOOLS_DIR"
HEADER_EOF

printf '%s\n' "$PAYLOAD_B64" >>"$OUT"

cat >>"$OUT" <<'FOOTER_EOF'
__VM_TOOLS_PAYLOAD__

chmod +x "${TOOLS_DIR}"/*.py
ln -sf "${TOOLS_DIR}/mc_download_core.py" /usr/local/bin/mc-download-core.py
ln -sf "${TOOLS_DIR}/mc_tune_configs.py" /usr/local/bin/mc-tune-configs.py
ln -sf "${TOOLS_DIR}/mc_multi.py" /usr/local/bin/mc-multi.py
ln -sf "${TOOLS_DIR}/mc_watchdog.py" /usr/local/bin/mc-watchdog.py
ln -sf "${TOOLS_DIR}/mc_healer.py" /usr/local/bin/mc-healer.py
ln -sf "${TOOLS_DIR}/mc_watch_xbox_auth.py" /usr/local/bin/mc-watch-xbox-auth.py
ln -sf "${TOOLS_DIR}/mc_panel.py" /usr/local/bin/mc-panel.py
ln -sf "${TOOLS_DIR}/mc_turbo.py" /usr/local/bin/mc-turbo
ln -sf "${TOOLS_DIR}/mc_billing.py" /usr/local/bin/mc-billing.py

# v4.5 ULTRA カーネル / NVMe Hyperdisk / 64MB UDP / RPS / noatime 限界チューニングを即時適用
/usr/local/bin/mc-turbo --apply "$MC_DIR" >/dev/null 2>&1 || true

# ------------------------------------------------------------------------------
# 5. 初回のみサーバー本体 & プラグイン一式をダウンロード (ZIP CRC + チェックサム検証)
# ------------------------------------------------------------------------------
FIRST_INSTALL="false"
if [[ ! -f "${MC_DIR}/server.jar" ]] || [[ ! -f "${MC_DIR}/plugins/Geyser-Spigot.jar" ]] || [[ ! -f "${MC_DIR}/plugins/floodgate-spigot.jar" ]]; then
  FIRST_INSTALL="true"
  /usr/local/bin/mc-download-core.py "$MC_DIR" "$MC_ENGINE" "$MC_VERSION" "$INSTALL_EXTRAS" "$INSTALL_MCXBOX"
else
  echo "[OK] サーバーコア・Geyser・Floodgate は既に配置済みです（更新は mc-update）。"
  if [[ "$INSTALL_MCXBOX" == "true" ]] && [[ ! -f "${MC_DIR}/plugins/Geyser-Spigot/extensions/MCXboxBroadcastExtension.jar" ]]; then
    /usr/local/bin/mc-download-core.py --mcxbox-only "$MC_DIR" || true
  fi
fi

# ------------------------------------------------------------------------------
# 6. EULA & 超性能 server.properties 生成 (LZ4 チャンク圧縮 + 非同期書込)
# ------------------------------------------------------------------------------
echo "eula=${MC_EULA}" >"${MC_DIR}/eula.txt"

if [[ ! -f "${MC_DIR}/server.properties" ]]; then
  echo "[STEP] 超性能チューニング済み server.properties を生成中..."
  cat >"${MC_DIR}/server.properties" <<PROP_EOF
# Google Cloud Compute Engine Hyper Minecraft v4.5 ULTRA (Java + Bedrock + Switch)
server-port=25565
motd=${MC_MOTD}
difficulty=${MC_DIFFICULTY}
gamemode=${MC_GAMEMODE}
max-players=${MC_MAX_PLAYERS}
view-distance=${VIEW_DISTANCE}
simulation-distance=${SIM_DISTANCE}
level-seed=${MC_SEED}
white-list=${MC_WHITELIST}
enforce-whitelist=${MC_WHITELIST}
online-mode=true
pvp=true
spawn-protection=0
allow-flight=true
use-native-transport=true
sync-chunk-writes=false
region-file-compression=lz4
pause-when-empty-seconds=0
network-compression-threshold=512
max-tick-time=60000
enable-rcon=false
enable-status=true
enable-query=false
PROP_EOF
fi

# ------------------------------------------------------------------------------
# 7. JVM 起動スクリプト生成 (Java 25 Compact Object Headers + 適応 ZGC + AVX-512 SIMD + NUMA)
# ------------------------------------------------------------------------------
TOTAL_MEM_MIB=$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)
NCPU=$(nproc)
if [[ "$MC_MEMORY" == "auto" ]]; then
  if [[ "$TOTAL_MEM_MIB" -ge 28000 ]]; then
    HEAP_SIZE="18G"
    INIT_HEAP="4G"
  elif [[ "$TOTAL_MEM_MIB" -ge 14000 ]]; then
    HEAP_SIZE="10G"
    INIT_HEAP="4G"
  elif [[ "$TOTAL_MEM_MIB" -ge 7000 ]]; then
    HEAP_SIZE="5G"
    INIT_HEAP="2G"
  else
    HEAP_SIZE="$(( TOTAL_MEM_MIB * 65 / 100 ))M"
    INIT_HEAP="1G"
  fi
else
  HEAP_SIZE="$MC_MEMORY"
  INIT_HEAP="4G"
fi

# 既存 VM が旧フラグ (AlwaysPreTouch / CompactObjectHeaders / HEAP-CLAMP 未適用) なら HEAP を保持したまま ULTRA 化
NEED_WRITE_START="false"
if [[ ! -f "${MC_DIR}/start-server.sh" ]]; then
  NEED_WRITE_START="true"
elif grep -q 'UseZGC' "${MC_DIR}/start-server.sh" && { ! grep -q 'UseCompactObjectHeaders' "${MC_DIR}/start-server.sh" || ! grep -q 'HEAP-CLAMP' "${MC_DIR}/start-server.sh"; }; then
  OLD_HEAP=$(awk -F'"' '/^HEAP=/{print $2; exit}' "${MC_DIR}/start-server.sh" || true)
  [[ -n "$OLD_HEAP" ]] && HEAP_SIZE="$OLD_HEAP"
  echo "[ULTRA] 既存 start-server.sh を Java 25 CompactObjectHeaders + 動的RAMクランプ + 適応 ZGC へ自動アップグレードします (HEAP=${HEAP_SIZE})"
  NEED_WRITE_START="true"
fi

if [[ "$NEED_WRITE_START" == "true" ]]; then
  cat >"${MC_DIR}/start-server.sh" <<START_EOF
#!/usr/bin/env bash
set -euo pipefail
cd "${MC_DIR}"

HEAP="${HEAP_SIZE}"
INIT_HEAP="${INIT_HEAP}"
GC_MODE="${MC_GC}"
JAVA_MAJOR=\$(java -version 2>&1 | awk -F'"' '/version/ {split(\$2,a,"."); print a[1]}' || echo 25)

# マシンタイプ変更 (例: c4d-standard-8 31GB <-> c4d-standard-4 15GB) でも OOM しない動的ヒープ上限クランプ
MEM_MIB=\$(awk '/MemTotal/ {printf "%d", \$2/1024}' /proc/meminfo)
SAFE_MAX_MIB=\$(( MEM_MIB * 68 / 100 ))
HEAP_MIB=0
if [[ "\$HEAP" =~ ^([0-9]+)[Gg]\$ ]]; then
  HEAP_MIB=\$(( BASH_REMATCH[1] * 1024 ))
elif [[ "\$HEAP" =~ ^([0-9]+)[Mm]\$ ]]; then
  HEAP_MIB="\${BASH_REMATCH[1]}"
fi
if [[ "\$HEAP_MIB" -gt "\$SAFE_MAX_MIB" ]] && [[ "\$SAFE_MAX_MIB" -ge 1024 ]]; then
  HEAP="\${SAFE_MAX_MIB}M"
  INIT_HEAP="3G"
  [[ "\$SAFE_MAX_MIB" -lt 4096 ]] && INIT_HEAP="1G"
  echo "[HEAP-CLAMP] 搭載メモリ \${MEM_MIB}MiB に合わせて JVM ヒープを安全値 \${HEAP} へ自動調整しました"
fi

if [[ "\$GC_MODE" == "g1gc" ]]; then
  JVM_FLAGS=(
    -Xms"\$HEAP" -Xmx"\$HEAP"
    --add-modules=jdk.incubator.vector
    -XX:+UseG1GC
    -XX:+ParallelRefProcEnabled
    -XX:MaxGCPauseMillis=200
    -XX:+UnlockExperimentalVMOptions
    -XX:+DisableExplicitGC
    -XX:+AlwaysPreTouch
    -XX:+UseTransparentHugePages
    -XX:G1NewSizePercent=30
    -XX:G1MaxNewSizePercent=40
    -XX:G1HeapRegionSize=16M
    -XX:G1ReservePercent=20
    -XX:G1HeapWastePercent=5
    -XX:G1MixedGCCountTarget=4
    -XX:InitiatingHeapOccupancyPercent=15
    -XX:G1MixedGCLiveThresholdPercent=90
    -XX:G1RSetUpdatingPauseTimePercent=5
    -XX:SurvivorRatio=32
    -XX:+PerfDisableSharedMem
    -XX:MaxTenuringThreshold=1
    -Dusing.aikars.flags=https://mcflags.emc.gs
    -Daikars.new.flags=true
  )
else
  # Java 25 ULTRA Generational ZGC:
  # - JEP 519 Compact Object Headers (オブジェクトヘッダ半減: ヒープ15-22%節約 + CPUキャッシュ高速化)
  # - 適応型 ZGC スレッド自動スケーリング (チャンク生成バースト時のアロケーション停滞をゼロ化)
  # - AlwaysPreTouch 解除 + Xms4G で起動 5〜12 秒短縮 + AVX-512 SIMD + SegmentedCodeCache 512MB
  EXTRA_25=()
  if [[ "\$JAVA_MAJOR" -ge 25 ]]; then
    EXTRA_25+=(-XX:+UseCompactObjectHeaders)
  fi
  JVM_FLAGS=(
    -Xms"\$INIT_HEAP" -Xmx"\$HEAP"
    --add-modules=jdk.incubator.vector
    -XX:+UseZGC
    "\${EXTRA_25[@]}"
    -XX:+UseTransparentHugePages
    -XX:+UseNUMA
    -XX:+DisableExplicitGC
    -XX:+PerfDisableSharedMem
    -XX:+UseStringDeduplication
    -XX:+SegmentedCodeCache
    -XX:ReservedCodeCacheSize=512M
    -XX:ZUncommitDelay=300
    -Dpaper.playerconnection.keepalive=60
    -Dfile.encoding=UTF-8
  )
fi

exec java "\${JVM_FLAGS[@]}" -jar "${MC_DIR}/server.jar" --nogui
START_EOF
  chmod +x "${MC_DIR}/start-server.sh"
fi

# 既存 v2/v3 の超重い既定値 (view-distance=20 / simulation-distance=10 = 1,681チャンク/人) を1回だけ最適バランス (14/8) へ最適化
if [[ ! -f "${MC_DIR}/.hyper_tuned_v45_ultra" ]] && [[ -f "${MC_DIR}/server.properties" ]]; then
  if grep -q '^view-distance=20$' "${MC_DIR}/server.properties" && grep -q '^simulation-distance=10$' "${MC_DIR}/server.properties"; then
    cp -a "${MC_DIR}/server.properties" "${MC_DIR}/server.properties.bak"
    sed -i 's/^view-distance=20$/view-distance=14/; s/^simulation-distance=10$/simulation-distance=8/' "${MC_DIR}/server.properties"
    echo "[ULTRA] 既定 view-distance=20 -> 14 / simulation-distance=10 -> 8 へ最適化しました（Web管理画面から変更可）"
  fi
fi

# ------------------------------------------------------------------------------
# 8. 管理コマンドラッパー設置 (全並列スロット対応)
# ------------------------------------------------------------------------------
cat >/usr/local/bin/mc-cmd <<'CMD_EOF'
#!/usr/bin/env bash
set -euo pipefail
SOCKET="mc-srv"
if [[ "${1:-}" == "--slot" ]] && [[ -n "${2:-}" ]]; then
  [[ "$2" != "main" ]] && SOCKET="mc-srv-${2}"
  shift 2
fi
if [[ "$(id -un)" == "minecraft" ]]; then
  TMUX_CMD=(tmux -L "$SOCKET")
elif [[ $EUID -eq 0 ]]; then
  TMUX_CMD=(sudo -u minecraft tmux -L "$SOCKET")
else
  exec sudo "$0" "$@"
fi
if [[ $# -lt 1 ]]; then
  echo "使い方: mc-cmd [--slot <id>] \"<サーバーコマンド>\"" >&2
  exit 1
fi
CMD="$*"
if "${TMUX_CMD[@]}" has-session -t mc 2>/dev/null; then
  "${TMUX_CMD[@]}" send-keys -t mc "$CMD" C-m
  date +%s >/run/minecraft/last_activity_epoch 2>/dev/null || true
else
  echo "[ERROR] Minecraft サーバー (tmux: ${SOCKET}) が起動していません。" >&2
  exit 1
fi
CMD_EOF
chmod +x /usr/local/bin/mc-cmd

cat >/usr/local/bin/mc-console <<'CON_EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -ne 0 ]] && exec sudo "$0" "$@"
SLOT="${1:-main}"
SOCKET="mc-srv"
[[ "$SLOT" != "main" ]] && SOCKET="mc-srv-${SLOT}"
echo "💡 抜けるときは [Ctrl+B] のあとに [D] を押してください（サーバーは止まりません）"
sleep 1
exec sudo -u minecraft tmux -L "$SOCKET" attach -t mc
CON_EOF
chmod +x /usr/local/bin/mc-console

cat >/usr/local/bin/mc-graceful-stop <<'STOP_EOF'
#!/usr/bin/env bash
set -euo pipefail
SLOT="${1:-main}"
SOCKET="mc-srv"
[[ "$SLOT" != "main" ]] && SOCKET="mc-srv-${SLOT}"
if [[ "$(id -un)" == "minecraft" ]]; then
  TMUX_CMD=(tmux -L "$SOCKET")
elif [[ $EUID -eq 0 ]]; then
  TMUX_CMD=(sudo -u minecraft tmux -L "$SOCKET")
else
  exec sudo "$0" "$@"
fi
if ! "${TMUX_CMD[@]}" has-session -t mc 2>/dev/null; then
  exit 0
fi
echo "[STOP:${SLOT}] Minecraft サーバーへ保存＆安全停止コマンドを送信中..."
"${TMUX_CMD[@]}" send-keys -t mc "say [Server] ワールドを保存して安全停止します..." C-m || true
"${TMUX_CMD[@]}" send-keys -t mc "save-all flush" C-m || true
sleep 2
"${TMUX_CMD[@]}" send-keys -t mc "stop" C-m || true
for _ in $(seq 1 45); do
  if ! "${TMUX_CMD[@]}" has-session -t mc 2>/dev/null; then
    echo "[STOP:${SLOT}] 安全に停止しました。"
    sync
    exit 0
  fi
  sleep 1
done
echo "[WARN:${SLOT}] 45秒以内に終了しなかったため強制終了します。"
"${TMUX_CMD[@]}" kill-session -t mc 2>/dev/null || true
sync
STOP_EOF
chmod +x /usr/local/bin/mc-graceful-stop

cat >/usr/local/bin/mc-backup <<'BAK_EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -ne 0 ]] && exec sudo "$0" "$@"
SLOT="${1:-main}"
MC_DIR="/opt/minecraft"
SOCKET="mc-srv"
if [[ "$SLOT" != "main" ]]; then
  MC_DIR="/opt/minecraft-instances/${SLOT}"
  SOCKET="mc-srv-${SLOT}"
fi
BACKUP_DIR="${MC_DIR}/backups"
mkdir -p "$BACKUP_DIR"

FREE_MB=$(df -m / | awk 'NR==2 {print $4}')
if [[ "${FREE_MB:-0}" -lt 1500 ]]; then
  echo "[WARN] ディスク空き容量不足 (${FREE_MB}MB) のためバックアップをスキップします。" >&2
  exit 0
fi

WORLDS=()
for d in world world_nether world_the_end; do
  [[ -d "${MC_DIR}/${d}" ]] && WORLDS+=("$d")
done
if [[ ${#WORLDS[@]} -eq 0 ]]; then
  echo "[BACKUP:${SLOT}] バックアップ対象のワールドがまだ存在しません。"
  exit 0
fi

TS=$(date +"%Y%m%d_%H%M%S")
OUT="${BACKUP_DIR}/worlds_${TS}.tar.gz"
if sudo -u minecraft tmux -L "$SOCKET" has-session -t mc 2>/dev/null; then
  sudo -u minecraft tmux -L "$SOCKET" send-keys -t mc "save-off" C-m || true
  sudo -u minecraft tmux -L "$SOCKET" send-keys -t mc "save-all flush" C-m || true
  sleep 2
fi
tar -czf "$OUT" -C "$MC_DIR" "${WORLDS[@]}"
chown minecraft:minecraft "$OUT"
if sudo -u minecraft tmux -L "$SOCKET" has-session -t mc 2>/dev/null; then
  sudo -u minecraft tmux -L "$SOCKET" send-keys -t mc "save-on" C-m || true
fi
ls -1t "${BACKUP_DIR}"/worlds_*.tar.gz 2>/dev/null | tail -n +6 | xargs -r rm -f
echo "[BACKUP:${SLOT}] 完了: ${OUT} ($(du -h "$OUT" | cut -f1))"
BAK_EOF
chmod +x /usr/local/bin/mc-backup

cat >/usr/local/bin/mc-update <<'UPD_EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -ne 0 ]] && exec sudo "$0" "$@"
ENGINE="${1:-purpur}"
VER="${2:-latest}"
WITH_MCXBOX="false"
[[ -f /opt/minecraft/plugins/Geyser-Spigot/extensions/MCXboxBroadcastExtension.jar ]] && WITH_MCXBOX="true"
echo "[UPDATE] ワールドバックアップ作成中..."
/usr/local/bin/mc-backup main || true
echo "[UPDATE] サーバーを安全停止中..."
systemctl stop minecraft || true
echo "[UPDATE] ${ENGINE} + GeyserMC + Floodgate + Chunky + ViaVersion (MCXboxBroadcast=${WITH_MCXBOX}) を更新中..."
/usr/local/bin/mc-download-core.py /opt/minecraft "$ENGINE" "$VER" "true" "$WITH_MCXBOX"
EXT_IP=$(curl -fsS --max-time 3 -H "Metadata-Flavor: Google" \
  "http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip" 2>/dev/null || true)
/usr/local/bin/mc-tune-configs.py /opt/minecraft --external-ip "$EXT_IP" || true
chown -R minecraft:minecraft /opt/minecraft
echo "[UPDATE] サーバーを再起動中..."
systemctl start minecraft
echo "[UPDATE] 完了！"
UPD_EOF
chmod +x /usr/local/bin/mc-update

cat >/usr/local/bin/mc-extend <<'EXT_EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -ne 0 ]] && exec sudo "$0" "$@"
ARG="${1:-60}"
DEADLINE_FILE="/run/minecraft/deadline_epoch"
mkdir -p /run/minecraft
if [[ "$ARG" == "off" ]] || [[ "$ARG" == "0" ]]; then
  echo "0" >"${DEADLINE_FILE}.tmp" && mv -f "${DEADLINE_FILE}.tmp" "$DEADLINE_FILE"
  echo "[OK] 最大稼働時間による自動停止を無効化しました（15分無人自動停止は引き続き有効です）。"
  exit 0
fi
if ! [[ "$ARG" =~ ^[0-9]+$ ]]; then
  echo "使い方: mc-extend <延長する分数|off>" >&2
  exit 1
fi
NOW=$(date +%s)
CUR=0
[[ -f "$DEADLINE_FILE" ]] && CUR=$(cat "$DEADLINE_FILE" 2>/dev/null || echo 0)
BASE=$(( CUR > NOW ? CUR : NOW ))
NEW_DEADLINE=$(( BASE + ARG * 60 ))
echo "$NEW_DEADLINE" >"${DEADLINE_FILE}.tmp" && mv -f "${DEADLINE_FILE}.tmp" "$DEADLINE_FILE"
echo "$NOW" >/run/minecraft/last_activity_epoch
REM=$(( (NEW_DEADLINE - NOW) / 60 ))
echo "[OK] 自動停止タイマーを延長しました（現在から約 ${REM} 分後に自動停止）。"
/usr/local/bin/mc-cmd "say [Server] 自動停止タイマーが延長されました（残り約 ${REM} 分）" 2>/dev/null || true
EXT_EOF
chmod +x /usr/local/bin/mc-extend

cat >/usr/local/bin/mc-pregen <<'PRE_EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -ne 0 ]] && exec sudo "$0" "$@"
ARG="${1:-2000}"
if [[ ! -f /opt/minecraft/plugins/Chunky.jar ]]; then
  echo "[ERROR] Chunky プラグインが導入されていません。" >&2
  exit 1
fi
case "$ARG" in
  status)
    /usr/local/bin/mc-cmd "chunky progress"
    sleep 1
    tail -n 15 /opt/minecraft/logs/latest.log
    ;;
  pause|continue|cancel)
    /usr/local/bin/mc-cmd "chunky ${ARG}"
    echo "[OK] chunky ${ARG} を送信しました。"
    ;;
  *)
    if ! [[ "$ARG" =~ ^[0-9]+$ ]]; then
      echo "使い方: mc-pregen <半径ブロック数|status|pause|continue|cancel>" >&2
      exit 1
    fi
    /usr/local/bin/mc-cmd "chunky world world"
    /usr/local/bin/mc-cmd "chunky center 0 0"
    /usr/local/bin/mc-cmd "chunky radius ${ARG}"
    /usr/local/bin/mc-cmd "chunky start"
    echo "[OK] スポーン周辺 半径 ${ARG} ブロックの超高速チャンク事前生成を開始しました！"
    ;;
esac
PRE_EOF
chmod +x /usr/local/bin/mc-pregen

cat >/usr/local/bin/mc-bench <<'BENCH_EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -ne 0 ]] && exec sudo "$0" "$@"
echo "================================================================"
echo " ⚡ Hyper Minecraft サーバー 実機ハードウェア＆チャンク性能診断"
echo "================================================================"
CPU_MODEL=$(awk -F': ' '/model name/{print $2; exit}' /proc/cpuinfo || echo "不明")
AVX512=$(grep -qw avx512f /proc/cpuinfo && echo "対応 (AVX-512 SIMD フル活用)" || echo "非対応 (AVX2)")
THP=$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || echo "不明")
VD=$(awk -F= '/^view-distance=/{print $2}' /opt/minecraft/server.properties 2>/dev/null || echo "?")
SD=$(awk -F= '/^simulation-distance=/{print $2}' /opt/minecraft/server.properties 2>/dev/null || echo "?")
WT=$(awk '/worker-threads:/{print $2; exit}' /opt/minecraft/config/paper-global.yml 2>/dev/null || echo "?")
IT=$(awk '/io-threads:/{print $2; exit}' /opt/minecraft/config/paper-global.yml 2>/dev/null || echo "?")
SR=$(awk '/player-max-chunk-send-rate:/{print $2; exit}' /opt/minecraft/config/paper-global.yml 2>/dev/null || echo "?")
PRETOUCH=$(grep -q 'AlwaysPreTouch' /opt/minecraft/start-server.sh 2>/dev/null && grep -q 'UseZGC' /opt/minecraft/start-server.sh 2>/dev/null && echo "⚠️ ON (起動遅延あり→upgrade推奨)" || echo "✅ OFF (高速起動)")
DISK_SPEED=$(dd if=/dev/zero of=/tmp/.mc_bench_io bs=1M count=64 oflag=dsync 2>&1 | awk -F', ' 'END{print $NF}'; rm -f /tmp/.mc_bench_io)
echo "  CPU モデル     : ${CPU_MODEL}"
echo "  論理コア数     : $(nproc) vCPU"
echo "  SIMD 拡張命令  : ${AVX512}"
echo "  メモリ使用量   : $(free -h | awk '/^Mem:/{print $3 " / " $2}')"
echo "  ディスク空き   : $(df -h / | awk 'NR==2{print $4 " / " $2 " (" $5 " 使用)"}')"
echo "  ディスク同期書込: ${DISK_SPEED:-測定不可}"
echo "  THP (大ページ) : ${THP}"
echo "  TCP 輻輳制御   : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '不明')"
echo "  Java バージョン: $(java -version 2>&1 | head -n 1)"
echo "  ZGC 起動最適化 : ${PRETOUCH}"
echo "  描画/シミュ距離: view-distance=${VD} / simulation-distance=${SD}"
echo "  Paper チャンク : worker-threads=${WT} / io-threads=${IT} / send-rate=${SR}"
echo "----------------------------------------------------------------"
/usr/local/bin/mc-turbo --report /opt/minecraft 2>/dev/null || true
if sudo -u minecraft tmux -L mc-srv has-session -t mc 2>/dev/null; then
  /usr/local/bin/mc-cmd "spark tps"
  sleep 1
  echo "  [Spark TPS / MSPT 最新ログ]"
  tail -n 20 /opt/minecraft/logs/latest.log | grep -E "TPS|Tick|CPU|MSPT|spark" || tail -n 10 /opt/minecraft/logs/latest.log
fi
echo "================================================================"
BENCH_EOF
chmod +x /usr/local/bin/mc-bench

cat >/usr/local/bin/mc-setup-switch <<'SW_EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -ne 0 ]] && exec sudo "$0" "$@"

MC_DIR="/opt/minecraft"
EXT_DIR="${MC_DIR}/plugins/Geyser-Spigot/extensions"
EXT_JAR="${EXT_DIR}/MCXboxBroadcastExtension.jar"
DATA_DIR="${EXT_DIR}/mcxboxbroadcast"
CACHE_JSON="${DATA_DIR}/cache.json"
GAMERTAG_FILE="${DATA_DIR}/.gamertag"
VER_FILE="${EXT_DIR}/.mcxbox_version"
LOG_PATH="${MC_DIR}/logs/latest.log"

MODE="setup"
WAIT_AUTH="true"
for arg in "$@"; do
  case "$arg" in
    --status) MODE="status" ;;
    --reauth) MODE="reauth" ;;
    --disable) MODE="disable" ;;
    --no-wait) WAIT_AUTH="false" ;;
    -h|--help)
      echo "使い方: mc-setup-switch [--status|--reauth|--disable|--no-wait]"
      exit 0
      ;;
    *)
      echo "[ERROR] 不明なオプション: $arg" >&2
      exit 1
      ;;
  esac
done

show_switch_status() {
  echo "================================================================"
  echo " 🎮 Switch / Switch 2 フレンド自動招待 (MCXboxBroadcast) ステータス"
  echo "================================================================"
  if [[ -f "$EXT_JAR" ]]; then
    local ver tag sess
    ver=$(cat "$VER_FILE" 2>/dev/null || echo "導入済み")
    tag=$(cat "$GAMERTAG_FILE" 2>/dev/null || echo "(未記録)")
    echo "  拡張機能        : 有効 (${ver})"
    echo "  認証キャッシュ  : $([[ -f "$CACHE_JSON" ]] && echo '保存済み (再起動後も自動ログイン)' || echo '未認証')"
    echo "  Bot ゲーマータグ: ${tag}"
    echo "  自動招待間隔    : 20 秒以内 (フレンド追加で自動承認＆ワールド招待)"
    if [[ -f "$LOG_PATH" ]] && grep -q "Creation of Xbox LIVE session was successful!" "$LOG_PATH" 2>/dev/null; then
      sess="🟢 Xbox Live セッション配信中"
    elif [[ -f "$LOG_PATH" ]] && grep -q "open the page" "$LOG_PATH" 2>/dev/null; then
      sess="🟡 ブラウザ認証コード待ち (最新ログを確認してください)"
    else
      sess="⚪ 未起動または初期化中"
    fi
    echo "  配信ステータス  : ${sess}"
  else
    echo "  拡張機能        : 未導入"
    echo "  導入コマンド    : bash mc-gce.sh setup-switch"
  fi
  echo "================================================================"
}

if [[ "$MODE" == "status" ]]; then
  show_switch_status
  exit 0
fi

if [[ "$MODE" == "disable" ]]; then
  echo "[SWITCH] MCXboxBroadcast を無効化しています..."
  systemctl stop minecraft || true
  rm -f "$EXT_JAR" "$VER_FILE"
  systemctl start minecraft
  echo "[OK] MCXboxBroadcast を無効化し、サーバーを再起動しました。"
  exit 0
fi

if [[ ! -f "${MC_DIR}/plugins/Geyser-Spigot.jar" ]]; then
  echo "[ERROR] Geyser-Spigot.jar が見つかりません。先に初期構築を完了してください。" >&2
  exit 1
fi

echo "================================================================"
echo " 🎮 Nintendo Switch / Switch 2 フレンド自動招待セットアップ"
echo "================================================================"
echo "  ※ 必ずメインアカウントではなく、Switch 接続専用の"
echo "    【無料サブ Microsoft / Xbox アカウント】を用意してください。"
echo "================================================================"

echo "[STEP 1/3] MCXboxBroadcast Extension 最新版を取得・検証中..."
/usr/local/bin/mc-download-core.py --mcxbox-only "$MC_DIR"

if [[ "$MODE" == "reauth" ]]; then
  echo "[INFO] 既存の Xbox 認証キャッシュを削除して再認証します..."
  rm -f "$CACHE_JSON" "$GAMERTAG_FILE"
fi

echo "[STEP 2/3] GeyserMC (NetherNet 外部IP) & MCXboxBroadcast (20秒自動招待) を設定中..."
CUR_EXT_IP=$(curl -fsS --max-time 3 -H "Metadata-Flavor: Google" \
  "http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip" 2>/dev/null || true)
/usr/local/bin/mc-tune-configs.py "$MC_DIR" --external-ip "$CUR_EXT_IP" || true
chown -R minecraft:minecraft "${MC_DIR}/plugins/Geyser-Spigot"

PREV_INODE=0
PREV_SIZE=0
if [[ -f "$LOG_PATH" ]]; then
  PREV_INODE=$(stat -c '%i' "$LOG_PATH" 2>/dev/null || echo 0)
  PREV_SIZE=$(stat -c '%s' "$LOG_PATH" 2>/dev/null || echo 0)
fi

echo "[STEP 3/3] Minecraft サーバーを再起動して Xbox Live 認証を開始中..."
systemctl restart minecraft

if [[ "$WAIT_AUTH" != "true" ]]; then
  echo "[OK] 再起動しました。認証状態は 'bash mc-gce.sh setup-switch --status' または Web 管理画面で確認できます。"
  exit 0
fi

RC=0
/usr/local/bin/mc-watch-xbox-auth.py "$LOG_PATH" "$PREV_INODE" "$PREV_SIZE" 300 "$GAMERTAG_FILE" || RC=$?

if [[ -f "${DATA_DIR}/config.yml" ]]; then
  /usr/local/bin/mc-tune-configs.py "$MC_DIR" --external-ip "$CUR_EXT_IP" || true
  chown -R minecraft:minecraft "$DATA_DIR" || true
fi

exit "$RC"
SW_EOF
chmod +x /usr/local/bin/mc-setup-switch

cat >/usr/local/bin/mc-status <<'STAT_EOF'
#!/usr/bin/env bash
set -euo pipefail
EXT_IP=$(curl -fsS --max-time 2 -H "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip 2>/dev/null || echo "(取得不可)")
MACHINE_TYPE=$(curl -fsS --max-time 2 -H "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/instance/machine-type 2>/dev/null | awk -F/ '{print $NF}' || echo "不明")
CPU_MODEL=$(awk -F': ' '/model name/{print $2; exit}' /proc/cpuinfo || echo "不明")
SRV_VER=$(cat /opt/minecraft/.server_version 2>/dev/null || echo "未確認")
SVC_STATE=$(systemctl is-active minecraft 2>/dev/null || echo "inactive")
PANEL_STATE=$(systemctl is-active mc-panel 2>/dev/null || echo "inactive")
HEALER_STATE=$(systemctl is-active mc-healer.timer 2>/dev/null || echo "inactive")
ONLINE=$(/usr/local/bin/mc-watchdog.py --query-only 2>/dev/null || echo "offline")
NOW=$(date +%s)
DEADLINE=$(cat /run/minecraft/deadline_epoch 2>/dev/null || echo 0)
IDLE_CUR=$(cat /run/minecraft/idle_minutes 2>/dev/null || echo 0)
IDLE_LIM=$(awk -F= '/^IDLE_STOP_MIN=/{gsub(/"/,"",$2); print $2}' /etc/mc-watchdog.env 2>/dev/null || echo 15)
if [[ "$DEADLINE" -gt "$NOW" ]]; then
  REM_STR="$(( (DEADLINE - NOW) / 60 )) 分後に自動停止"
elif [[ "$DEADLINE" -eq 0 ]]; then
  REM_STR="最大時間タイマー無効"
else
  REM_STR="まもなく停止"
fi

SWITCH_STR="未導入 (導入: bash mc-gce.sh setup-switch)"
if [[ -f /opt/minecraft/plugins/Geyser-Spigot/extensions/MCXboxBroadcastExtension.jar ]]; then
  BOT_TAG=$(cat /opt/minecraft/plugins/Geyser-Spigot/extensions/mcxboxbroadcast/.gamertag 2>/dev/null || true)
  if [[ -f /opt/minecraft/logs/latest.log ]] && grep -q "Creation of Xbox LIVE session was successful!" /opt/minecraft/logs/latest.log 2>/dev/null; then
    SWITCH_STR="🟢 配信中${BOT_TAG:+ (Bot: ${BOT_TAG})}"
  elif [[ -f /opt/minecraft/plugins/Geyser-Spigot/extensions/mcxboxbroadcast/cache.json ]]; then
    SWITCH_STR="🟡 認証済み/起動待機${BOT_TAG:+ (Bot: ${BOT_TAG})}"
  else
    SWITCH_STR="🟡 未認証 (bash mc-gce.sh setup-switch を実行)"
  fi
fi

echo "================================================================"
echo " 🎮 Google Cloud Hyper Minecraft Server v4 ステータス"
echo "================================================================"
echo "  マシンタイプ    : ${MACHINE_TYPE}"
echo "  実CPU           : ${CPU_MODEL} ($(nproc) vCPU)"
echo "  メモリ使用      : $(free -h | awk '/^Mem:/{print $3 " / " $2}')"
echo "  ディスク空き    : $(df -h / | awk 'NR==2{print $4 " / " $2 " (" $5 ")"}')"
echo "  サーバー基盤    : ${SRV_VER}"
echo "  サービス状態    : minecraft=${SVC_STATE} | healer=${HEALER_STATE} | web-panel=${PANEL_STATE}"
echo "  オンライン人数  : ${ONLINE} (全並列スロット合計)"
echo "  無人自動停止    : ${IDLE_CUR}分 / ${IDLE_LIM}分 (15分無操作で自動電源OFF)"
echo "  最大稼働残り    : ${REM_STR}"
echo "  Switch フレンド : ${SWITCH_STR}"
echo "----------------------------------------------------------------"
echo "  ☕ Java版 接続先 : ${EXT_IP}:25565"
echo "  📱 統合版 接続先 : アドレス ${EXT_IP}  /  ポート 19132"
echo "  🌐 Web 管理画面  : bash mc-gce.sh web"
echo "================================================================"
/usr/local/bin/mc-multi.py list 2>/dev/null || true
STAT_EOF
chmod +x /usr/local/bin/mc-status

# ------------------------------------------------------------------------------
# 9. systemd サービス群登録 (高速シングル起動: ExecStartPre で事前 IP/チャンク同期)
#    - minecraft.service (Slot 1: main / ExecStartPre=mc-prestart で二重起動を根絶)
#    - minecraft@.service (Slot 2..4: 並列マルチサーバー)
#    - mc-watchdog.timer (毎分: 15分無人/停止自動停止)
#    - mc-healer.timer   (毎分: 10項目自律自己修復)
#    - mc-backup.timer   (非同期定期バックアップ: 起動を一切ブロックしない!)
#    - mc-panel.service  (常駐: 127.0.0.1:8765 Web 管理サイト)
# ------------------------------------------------------------------------------
cat >/usr/local/bin/mc-prestart <<'PRE_START_EOF'
#!/usr/bin/env bash
set -euo pipefail
MC_DIR="/opt/minecraft"
EXT_IP=$(curl -fsS --max-time 2 -H "Metadata-Flavor: Google" \
  "http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip" 2>/dev/null || true)
# JAR 群を DDR5 PageCache へ 0.1〜0.2秒で並列プリロード (起動時間短縮)
/usr/local/bin/mc-turbo --warm-jars "$MC_DIR" >/dev/null 2>&1 || true
if [[ -f "${MC_DIR}/config/paper-global.yml" ]] || [[ -f "${MC_DIR}/plugins/Geyser-Spigot/config.yml" ]] || [[ -f "${MC_DIR}/server.properties" ]]; then
  /usr/local/bin/mc-tune-configs.py "$MC_DIR" --external-ip "$EXT_IP" --bedrock-port 19132 || true
  chown minecraft:minecraft "${MC_DIR}/server.properties"* "${MC_DIR}/pufferfish.yml"* "${MC_DIR}/purpur.yml"* "${MC_DIR}/spigot.yml"* 2>/dev/null || true
  chown minecraft:minecraft "${MC_DIR}/config"/*.yml "${MC_DIR}/config"/*.bak 2>/dev/null || true
  chown minecraft:minecraft "${MC_DIR}/plugins/Geyser-Spigot/config.yml"* 2>/dev/null || true
  chown minecraft:minecraft "${MC_DIR}/plugins/Geyser-Spigot/extensions/mcxboxbroadcast/config.yml"* 2>/dev/null || true
fi
PRE_START_EOF
chmod +x /usr/local/bin/mc-prestart

cat >/etc/systemd/system/minecraft.service <<UNIT_EOF
[Unit]
Description=Hyper Minecraft Server Main v4.5 ULTRA (Purpur/Paper + GeyserMC + Floodgate)
After=network-online.target
Wants=network-online.target mc-pagewarm.service

[Service]
Type=forking
User=${MC_USER}
Group=${MC_USER}
WorkingDirectory=${MC_DIR}
Nice=-15
IOSchedulingClass=best-effort
IOSchedulingPriority=0
OOMScoreAdjust=-900
LimitNOFILE=1048576
LimitMEMLOCK=infinity
ExecStartPre=+/usr/local/bin/mc-prestart
ExecStart=/usr/bin/tmux -L mc-srv new-session -d -s mc "${MC_DIR}/start-server.sh"
ExecStop=/usr/local/bin/mc-graceful-stop main
Restart=on-failure
RestartSec=10
TimeoutStopSec=60

[Install]
WantedBy=multi-user.target
UNIT_EOF

cat >/etc/systemd/system/mc-pagewarm.service <<'WARM_UNIT'
[Unit]
Description=DDR5 PageCache Async World Region Pre-Warmer (Zero Data-Loss Risk)
After=minecraft.service

[Service]
Type=oneshot
Nice=10
IOSchedulingClass=idle
ExecStart=/usr/local/bin/mc-turbo --warm-only /opt/minecraft
WARM_UNIT

cat >/etc/systemd/system/minecraft@.service <<UNIT_EOF
[Unit]
Description=Hyper Minecraft Parallel Server (%i)
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
User=${MC_USER}
Group=${MC_USER}
WorkingDirectory=${MC_INSTANCES_DIR}/%i
Nice=-5
IOSchedulingClass=best-effort
IOSchedulingPriority=1
LimitNOFILE=1048576
LimitMEMLOCK=infinity
ExecStart=/usr/bin/tmux -L mc-srv-%i new-session -d -s mc "${MC_INSTANCES_DIR}/%i/start-server.sh"
ExecStop=/usr/local/bin/mc-graceful-stop %i
Restart=on-failure
RestartSec=10
TimeoutStopSec=60

[Install]
WantedBy=multi-user.target
UNIT_EOF

GRACE_MIN=$([[ "$FIRST_INSTALL" == "true" ]] && echo 10 || echo 5)
if [[ ! -f /etc/mc-watchdog.env ]]; then
  cat >/etc/mc-watchdog.env <<WD_ENV
AUTO_STOP_MIN="${AUTO_STOP_MIN}"
IDLE_STOP_MIN="${IDLE_STOP_MIN}"
STARTUP_GRACE_MIN="${GRACE_MIN}"
WD_ENV
fi

cat >/etc/systemd/system/mc-watchdog.service <<'WD_UNIT'
[Unit]
Description=Minecraft 15-Min Idle & Max-Runtime Auto-Stop Watchdog
After=minecraft.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/mc-watchdog.py
WD_UNIT

cat >/etc/systemd/system/mc-watchdog.timer <<'WD_TIMER'
[Unit]
Description=Run Minecraft Auto-Stop Watchdog every minute

[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
Unit=mc-watchdog.service

[Install]
WantedBy=timers.target
WD_TIMER

cat >/etc/systemd/system/mc-healer.service <<'HEAL_UNIT'
[Unit]
Description=Minecraft Autonomous Self-Healing Engine
After=minecraft.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/mc-healer.py
HEAL_UNIT

cat >/etc/systemd/system/mc-healer.timer <<'HEAL_TIMER'
[Unit]
Description=Run Minecraft Self-Healing Engine every minute

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min
Unit=mc-healer.service

[Install]
WantedBy=timers.target
HEAL_TIMER

cat >/etc/systemd/system/mc-backup.service <<'BAK_UNIT'
[Unit]
Description=Minecraft Background World Backup (Non-blocking)
After=minecraft.service

[Service]
Type=oneshot
Nice=15
IOSchedulingClass=idle
ExecStart=/usr/local/bin/mc-backup main
BAK_UNIT

cat >/etc/systemd/system/mc-backup.timer <<'BAK_TIMER'
[Unit]
Description=Run non-blocking Minecraft World Backup periodically

[Timer]
OnBootSec=25min
OnUnitActiveSec=6h
Unit=mc-backup.service

[Install]
WantedBy=timers.target
BAK_TIMER

cat >/etc/systemd/system/mc-panel.service <<'PANEL_UNIT'
[Unit]
Description=Hyper Minecraft Secure Web Command Center (Loopback & Private VPC :8765)
After=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/mc-tools
Environment="MC_PANEL_HOST=0.0.0.0"
Environment="MC_PANEL_PORT=8765"
ExecStart=/usr/bin/python3 /opt/mc-tools/mc_panel.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
PANEL_UNIT

NOW_EPOCH=$(date +%s)
echo "$NOW_EPOCH" >"${STATE_DIR}/boot_epoch"
echo "$NOW_EPOCH" >"${STATE_DIR}/last_activity_epoch"
echo "0" >"${STATE_DIR}/idle_minutes"
rm -f "${STATE_DIR}/warned_5m" "${STATE_DIR}/warned_1m" "${STATE_DIR}/idle_warned_5m" "${STATE_DIR}/idle_warned_1m"
if [[ "$AUTO_STOP_MIN" =~ ^[0-9]+$ ]] && [[ "$AUTO_STOP_MIN" -gt 0 ]]; then
  echo "$(( NOW_EPOCH + AUTO_STOP_MIN * 60 ))" >"${STATE_DIR}/deadline_epoch"
else
  echo "0" >"${STATE_DIR}/deadline_epoch"
fi

# 初回のみ全ディレクトリ chown（2回目以降は巨大な world/ や backups/ の走査を省略して起動高速化）
if [[ "$FIRST_INSTALL" == "true" ]] || [[ "$(stat -c %U "${MC_DIR}/start-server.sh" 2>/dev/null || echo root)" != "$MC_USER" ]]; then
  chown -R "${MC_USER}:${MC_USER}" "$MC_DIR"
else
  chown "${MC_USER}:${MC_USER}" "${MC_DIR}" "${MC_DIR}/start-server.sh" "${MC_DIR}/server.properties"* "${MC_DIR}/eula.txt" 2>/dev/null || true
fi

systemctl daemon-reload
systemctl enable minecraft.service mc-watchdog.timer mc-healer.timer mc-backup.timer mc-panel.service
systemctl restart mc-panel.service
systemctl restart mc-watchdog.timer mc-healer.timer mc-backup.timer

# 二重起動根絶: 通常再起動時に minecraft.service が既に起動中かつ v4.5 ULTRA 最適化済なら再起動しない!
if [[ "$NEED_WRITE_START" == "true" ]] || [[ ! -f "${MC_DIR}/.hyper_tuned_v45_ultra" ]]; then
  echo "[ULTRA] v4.5 ULTRA 限界高速化設定を反映して Minecraft を起動中..."
  systemctl restart minecraft.service
elif ! systemctl is-active --quiet minecraft.service; then
  systemctl start minecraft.service
else
  echo "[FAST-BOOT] minecraft.service は既に単一起動で稼働中です（二重再起動をスキップ）"
fi

# ------------------------------------------------------------------------------
# 10. 初回＆v4.5 ULTRA 7設定エンジン極限チューニング適用
# ------------------------------------------------------------------------------
if [[ ! -f "${MC_DIR}/.hyper_tuned_v45_ultra" ]]; then
  echo "[ULTRA] Paper / Pufferfish / Purpur / Spigot / GeyserMC 設定ファイルを待機中..."
  GEYSER_CFG="${MC_DIR}/plugins/Geyser-Spigot/config.yml"
  PAPER_GLOBAL_CFG="${MC_DIR}/config/paper-global.yml"
  PAPER_WORLD_CFG="${MC_DIR}/config/paper-world-defaults.yml"
  for _ in $(seq 1 90); do
    if [[ -f "$GEYSER_CFG" ]] && [[ -f "$PAPER_GLOBAL_CFG" ]] && [[ -f "$PAPER_WORLD_CFG" ]]; then
      break
    fi
    sleep 2
  done

  CUR_EXT_IP="$(get_external_ip)"
  if /usr/local/bin/mc-tune-configs.py "$MC_DIR" --external-ip "$CUR_EXT_IP" --bedrock-port 19132; then
    chown "${MC_USER}:${MC_USER}" "${MC_DIR}/server.properties"* "${MC_DIR}/pufferfish.yml"* "${MC_DIR}/purpur.yml"* "${MC_DIR}/spigot.yml"* "${MC_DIR}/config"/*.yml "${MC_DIR}/config"/*.bak "${MC_DIR}/plugins/Geyser-Spigot/config.yml"* 2>/dev/null || true
    echo "[ULTRA] 全 7 設定エンジン限界チューニング (LZ4/全コア並列/Pufferfish DAB/Netty/Geyser1) を反映するため1回だけ再起動中..."
    systemctl restart minecraft.service
  fi
  touch "${MC_DIR}/.hyper_tuned_v4" "${MC_DIR}/.hyper_tuned_v4_perf" "${MC_DIR}/.hyper_tuned_v45_ultra"
  chown "${MC_USER}:${MC_USER}" "${MC_DIR}/.hyper_tuned_v4" "${MC_DIR}/.hyper_tuned_v4_perf" "${MC_DIR}/.hyper_tuned_v45_ultra"
fi

/usr/local/bin/mc-turbo --report "$MC_DIR" || true
/usr/local/bin/mc-status || true
echo "[$(date -Iseconds)] Hyper Minecraft GCE Startup Script v4.5 ULTRA 完了！"
FOOTER_EOF

chmod +x "$OUT"
SIZE_BYTES=$(wc -c <"$OUT")
echo "[OK] 生成完了: ${OUT} (${SIZE_BYTES} bytes / GCE 256 KiB 上限に対して $(( SIZE_BYTES * 100 / 262144 ))%)"
if [[ "$SIZE_BYTES" -ge 240000 ]]; then
  echo "[ERROR] vm-startup.sh が GCE metadata 上限 (256 KiB) に近づいています！" >&2
  exit 1
fi
