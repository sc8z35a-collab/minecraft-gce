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
vT//H6oz3A4AIAMA
__VM_TOOLS_PAYLOAD__

chmod +x "${TOOLS_DIR}"/*.py
ln -sf "${TOOLS_DIR}/mc_download_core.py" /usr/local/bin/mc-download-core.py
ln -sf "${TOOLS_DIR}/mc_tune_configs.py" /usr/local/bin/mc-tune-configs.py
ln -sf "${TOOLS_DIR}/mc_multi.py" /usr/local/bin/mc-multi.py
ln -sf "${TOOLS_DIR}/mc_watchdog.py" /usr/local/bin/mc-watchdog.py
ln -sf "${TOOLS_DIR}/mc_healer.py" /usr/local/bin/mc-healer.py
ln -sf "${TOOLS_DIR}/mc_watch_xbox_auth.py" /usr/local/bin/mc-watch-xbox-auth.py
ln -sf "${TOOLS_DIR}/mc_panel.py" /usr/local/bin/mc-panel.py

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
# 6. EULA & 超性能 server.properties 生成 (初回のみ生成、ユーザー編集を尊重)
# ------------------------------------------------------------------------------
echo "eula=${MC_EULA}" >"${MC_DIR}/eula.txt"

if [[ ! -f "${MC_DIR}/server.properties" ]]; then
  echo "[STEP] 超性能チューニング済み server.properties を生成中..."
  cat >"${MC_DIR}/server.properties" <<PROP_EOF
# Google Cloud Compute Engine Hyper Minecraft (Java + Bedrock + Switch)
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
pause-when-empty-seconds=0
network-compression-threshold=256
max-tick-time=60000
enable-rcon=false
enable-status=true
enable-query=false
PROP_EOF
fi

# ------------------------------------------------------------------------------
# 7. JVM 起動スクリプト生成 (超高速起動 ZGC + SIMD + THP / 既存 v2/v3 の遅延フラグ自動高速化)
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
CONC_GC_THREADS=$([[ "$NCPU" -ge 8 ]] && echo 2 || echo 1)

# 既存 v2/v3 VM が重い -XX:+AlwaysPreTouch + -Xms18G (起動時5〜12秒フリーズ) を使っている場合は自動移行
NEED_WRITE_START="false"
if [[ ! -f "${MC_DIR}/start-server.sh" ]]; then
  NEED_WRITE_START="true"
elif grep -q 'UseZGC' "${MC_DIR}/start-server.sh" && grep -q 'AlwaysPreTouch' "${MC_DIR}/start-server.sh"; then
  OLD_HEAP=$(awk -F'"' '/^HEAP=/{print $2; exit}' "${MC_DIR}/start-server.sh" || true)
  [[ -n "$OLD_HEAP" ]] && HEAP_SIZE="$OLD_HEAP"
  echo "[PERF] 既存 start-server.sh の ZGC AlwaysPreTouch 起動遅延を検出し、爆速起動設定へ自動アップグレードします (HEAP=${HEAP_SIZE})"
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
CONC_GC="${CONC_GC_THREADS}"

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
  # Java 25 Generational ZGC: AlwaysPreTouch を外し初期コミットを 4G にすることで起動を 5〜12 秒短縮
  JVM_FLAGS=(
    -Xms"\$INIT_HEAP" -Xmx"\$HEAP"
    --add-modules=jdk.incubator.vector
    -XX:+UseZGC
    -XX:+UseTransparentHugePages
    -XX:+DisableExplicitGC
    -XX:+PerfDisableSharedMem
    -XX:+UseStringDeduplication
    -XX:ConcGCThreads="\$CONC_GC"
    -XX:ZUncommitDelay=300
  )
fi

exec java "\${JVM_FLAGS[@]}" -jar "${MC_DIR}/server.jar" --nogui
START_EOF
  chmod +x "${MC_DIR}/start-server.sh"
fi

# 既存 v2/v3 の超重い既定値 (view-distance=20 / simulation-distance=10 = 1,681チャンク/人) を1回だけ最適バランス (14/8) へ最適化
if [[ ! -f "${MC_DIR}/.hyper_tuned_v4_perf" ]] && [[ -f "${MC_DIR}/server.properties" ]]; then
  if grep -q '^view-distance=20$' "${MC_DIR}/server.properties" && grep -q '^simulation-distance=10$' "${MC_DIR}/server.properties"; then
    cp -a "${MC_DIR}/server.properties" "${MC_DIR}/server.properties.bak"
    sed -i 's/^view-distance=20$/view-distance=14/; s/^simulation-distance=10$/simulation-distance=8/' "${MC_DIR}/server.properties"
    echo "[PERF] 既定 view-distance=20 -> 14 / simulation-distance=10 -> 8 へ最適化しました（チャンク読み込み負荷を半減 / Web管理画面から変更可）"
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
if [[ -f "${MC_DIR}/config/paper-global.yml" ]] || [[ -f "${MC_DIR}/plugins/Geyser-Spigot/config.yml" ]]; then
  /usr/local/bin/mc-tune-configs.py "$MC_DIR" --external-ip "$EXT_IP" --bedrock-port 19132 || true
  chown minecraft:minecraft "${MC_DIR}/config"/*.yml "${MC_DIR}/config"/*.bak 2>/dev/null || true
  chown minecraft:minecraft "${MC_DIR}/plugins/Geyser-Spigot/config.yml"* 2>/dev/null || true
  chown minecraft:minecraft "${MC_DIR}/plugins/Geyser-Spigot/extensions/mcxboxbroadcast/config.yml"* 2>/dev/null || true
fi
PRE_START_EOF
chmod +x /usr/local/bin/mc-prestart

cat >/etc/systemd/system/minecraft.service <<UNIT_EOF
[Unit]
Description=Hyper Minecraft Server Main (Purpur/Paper + GeyserMC + Floodgate)
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
User=${MC_USER}
Group=${MC_USER}
WorkingDirectory=${MC_DIR}
Nice=-10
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

# 二重起動根絶: 通常再起動時に minecraft.service が既に起動中かつ v4 最適化済なら再起動しない!
if [[ "$NEED_WRITE_START" == "true" ]] || [[ ! -f "${MC_DIR}/.hyper_tuned_v4_perf" ]]; then
  echo "[STEP] 高速化設定を反映して Minecraft を起動中..."
  systemctl restart minecraft.service
elif ! systemctl is-active --quiet minecraft.service; then
  systemctl start minecraft.service
else
  echo "[FAST-BOOT] minecraft.service は既に単一起動で稼働中です（二重再起動をスキップ）"
fi

# ------------------------------------------------------------------------------
# 10. 初回＆v4性能チューニング適用 (paper-global.yml チャンク全コア並列 + Geyser 最適化)
# ------------------------------------------------------------------------------
if [[ ! -f "${MC_DIR}/.hyper_tuned_v4_perf" ]]; then
  echo "[STEP] Paper/Purpur & GeyserMC の設定ファイルを待機中..."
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
    chown "${MC_USER}:${MC_USER}" "${MC_DIR}/config"/*.yml "${MC_DIR}/config"/*.bak "${MC_DIR}/plugins/Geyser-Spigot/config.yml"* 2>/dev/null || true
    echo "[STEP] チャンク爆速化チューニング (worker-threads/io-threads/send-rate) を反映するため1回だけ再起動中..."
    systemctl restart minecraft.service
  fi
  touch "${MC_DIR}/.hyper_tuned_v4" "${MC_DIR}/.hyper_tuned_v4_perf"
  chown "${MC_USER}:${MC_USER}" "${MC_DIR}/.hyper_tuned_v4" "${MC_DIR}/.hyper_tuned_v4_perf"
fi

/usr/local/bin/mc-status || true
echo "[$(date -Iseconds)] Hyper Minecraft GCE Startup Script v4 完了！"
