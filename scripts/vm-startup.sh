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
exec > >(tee -a "$LOG_FILE") 2>&1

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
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
n//3P/8fWSv2OgBwAwA=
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

# 既存 VM が旧フラグ (AlwaysPreTouch や CompactObjectHeaders 未適用) なら HEAP を保持したまま ULTRA 化
NEED_WRITE_START="false"
if [[ ! -f "${MC_DIR}/start-server.sh" ]]; then
  NEED_WRITE_START="true"
elif grep -q 'UseZGC' "${MC_DIR}/start-server.sh" && ! grep -q 'UseCompactObjectHeaders' "${MC_DIR}/start-server.sh"; then
  OLD_HEAP=$(awk -F'"' '/^HEAP=/{print $2; exit}' "${MC_DIR}/start-server.sh" || true)
  [[ -n "$OLD_HEAP" ]] && HEAP_SIZE="$OLD_HEAP"
  echo "[ULTRA] 既存 start-server.sh を Java 25 CompactObjectHeaders + 適応 ZGC + 高速起動へ自動アップグレードします (HEAP=${HEAP_SIZE})"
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
Description=Hyper Minecraft Secure Local Web Command Center (127.0.0.1:8765)
After=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/mc-tools
Environment="MC_PANEL_HOST=127.0.0.1"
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
