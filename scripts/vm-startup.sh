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
