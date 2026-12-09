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
H4sIAAAAAAAAA9Q7a3fcRJZ87l9Ro2yIBP10/AAfnLMmcRKDY+fYTmYY49FRq9W2cLckJLUf8fic
uD1AGMhMFoYQICyvDIRAAgPMbiZhkh/Tbjv5F3tvVUkqPdpJZsmesw2xHnXvrVv3Vbfqlpq62jCr
RWfticf3K8NvsL8fr5WhgYp4hd/AYLl/8InKwMHyYN9B+MH7Sv/BgYEnSPkx8hT+Wp6vuYQ8oVm+
ueBqy6afLYoHtf8//e37VanluaWqaZUMa5k4a/6ibR3MSZKUa5qWobta3S8s6AZZ7ifd1/52/+yH
nfaPnfbnna2vO+0rna2LeLN1LVcg3T990r1+YffDP3S23uu0P6Ot3+x8dPPenZ+J7DcdUjhE6t6a
peON7RVdw2louqGQJ4mI0dm63tna6rS/I3K9YetLCpDubP0nbdnstP/e2fq5s3UB/hJ55/LZ7pWv
+rdvftk9936n/Q+OunVOAYxvO+2b9N05YI/28TFFPbd747PdC68D1RPB+MiM4S4bLpkwPZ+cNK0F
Is9MnFTI/W8u7f5wp3vry87W+5T2ORw7MNL+jg8f5QBvzgG1F0anyW/HT5Lujbe7r13dOfvVzpXL
967+DD3vfPXW/bOfdt++SF6YmZqcIHScHzBEJNv+HtAPnzxFSmR69AT8Pb7mGG7N9JbgvrN1no2p
s/Ud8g9yKZFjh8egAQR2t7P1Bn17d/ejL+59eZHqzWw6tusT3bZ8Y9UH7w7e1HXLbwQPr3i2Fdzb
XnDnGsGdt9jyzRDaA00Yfvjkuy09empVHdfWDS+k4pvNkE7LbWCAcY1XW4YX4pwxnbrZMHJ1124S
f81BofOmUWstlztxWD0xOj6pHhmfJiNEKtmOXwrtUcLm8cmZ2dHJw2Mz2TAF0wLHtoArCn1qZowC
CTQAfXYsRHZbltjBr0dnDx8/MnVMHZs8TdsNXy819cKK5uuLNXuhCM4i5cZOj03OzqgTU8cozLLm
lhr2AsItGlrDcAvGsmH5XhFl3YAeJ6YAenrs2PjM7PRLIlmvYXMwKXdydHJsQp2denFsUj06PjEm
wjmaZTSKvr1kAGDuxOhvVEoTQPpzz4/OjKkvjJ4eVU9OTc/Cq76BgcEB9vr5sSPTU4dfDFoqz1YO
9uVyp0cnxo9QCipcp7En1yjqdtMB1ciu9Ls5rXCmXHh2nl/Vwvx6OV8Z2Pg3Scnl9pGdj/+2fetb
cC9qgjc7W1+BURNZ80ytYIEqQQieX1FIX7lvsPuPnyp9O5fPgfVfo6b/BnVquHlz54P2/Yvvds9f
2r7z2e5HN7o33iTyqZkjpUUFRnj4+PjkmHp86tT0xEugxSPA43qOwE/S+2sFVHFNc2uFZ6RhUi72
P5vPaOunbX39A1mNfbSx0ncwbEwSHahkNHGaAwMZbQHJZ4K2g2lG+7PaONG+sC2FNpjRxLHCAfSl
sIYymgKsYABWGq0vo4mjgUg2crlczagTw/JarqHWTNeTlWGKUbddUiOmBWE08LE8SbpsHucAR/MX
i4BqaU1DjrxJ4YTw57tr0QP+AK2pLRm0w1qeGKsQtVV7aWTWbRlKCGms6objk6mZMde13TgFR4NQ
lcv9exQhi/y2qVnaguHSgWF8UnEGkvGPiiwOY+TL0/Bmt/xhAhOU5qM/lYtlzjIEYDptERrif8YZ
aPMGnz/at+ERTH3nT+9s374YTnQYsynLoiTpG9oxygj6CKT1im1aolzr0nrI30YRbyWGXK8xLNsx
LDmkRMU+pR6eHhudJb9nD9NHfg2EyvbgYJmh1gyt1oBgCARwrEX8Iyvk6WDkuZRiVhZBWgRVEBd1
SnuUM5yHilRMch1UyJ4nMECN/QaYEp4nn1dS6FXX0JZib7myn0eKMJOMT2UoHX9mPTaeQyPhSNOw
+HM104NRsUFTmnJdmkDthiYgCF9Ks0p78xqG4chgIgMRwJppNGpMTaalNRprexj8HuI6NRmRTBHC
H+hXb9ieAYgKd1jNt5umrq64pm/IaBLcqqkLWD59AiVU13zDy5OmXQOzNy0fXk3a1CTwkidVTV9q
OcOkatsNeHlUa3hG5AM8RUL7/u/O1l87m+93Nr/stNuxTG/z7d1Pf9q5cJ62Xuts/iFMISFt7Gye
h8yxs3kXkkejd/YYOI+jucC84CdBVAmetaqHVzpihUlNjCQMPzOcgNWwwRIIgiF9Cugxcnsoj6VR
EF+ctT6ZOSB16KeJVKxqS9IjRCxKv+kEAQEcH+82ivCuuA5sLRi+Y9ZkZaO4DvqSRUt/CkJUuaxs
MFmZnkq1C0RML8iTZK7/PJG56vGiua62FogLAomK9oAZyUpVQsGEpAxQP7xlHSytaO4Ckl/fSAOt
S4al2zXwU5hLpJZfh/lmIyOimDBKGruCMecjDvLkqadYJwrRPFJPOEyRGTcfkZJorDda3qKsJP2E
WpcMzRDJLFtWIgAYAh226RHL9qn9p71sEUAEVhFB0G0DaOxtOZnW04M4vAKl+YwE3DKtPAkhfGho
SMkKjZlWFbMs3hX3K6Ez2kl2qEoPKkB7yIG1LAi+SxHWo7POYhpk3SrNtWVd840FG7pjQc2Dt2AL
wWMTFikwwQeNkHWzcAcG7a15EGekPEwJvmY2vGFSM/VE1IviW7imSy/mOu13yAOWAqSz+c29u/+8
d/VSsIgdKJe3b//XvTeudd96jyYGsFJ9na1Xld75AVB018KMmLLmexIN16L7K/mo3fRsAGDzku/W
KYC0/6XC/mZhf212//Hh/SeG98/sPyOJSIFQATO4FVoDGUNrcJsnZB9wUbdBfuCmFlwMVCJcqThq
AjYoATHhItDkioIGfie0cQVBG78jQHh9g0GwSMKTFxR2sdZqOp5MRZUPZKh5ummOsDkLQ/HLltQj
AkVZoMQ0KIX538jBMOuLodCgFSWzeSJpEvbMgt4ID3lZgQt/QfDCIcT9YV98n6T9d7oDcete+69g
QPcv/bBz/XMi73700727/0HAnggYFNji9t2Pd97ejFMS/BYmDc88E0u+ySEyUOlTYcJIc9djgG7G
APNM5d6IxGNKzyEHGsMZow4RiKVkYORzBRjH8HwKIZbCxBiRWH5M8XkE52FkjF5M24r6FwIIdsoi
iAfITdNnOQ+m9mUFU44GhLc5jAhzNHSMWmvz88NBeoCzQiIQCvKMOnQNvwXOMMdGBCYEHfCHHnPf
LyTlHtJlI43kiws36jqwdnPRlT2jxmWZpgfk8IJhxHTklIGhTLIza5yWTatlPMQM0fKLmgNyqMnU
lWG5VfOYZ2ROFRQIN9mOGCAlo8e8Eeu/1yQTzotcZ7jqCeYaNBVrWcXQECXQ1EoiA4E/3D4AdDjR
QDOjPYwnMYNyFoDQXqbCZuuHCTOimjPc8UHK5XxTMMyIA01jTuL6HnIkS/uwZ2iURiTspvcaaylP
lsPenIbpy4CSJ5V0n1yYc0sBVyjH5eCBXw9IB4Jb6YCkPJKOUcBMx562bGToGJIDzdeS2uSaCnxs
rn5gfWljRFpf3oB55QCVNh0kiAHRixC0muB+zO1Sq7FkEAtWWnxBwviDqK0u6IbahAkQacq4Bytw
adS1ViPKbaSsPYviADVZAGH8t9wGXVUs+r4zXCoFpIsLtr3QMIoQDg1YUTVKuD/Y8o0TvL20XCmt
8+6LDa6E0oFgreEarwLV+CZwcZpdZXidx4SgBpFmZF0KSBaONrRl28XlwTHaubSh9LD8BGF4pL4A
z9E0za/UE1zDc+J2yHWPDTQ4giXVaPSQe0fYmFv0nl84aa4NQXXGKpOlikRiSuAoKf1KwTKtZBn+
iu0uFag+6sCOVyqXNB233wsQ2ermAr4IeiiYjoQWJRpOU9MXwbRUf80xkt1rK6CtPXrnuAXE5YRF
IWorRZc7cYk68VyhMo/BAgmzJWLLWrLsFdy+Dhk6A6n1ozKCOP9rBvaRwi/6y+3LLlV1tm6L5SlW
gSLyDOS8pALjbGqmlSf0sa9Y7Ic3sDro/vHToLIVUVJ+eZ5RC9xEVWRExVRcTkxnmO/ELFRYcpg1
9FRElcRVAVBRTatmrEJrRUzfTfRsocAjtL2iLWsqVoEAIl7PEICqRs2l25kCnFjgEED9ZmtVZbUr
yqNe8NzlGJeGu2zqBm0Mqj/F4KUA57hmU6MLIAzDwVJDSAhoBUd+QKpIgXCKyJD3fJAPJHKBeNFo
r60m9JBg0cMyJRoL4wQyMgQe9lIZnLA3hKTzdGBKxooFJjic04IJLnue55mOQBRx8tTGFMJJ4HJE
RoNSyMgIt6lscvjLTCSF/gJJmh7YnBzRRwukoSNjMMGPVeR48omoqY26jICPvzCpYBQ8MFJ5yVgb
aWjNak0jHlude4wTwUny5NlnFSUWzSgFMSNhRkb/DmeaGR8QRH9Xo4bmUe14qBpmfCAWT5DyrwIp
Z2QjScMRV9O0g6zldJ7gcCx/pC9YWPdMYKjdMwnUslJoHBHff4nqSnQoosfFdqO8ORzWPBpPQDhr
so9lfUifc+VosOJRISFx1GZVbuq41xJxBnrjbox5ruqlqjIMASyLAhQ8eqqg6C1K4T5yRq4fEEvn
++V0zuOv0i1udOsA76GWhNzFQzpNVur1DM3VF2X3wPGx0ZMjkvxy7WlFnjt2YqE5r0gH8thdfBc0
Ls1lDTNGNGdwLNduOXIlEUX4SBAQt6D7+ikVDtynFFvgX67MnP2YxCZoAH6krL0ceAg3qSz95Yll
rMA76nxUmVi2+D/VJvWO3C+lRBxOQ6saLGVfZ6MjpRIV8sYxujfPX+5nggcRl9lyjb0+NMLeU5mH
JDZOSCF94BOrQi26D4LW0qpaoa3M/U6afxptpM5frIcsbXDT4cgjlVBgjNghgRGUBcQguEQCiwWh
SEIhS7jZPVK2hwYGEqElIXF8mUtp4LFkfQ88SpQ4QfR4sjgHhKEuay56JHiRYOxYfRkWNp3C0g43
p6zybRVX1+C4T5Ly6tDR8DW+OgTGMyQGBuwt5vjCzk0VYnh59ZmyWA3xkgUUATweQaJiL9ciHYuM
6zlx646PGlO9YX5Yqcgu8dBttTD0lcPpxKRbXZq1YMgDSnzsiA4upy/LlVgQRK+vJqYVWicemzrK
asSwxDBWHUP3jRq+FGp8yDyKf64cbbohS78fYVU3LmyFPPcckYcgZpqpriO4Z5K7z1xCQDAXcXVa
a7QMztdpzR0HB/Rtm1TNBSmSoL4Ma1JNzxQgeF6mJVVb9Z6W1IDYBu0wDiKkR/oirL1ikrVIIYRN
jZSC/6uCbtWLuAYGg6JklLQJYZ9cAK+2DHcNJg9HXrS9aNuk0jdULMN/FYjGuNgI9oTpwaqMLZU+
vqWyRwojSRLEA9LZ/Co4B8WOUf64fevWznvfw0KR1YPCR3qQ8QotBv1Ia+m3T0zNHqENF8RjV532
O90/X+zeeb9ztr1z+Vr37uXd63/Z+aDd2fyOdh8UkfxycKijaYOQbcvU5V6bK9wMdPAw31Ah24Yg
hwmvTMXEZKJk77N4iSo4pBo+b5cDuBgEUlTR7fCmSGfDcAcmAQlzh7eoLaEjyan8XYyB5dVyOb2N
+HQMZmhw6EEgaKCMPSULlDVlNLBTkkUkJUuHjnMjelBviY1PJSVHq6Y1GnKKwUAqCubd0VMP9Kr0
8mq5Av/KCemqzpKvAkE65QuBNQ6FQGZtbxjwYg4GEzyqIr3YEjPwGJ+++xA8aGu4DqBAUfzKB8gP
sY33gNUz7yAO1gBXsPQ1tYnLK0hjIcDISXeCoOaXg0MXqa1s6HzNcD3Vrr4CJNgWK67H+HtJYeXM
uEC0ptNAg59zGDAebWFrWDqNOfS0nUCZLy8pGqM4N68kFvVOsPjGZEykq8QrbjXD02Oc4gvXpGtf
YQtO0Lu4cwCwvJ+0/pu2j/oDjVE4Rh3P4fHleVbZAWcGiodcJzpiBOjiVFJ67lcIPQdb7cjBaqr7
xFBWA3nRlJmiMOmv0p0P6H+O9z2fqE6l8p2MwWcunNZTWJKNRyYMXuRPaZy35klZrPqHyE1ttRcm
NuVJXzZeYJvD3BIzQLBaiAZBZ09ZjqwlaOB2rSQNOJNPkA3W/uES7LVnQEW+CLDRQxxy4+E26fku
wGNYG+CHASVy7+r17o0P6YH+6CwoPrY/p2flXu+0v+hsvRvcfMlPgOD9NXbzeNYMeF6jvqa+orkq
VhQW8PSGjE9COalpWuwAV1QUx9MBNNfxW2AOc7iaFmuekG3gsDubN7rXL3UvX6Ub4Py8AtzjdxLb
N693r9zAc+A4xm+pEM7Rwd4+PH049hnFzie3g/Qle9Ud8Ntj1Q1mljh3yLnCc4d3OpsfddrvMvJ4
FELYBwgOR4T0Ax4o3HOCYHr0W5cyj2zsvvd99+ZNIq8jnQ2Wjyq9TqDQjYKAAzwFUM0s6gJXrLov
99Ntvap08kWY3w/Cv/6MPdSEfEAjJaqxrUu0RnF2++b5netfSHFW+Fcbxd+azlEsjIpcMabOJLiq
0gn6TL0II/TPZJ0TQIieB+uyJMrPjLavBoeuroGJdN+4NUzWgdaGlOwAsyNgAAMOTgiygquSvgdK
ZPfrW2C+1HvpZz6Qan/DvniSksqmJQEiTb0oZcYalIvR20LQGdi3Qtt33upeuQjjMDaC8phvt/RF
FTIbEz88k0G/kJ9Edd3oQBqrKd07+9rOu+e3/3mZLhDeDxYP8P/P3T+3u3/8lL7f7Gx9QZcM323f
eqv75vndv3yyc+4CPYL7NZ5WzwpJsJTongMnfufe1Uv33/6h95k0y17hm4LiCbS0bcd2eXodbocQ
D8l1MHzVcGx9EWd23K+yVzZetoTc4+EImrWGoYLftsAgkZJUjhEx6X6Cl9zU/1eYZXQ4t+whYvih
DiXhJnlIDg98Gr3LcnuIXa8v4AGL2LEV8fsmHtVQMPRAEKcDaGyqHj8yMabOzE6dVE+MT+KcXRlg
k3mFH2jXWr4N/NkOCjaJPXpqdiqGPcixBzn2gqvpRhYmiHZ69tRJ9dj06OGxAJsjAy5FDjeAEFP4
RCM8AcEmrHJ8F4jKeY9vKpBQZBOpQhv3YOySnbzpXVQLspeHrR4ljwzgO5hcfWb6wYIIe5ai1yAX
UH/8040MhHgTzREjzXOXiCHEfCUEj1l5DD7LWfMC+wx/UXNr4BxN1TN0Wvtelcv5JN8FOiJ0x0QD
bh7T/LtQiZhHasyAODXBmAux8bGcPmpNkbNUao+4t4AuVRDZh3kjMtanyGBZ3FQSCuKAyEc/jMMQ
S9eRzoYFygJEy0HXRdlg/stGk2Ikdhg2ptThhLwESFHuACc+ClAxXwaw2LN4jhhlKMBFMk0CBQY0
HFNEEoqrMIDij2KlHgsBLUcNNQCg4b1IjWuQrnPYrdCaZaLDcZOOF/dVeoTAcY26uSqzDbHoU7Co
3B+lvqzuDAHMaOHHGLTukj4BKnmtmo3xrNCS6Ldx+IFqnh1YoK8n4K/Q3Xwuht0bjNfCsA7GjzHw
mYMddo9PHfEzN7E459JYEH3aW3RbVny3bY4fmdf9BrJiegUqQVzVYV9z4dmK+fn4ikzXHB+TBrvl
Oy1/JDpQEfxwCZ71Ojh2Hb1O1XwgQ8JvI2pY5oBpAqyBM/WIZ7aSx5SoQKkpaA0g11uaUV3xEcUZ
NzQqQPH0yjxu682BE3sFD/D51kuBblU0demRRfwQskRRsludfvQT1E0eKLyg0MaqslYNt449G7z6
f9j78z4njmthHL9/8yo6cnyRzGidBZAZ7sNmTML2YbCT3PFcPRqpNSOjLVpmGE/m92EGg8FAcBwb
G0OC8QY2BuzYsQlgeC8ZNMtfvi/hd5aq7qruakkDODfP/UZxGKm76tR26tQ5p86SK+eNM4c3heVy
tqKYAZjlSgCQyZXsLJJ6UcXxWAm9Iqw6lCdCP6WtvbxdkKCCZUa8qhM+yuirhgLBtcX5i5okakKM
QDEUxEHFDMyapWVeX8yvH5sDWfn2yl+/R/cP9pWbf90jm2r49OSYhAsTPWLPNDQ86nPnBR7siJZ9
mDVp544YEKpnjBs0YZxHzCmEBMak1SkK+TBUCF6rx+YfPbwqpXn498pjCWIMpv3J10vvvqcJYcTh
wHTX7HqzaDd6sPnGwo2nY/VNoDqpBsx23735BXSxBG/0YAZOmwBpbcNn/40EeDjEZl8V75WQgzhB
RlzCMLzRxSqc5ifAJlzFgq52JDzRvOIk6BmXvM9q1fJZ0oV5rMB16k9rCuuRISvutMsluC4fXV0C
n84a6z3xOoGsE1OARmBorjBMwwqLQQrHT7zkNAwgN4kX53np/bvOi1GeOXCJF65OjSoasQsVbLKI
dDCQDzo5Gcgy+vgBj6qlfGaKde0CSCBK4f30kSCfliPsGCPmyo/PaKIi2gk7xWK1ai18JGI6lnxH
l2mDUedlj1CzR60EbCZnRRzjF/WjmFkUQuikQEY7U7oexYHl3ZhKbXZOcxZcuje4YxY+Dm4v1amZ
Wttc9NRrz8jlBpOPoZPdKW4HXwy8r/6nsTZCOwDkI04uHv8QwwCx3nzhNjxkGwArHEfuQIlBcfxe
+5MLq8evP3rwp/bN9xcX7gMX8hPYkmf2bhs5nNlx8KXMyLZ9B/fuSgs+roh+5fDPmO5P69i24p1S
JldrZYDe5tCNl6gp2VXw8kyUquPZkuWF7z8Xa0gdpHldiKYhjgKQyQPToYOopyGKEBlNpjXLHDKi
ReWGetVHbYymN425RVFohaJYY7R/DBgs+jbgFmhWm2Qt2WiVw/hOo3beYaFC3K8M95UatsLYbh8D
13ewFnnCewON/U89pUmSE5UKnKmUPlVyulJivlLuhKXUGXNmLaVMW8pzaZ8RE88AWdfjKSFnHpUp
yT4JMmqatKAZTslqxktaYQWQjCUAquhRXDYszABiuh0AMOdTGV47+ir7aMRv30ChGQeAUsI0UFnU
M9ieUUkbIqmjcCRloIhiUN2GHYk4A+8qN0Jx1U3JLlfrMxn0Ig9We0MhlREjEuOw2QEMs0B4qIqw
e3TN7sIpwyYOpdfu6ZgO9nRsVo/o7o2894xlMa4NFEdWCP6OJsbI5WECywd7OMD4dbaZLg+oegSd
zX9Z3N4b/0wLjibFwwiTdff77PJhfExqY2mXTKWzU9miofQ2fJwdL9n+GrksCJ15rhJ26uygp1x6
gwtqe6tQQEsFsoDQwLQaEohQqzr9jjqd4umt5ZqOcY+sFXeLKxuaZ148Jz0y4jDC8GuFZTkMvyC+
qnpfbgdeim+qTlbODReQndUCNIgpoggN4rsXujhboQgMUNdy4n7DgIO82xxhB+8Y46HAzdfAaRIB
bqh2CyM1hN2bch7nxLgzm41mjMlSHAgHWp8/95zVDxRCEFbqpl4cHwWULtRt21MaHwWUVhfVhet0
yLOozvOeFnXCXdQJ37RPOIuqvRO9h3fi2xqXC/X309m6nYGjEV3Tgmkk8lVoM49nQ+gl1mtivMmQ
2I9HB5MpTYYLcjkRhBPgBRDOtXuehLhjqLt+pfFcGv4fjm2IhLq6nqhjcp1PfHKbMzgUzMNqu6+M
87vCK+OitR61Bc1JvDl09cP+CaMCYsIaM434EbtesUvxcjnerGcrDY40lZlsTdg12C5xu4JbOx/I
e4WNquvgDo6P1zt3kAtovB/0smI348Xa1EC8mauhwnbCbuAhjV+b9WrpqXWPXDzRRaJjH4368lHy
DyV9pTQqQ9WxQfOoXCG4qm4XLUSEA3lZAEiLAqJ7dSBOWxknI0EexMGlhWOxaxeijNGn4Ohy80/d
q2bzwMDhn0H+kxzE7hJ9kv8YTCoC6vF1FP7MTk2sUSmmkDpny+EZI78rRGsKHuItH8argtfk6xNm
OwHtLMNdR6cYflF9dSdrSEUna+ozxEW8rQSc9boJuwaH8qd6z4fWDjBceDvKNF9MTgpOBPfBoPdB
kp4oOu+Q6i2PV44+B3qlLDmlpxWfduWd4vMvimhRAHQCj3uvzEb3jWZYbc9RQsprYjJx6LMmsw26
6CvmAJwnKl/QwTBVzkwijvqjrBIvpTbbR9FVhYkBHvVUEWMaIqvoBizeni2hrWzeGkjs3g58WTJx
xNpz4OCItXz9fvv4uUd3bnKEV9bP1BwwSdxh2hj0k5cPVyrNi8V93+B0ZgND67PENheXZMCS5J06
DpDnrLA7gcAF9A+RqNJnDUQCkH+y2qqXZhCac9JPqvgm3r9aQxdxX2vJwYSKCkrfKGaW88tQRoWo
jomAIrei2gIAXziTSU5mNifyArivK5sTuCqbPDWBPkGB8VYe8ZJr9hM7JLDyfzpK+b8+P9UHvVzh
CCZ6masCh/QTZALoHP9/YHAgtdGJ/z+QHPy3RHJooD/1r/j//4jPWuL/U1STaxy0mIKSfPjj/ZP/
ueegJ+T9j/fPyBCGN8hLDcuHY6iHijx6+KeVm98/uvf+4vy5xePHFhc+o/t1Ln0M/l0XtQ626rVW
3Qrv28nudAezcLrs22G9UCyVrKl+Kzzy4rZoanAoYsl4ie8uLnzuaQ/g7LZnGlRxg/VCqVrNT8CB
aoXbJ75s3z9vbTu4BzML7EDnwBko8XIx+zIzFNBwNY8OR5MWNgRMChbct+PX49Wj2+uwT3LZBvJv
TbvCxXcXmy+2xq1DdsnOAom2RPew615InXqMreDr779+9PBW+8Hny+9cR/v5Y2fapz4lU4RvZAqD
c2z53D55Tqr7o1EQuLLFehSDMwHngd6a7dsP2g8vqxkB4HydVNIBFKudcwF4MgDMdArvT5ETegv5
vw5NnTLbdu/aj6HoQxqWRSeRk4gPxBJWGONQNdLx+ESxOdnCCN3leCO36bX+wSyMslTKjse1qhGM
nH8QIR/ck8GYMAhcwoCGS9BHgF3OxYrV+FQ/Cj6v2rlmI06PofJLh+A/Y+1srRirEVJC7Wp9Ij6V
ivPv0Lp9B3Ye2rP/8IuBFcsCBWgAU6nQut27foMTAKyWWlQSYeC8EGuVhmQ/+UVcsL2NODq8NJrx
8VaxlHd+STCNeKNWnKg2Q+te2HvgwM7daNq65hYLctesuVHYLdsP/Dqze8/hF1/ajlPjnRVlUQFz
q424Z3/FnW8w5LrYWaI9B7wz9yN7X6IMDOXcUQAyLqtK+w1sOIMcLSCm4J+Bw6sXXYeWAcWbVzwZ
7OMwKhkRn8wYD9bjEk12hCgfDrs+jaI6aqVDL8E8R7dNsFbH3QaOUYjeoMOeiQcxvpQPa6UiziVs
tolxspuuQ3vSGSayfJplSa8x2bRGiA/32kI/pShsCtetRGJzinSx5PHMvX4DNJ0lk3a+swDpDphg
MVWeWzFyMi2ERn+17dD+MWv3rsNsCmSFZ0X5ufismNC5SNqahWHOIQLM2nNQBpuZW772dvvB2cX5
G0CbVz7/bOXqWdRlIdkbBvoptAeBF3UIQggg5Od+CCRoeCsDz/vOy9OOrRJ1JTwr52Au4vj2S9zP
II1XNkB33NbCfSlusepu8sAZ1lHT44EbkX0CapLBuEiZI/ZMeIotqYTdlLi9FQYmiNaU7ASReso1
EYiiDigWkpci+NVzAywNBnATiHsNuxIR+nr46l6QsJzJ9wFURh02wRK9dtjkV7N1NrhzZpPFYkB9
xWtOqFk4OkEGj14lHCNTBniWyZYmqm4M6sksMA7itc/rbpC87vilcNuDMzWTq+cceZ/N7lyvIPZe
etuPOWgmd2xe9clDU0cMJkDMHfAk6Dd0ip6fd8P4s+se+udhvAHg+YjhkxaLZxYXTosQ/j/cWjp/
yWKmz1o9dmx1/iEzfU40a47wpyOT2F3DLjkeTqaklwJ7ckG1SIDnnXnPGNzv0AHwq/OL8+8uzl9c
nP89WQ1exO0j4EuPPLGx3IA/8HI0PTDWwb3O2AlYhTilhvrhI2A9yYj09uL8wuLCm46JJ/Klp1Y/
vOnMPPvf+bugY5R7ROBcMnsXq9jTYQe3XGIzKc8PHKKrIc81W3RrPBmbtI/CnsAzQNO8cwnY/NMU
qgnGrvVBvjAF6vDMw6zTKxn4ac6CcT66c2zljW/TDtjhWa2BuT7RheFZ/qvMhmcbdDmmvO6LxWps
Oy70ngM0J8FejPjp4skoOtTVm7ETkljdXBt9B6Ic0fZsXgzKcDJiUMqTnAqNZQqStK5gCrWDv7Qc
jMNIk4ialIjj1hUTzbgmO/h2+z4g7nmtGXWDyhBPuGEG0pvGpA1oeDz0EnzQKyh0ED70ZTd86MsL
8KEvO+BDX16GD335NXzoyz74hAy32oFzSu6VFK2fO8+WvcJ4Tc0A0i1xiEPf0aTBkCbkGWvpvY/a
N9+HbYvOvYL0WkwCF+fv+GViWo0bTB0lRnss1NxGteQj0jFZeb112EQUO+cjcar3uacXZSbBPq8l
NQnraLXcJA5AQ4KSjq7ObuYJTDLSKb+HRsj4xZpzexhTXrjTymzIP2/eiyJ1FGipvA5RY5C69uha
P0SkE50zhBXTxec5R+hTEEE+0sKBOOX6MMiIOklK8AxZSETlIGyWz3yxwFwO0FlZJcaouZq/SSW+
qJkOT1EIGzcuqLxR6nPDVFCQTF9wUiM0PI688SY945JcKRnBFvOGACeUKMY3BpdB7gBUD1IqeoQS
bZCgJRN5dRGuPHIRaeMsBzksoy6LiaxB8mFO2YSAOvZFJJdLjfhi5SgoNzvnGKlrpvUG3EMwPoRA
zCL7AWcHqThG8VGmMIRaw8vi6G3oIAJjz+B6ibhkbAlN7ZPxtA5BXNOWOo3E04aYAS9ctY7mRogi
mI23Sk1h3oxhalXZrE8mgdBCtwI1zAuaQ2qgsBD7gV0TTXm9uKSPhOcfaZ4CpKBI3gbYex8wjt7t
fUqBa4U6iCU4IymUyEAOX047Hdn1kFQ3ewKsIZf62TXFDwz9jBaPLUhWogBHBNqHZ7KVGVX/Q+sA
OwZWwu3BaDqZGutwSrN+bS1EOj4L3+aEYs5/dAe4m/ts/P1RmhmiJNvCjp4fdoGFIx/HcZtK51Hm
CI+LgFJSgegJEsQxV9PCG55fdqsD1LBUzGUpOJWPHGLfoWUxinyJq4CEZWIpjZ5JIKJjx2VVcodr
tMq+nrMkTw9lWfVZSA9Tgm4KFTJmwt07LmHTQxElSYpMOqsgEkAJrIWiaAahAimiYZHcKci55kuj
NOCxPhyLb4Y0NDaaodPS6shO3fBCkmNCth9jOWzfuwu7cmjXjgP79u3av3PXTiMfL1NxIES5fb2d
8otXoppaMFiR5uxwFIX+SOcWOniufHZmcf4TUmOogrlDe4ZnfWRIUbQxWaRbgadDFzHpgf+U1G8p
9GOSTGo7cGViA/j5JyMZ5Fu4NVJBjZi7bqnKURN0PPVw/ijI5T8Qht0DwSV+eDAYjhQqoPgvGejz
UCfyPEWpzUzUWV+eOabKHjrEvWQkETs+TBB54SQJ1+iJGJkhLJ5MtaQA7ZGUja9tFPFZtQ3voOp2
A0i0JGDuaPg5dnzkpR07do2MBJEyWlSCgUe7LNzjUMr5QX/T8NA0YflSRqa66W2kzv1WyDNijjgg
doqkvWrVPtFYH3ZwTbcZXqabNyP1zlo+ce3R/Q9QobPAnuTvBbLbxonrQBjFnp9HE632rQ+eHnV0
lOd8pJOpiR6gHWpn7MoEek9IdXhNTiy+Q0ZAvpDHWQApdTKVSIhkcyx/SIWlo9RVirmNdtj9ztrs
3CtXBg4TvORcXHibF+fRnZtWeOWz+aWvFzwEFJZKjAa2diwW8p7n2A+BSYRCmSJgkUQhRFrTMYPg
Ai6zsI+zDHZO4A+zdNYzs7KBuYj5kuDH+yf37RwUscnu3PR3V7sSoU4GRNDn2PlQKkS6M0W7O1xG
I0xHMTwsdq2jyhoexEsPCjfoV+iSvsjcZEwgmhN9EtVJj5GGEYhE19nzuc86s3/glz3O/icUj+1v
pPRFSbp96+yjuyd/vD/vI7OCPTLgyZPTFzYn4VtFZI7gaF+Y99nfLM7f6WDGIsMwXOysA9A3kaeF
J9pLnfYQs+DONtKFWHcXPa3dIyyBDDvoaewcHoy2eeQFYvD++an2zWPtl6e/TzruD89RJC1zMrVS
awKDAMMfJ3xcQwnz1GdxiYZyXMGEqVw9Xet2CgCELbIZiGoxFfttqwqTtn40xFZIfc6ZFxKmNGPr
/drXTJAG12eMNCeNeeKzODpHXfAfojvDs+KLys75dQBawx5VgPbOGMxOeMLLp7nJaoNie2thv/3q
Kj88dANypp00yMpPFDOnmPGbgIVzlEBu9GtSOWvCERv1c/oZYWRk4jhlh6d8r9zsFKJ/oqwQnD19
9HuUdhuxf9RdhxkUGCJwDD2M47E7/jjT/bS768JSu4sZOFzkgyMKtyYX5T7TMzmrTkmMeItv0Hfd
PtoMhws0HQVyCyYoFIeXA7qLnHGMeSicFFzQSvzrmF3Ji4AmTOiB5pIFjjpCp2HjGHvq1lPugSQA
8nmgLs1MBuCoYte8sA4ATzPboE5DryE9Loh7ZemJ5KlQa4WUq9736vFOhNEKzyqLv14ibKVVHrfr
6/us9SxyrI/wae8a9gqrl69+3z7xqY9H1k55OUxH/abcvvoOdnSN8hzsPAHuwZ7ycMX6YeoMe65H
7tIbxmRtt0KUzeQ9shKibCQYe/jzxYWvuG05yShY0kwhw6TIr2rorq6yrCHInHuk6wagvhRuTqxD
2CT4xos5DhskUAgxjs3IoyN8HvexJ1dFvRlVrQgEYKOFQCDCOpVCHjNYx8qct6XU9sm9HgAkxtPg
8nC86yYmvbapeuQUWlHeFF5rd5+N+9LlY0sXvlo+fSqiMeo6+tdJo61zKT7LYK8J4WxoWw5RDlNy
Krr8+FQlL6yGNyAgmRKYhpGdsGTQJaFrh0cZzmVB2napMHCqZBsNu8nRbkUNfuIj+PTYIatZtrRF
siogoIGUmjqDDrfOq2igrdyKkbRrHfCdhuYe4VSovQqg8hw7y0FnGUPLVFXoTAxZGLDH+tPgkckj
gx4KbWe9Og3by3VCMh0gBvV0pynmpAr3OMpikOpKUVrT3iTLN4FGSv/4uby0UXV4gmI7IiWX1CN7
jHLyYflKCV3G1dIhv/OwdjoFu51I8Qgwfe4xBFAas8+iVUO6UfPieAJCuqeYrsnSTjTPbOlFDfKr
rtx1jryklGVNMSTp5oAksYIXO/TJEsQs4kluQEKxJK5r0BZJyVe2z1lPg85lUWqNp7Ko1cvB7FB5
298DYdnOtJw5F8xx4J0tsxpIYXnuPInmRzt0nkikNbmBOCLuTyLQmgiRMy1ruynDj1kUVph5n4iM
UV0BF4T0RNIgRzlgT+/HFtQ8cINF5Z91l92CAnpKKWuqk4DlQMEuBJ16+HlSESfo8AuoHnwA4sd/
COLHaCGc47xVHcyD1aH/Y+RLb/fw//ilo3kEdbWznK5gMoLrQZYXvVBlzWBbaq7aTUbtpBvovKHn
byjnLecz6omXQGrNiUZxUVSlgi5XBjGnTy4a98hDhGdFV81SbSBLAQ2umaXwir9rZyKEWNyBd6CJ
eNq8gzNHrmPw/ybWoVxHfqGLB4t3ToQTgdc/4IbkGVxxXnJbwBMwZzJnxR08g4fcvHJTzI7MGceR
Wb8ldh5LN7aAG2Ovbl7uMeFm5iqIumoA/CK+pl4yiPnYR2vY7ar3wpnfD8vLHeUY7XBL3qfeaeDQ
FANRByB78poA4nZ0HY/7OujLdH2HlFgN+8jUAcdjOKgPmjdyx244oKKNgJ6kgvvBChBTJ8waIhMM
yhs8Y4ThuTiSRTFiPn2jvmq3Ri551huZKmadOEY9NKQUB4huzILODarZJ31JoQtOSDhlb8063+ec
jYmhnaUNtPD1Qd4+W5+YIu+TfmZDxCOUfHGA0SjPeLRaKZkn07MgDoDUmJeWrQtseyCgbW9UBKUD
vPB4RrsNuow5b2HnVb/7yqYg6c6bgTFDh6A/LNXLKAGyMscEcyoPGisPispea7YAyshEkegDEYce
Z22LNeDV/WlnU+glDOaYhnmKyrWKigAx1hZueau1hQf4O7q9hJ8COX/HXd+KAYFB4iqVMqTja6Sb
QCR/V0BRZcx9xxigvnuloptahZw18/dFQzCnZ2uD4EUTZYBMiX/HlPV3DlH6HTf6O975v3P3JYyZ
CTUMEB6NefgRj0hs4kXwLZwqlAl6nRlTk9KOXzFwUtBYO3CEYYMBm/W1QXZTwWrH3xM3Ei5NKNIB
0Z1bA31NNZiDvcIU+O/Go/zpjmsqnNGsBTLSXABVep3OY3f2HQM1zbaFmW/tNLXCy3/9uv3WqeXT
p8jL+ibxcCJNY8RVqhvVecH2Iz/JwS4Hgaynr2YXFtQ3C078Hf9E/CI7lSV97Q05XvR9XvlsfuWL
cyBhPP6s/GSshjozpqq9TA669eik8SmxGdoB8HQYCRexlV4Lou3ewXitJHviuPCzdms1n75S3Cn2
YBC7bh2G26eroUyG6FAmg4xNJiNYA+Zy/r8T8A5Wo9mqYKDJSqE40fgpwr91if/Wn9q4cVDGf9uY
TCYx/lsKHv0r/ts/4LOW+G8itscHr1NYEKn1x+TIuOfCsfHskQhH+UDz8RPXrd9s27eXosZh6BCg
g29igDfhQCptTuNunLZwKpZMbbD2281Juw7/RlBV4N3rHNWMErPdoIB0bkI1EStNREk7hWHRxu18
vZo7EsUIZBHr363dO3ZZnAnF2nMQC8ggrNFiTcaTa791dunyFTVwWrGWzefrdqPhD5JWt4PDpYkM
kmpamQzqizIwUWpGKW+KKFfI6pyvprNzP1uWOC790OZaPPoJPglBhdDsY7rxr10TxhGX6d+n7NnP
M7EWf/41u/I/thc/NJybpGBIClLAT/GNsh2hwO7asbhGpmtJJedy1N0yi3mXqEPqsBoGx6pXyJQC
47nVMLJKvRD6r/Arjedm4ZndyMGOD8N4InMY4D0SHv2vZ16pjD33HxEsEv6P9DOx5yL/8UrlPyI/
FxhqSiym+Xer2Tg8ycVQ7S76BDIATKxIVqWstTeWfAvFChlFPuWPIi+qYTmZfouWw7emdiXPOdQk
sP6Ir4xYMC6qXM2g4td8ySKgbhgm7bAfB7X0WG4w/LlZp6dzswzD67Slz7UxZViPWcDcVFvuGDoQ
vj4Eo1lsi9rajqiwN5FnYzTsHAWm50eK+w/IAWM97xug7qsf/L79NXDqf4AzxAo/enAmbYXXF+pF
TIyJVAXN/uyjtWJ9Zj1ej7wOb8Vxsr4vEsHrIY5chFGkFs6Iw26B5BK8NH/IhyCHwpJRr/7HtytM
T6Zue3Yrb1bYmNui/5mNvpaIbs5ExzZE0uHetitwULkj4vxS8n3hUaZkCwQ2Cy/2hf0bFg6rS9nD
zu+29XvIK6imEqSklUFpBYPeRS3vNvVtCOP20egTL0IQecI+lp+ojWIlb1PIOFStuBTBrXZEI3iu
ejKr5tMYcCmhe75P4u0qLbi4dYZvo9HkGCZJ2DosWvZwJViGsiCqpg+tukSFUZTGaF0zfZQJhK/i
odKYOi1ujWENl7AbR/Ah7nwvzcYRdabZDbumEWw6INxfrIq1/GTXR+sH/0dp/ZG59CwM5Sci+mIm
UV4OmRZXRlvk5QcirPJh/7gDYyZbLmWIshgZKY7jojLa/3y8lJmPipgYqe6EOW83inU4QYsVkfEk
NBpCYQBthEkPVlgfmp2aC61XTIVojjClVmgs1BszVrRkZvCKIDmCgefpIYpRtLZYFX0OBJVujBbd
bS6Ytx4ZN4fMuRvBy9i5Q+/C33Vj3da2lT3b2EuuG60yrIpNZj5FDM5rYDWdnvv3nDutGixthtVP
hVI48WSrNfxWV6J0hmYIbZCONmMlni6ggea4V1heO3DgAWws+ZVhBYbMckr4TllO/esC38rQ+VeH
vHbanMAKJI0l9VtR78djWUTDBLoqUAlIL/cCyK49M5cmbwtlo7mUVz/E68WJDOlwXdRPB68HCqVu
jZ/hOSm6MGYQRF0iK0utieqbp0OJVuV2xbMvyNLBHUMXziSQkSnyUv0UZ0OxgQdiMY95dlCP00GM
ptfBpF7TAThKoVixlhFfCb6kL119a9xb+IA21bPtSZKRg/QhHIldKGTDw9LKwtuuZm/+xtKlb5cu
fLV4/N7Kwx9Wrr9vhZcufwF/V+6flsLN7aXLN9pfPYCyXCTyTyPdNGwbbX5sJ1M5Rpxx4sM9VhLz
f1Ducn/a0CN9QjOhJgw1ZSzP5Ep2Fo/e4Lzlogi0IxHGwAfblRigb1gU9pMPQeTQhZmBjIqi/nOE
jzA1abmobCa5ngzfDHVuWJJVc35yffGMfCwVWVMaczlGd6b8qcwpEbwIaEsI5yPbwB3JtYfvKB51
5RhEOSPn70+AHjgxndOgPxVyStdF2VJJN8xTkpkpcc4toTDJoE5cxjFPgJSXq7Wcnx5ila3MZEyb
EokLVLO2QBV3IPRo2JB0boAH/4yViFk+4pe29v7ngLV86uTqsSuYO12x229fvrZ855YV3pAajPYP
PsvXFx/Tfe7tlS9urjy4H3/0EJOor954H2q3z17AewVKykLuRsdvE7TbqxcetI99snT52Or851CI
+XvoQMPoAegN+OB21QmVUK1lBEpCZSU1Wd2eKFYrUVSAkwVLnbOEof9c6bWBkJpTbKaSi9IZHqV1
x2x9IbK4UUu1Gna0km0Wp+wo56uEpcOCZLChlKvYzelq/YjaZrQ5Cd8mqyVMIBbSrXFDtSxCnp60
K1FMpjATbdiwN/PUiURIZhoTK+0/85yp69PmQg38L+7lD7+0f9eYac0DZmoYpglTwXpnZ5imBt50
HOkwDlNxLNSw192Ez1jJmEVmUlHOZR+bKZfSGnY9uvNZ+9R7y+9cWTr1Fl1rfUkodRqO4j3xA54n
q8fmHz28Sk/ui0D9eDp/7Mbqh1P91hVMHLTw0dK7X6Fx7lunFhfOo8X6/GerF99afvfsyrWPl955
8DMhe2IwFO5bIHbyLTHKj96hiCnAeQIwODtZCmCJFvCYbznFmx7kghSnYaBfZLrHKpaUYCGqSuXQ
QEgtukkviiQbcKiPE2ujK4yzCmFhLBFtzDSAfIf6KIwJ9S0qwMMg9M4qrh3G6sWqUtXtpqka2j0A
AxMdzzaKOa5dK2VnoHGYiqhbJlpHU1nMZ5qMJUKPC2nCrtgI6OlAa6D6W0KiJIAdQWXzU5TwkaFl
W81qlJGEAeWL7HGFwNjiS4NVLjZEP7S9iRmsoxjgHKthLufAathvRNFGFNGxWcwd4Sqygn5sG64V
XKTvc5HJcz475idMWfy7eHZ9bD3vFAARmYvBGU2JYaa8urdg6pCS1AGQsgTzxiFPG5JKyI3v2hR9
Q5fwl+j5H+jJvZWrf1r+Yh6Jw5/+zJfYfFIBKVj69K+w5Z3TyArT/f2ZxeOfP7r37tK195e/u7l0
dj6iUALqR8+EwN9rMfLOm1Rd/3yjWa3Y0WK5VrLLIFxzCFd4tW3v4V2H9qMh146XDh3atf+wCSEb
Lj4QEjaycH7xGx01Uh1q0x1zlFGxEQV0RChYiw/J4IoYLx+6HC1Xp3BTALpUoy0yf7LzUVnQuANU
KHkbNqPYhly7ER0ne69UouGpZ1emivVqBSeKK1cxoSlsmah9tFaqytCfxiarJZCDuICcMwBThCNZ
fYV0Vq84Wa1RkCLqa7GBaatxxNDkFHXD2JpaqThRqdbtaDWXK7WYEJWAOQzqJ/UJOSAkLPVytR5F
WoKhMbH9qttZ2ftStXqkVWsELZgKr1HLTlegBwQL8UPSwep4lN710ikHCHaw1IyipAB7gB4zCUXo
bn5vDV5PlIm21RoJk4mAPAUC1Q8EqlUo2PVCsTGJUK2wjBp38sTKO3+NpC2H7Cwe/2jx+AUiVmyL
8421wdq5bbvVPvPu8gevb9vjEqINFhnA3lQS9XxOwUTuC3/a4+8z6WuffnPpziUmUNSPDPYh0BxY
62pPtCifHWcsDVgwbzES5rUDzkdbnLK4xZACRQt1+7e8oYOKZnPAehPtI9iAkdSTTXp5t5/RLDGu
DuIKfPT3XKnSgNmpclyNqKAbDrU1VyxWqF92dKKaLcHRXrJzzSrxUtVms9T9eHfIhd2crOajwJXj
SV9f66ZwFj54T5Sy47aI7upHemInMeczMZJHOm4mDYNgCxHgNW+bAdw2uE0Yyi9tu7atBBNJMiNG
yFk59hZmTtXlRI7v2RnBJVAFuQ14TeIcECcUzoFFPALtZ7F944qFStmJCaTLrhyHaL3ZwwOGoBTJ
QSgiVqezdTinpoolqIzkBwU8AcdHiU3rywsrB9wTnVMm9DEo2WDMEsbaBGG/3WzOGAR4VeBqn7gu
JKkzV9v3/4pUC03WP8HESsc/jC//9ezq9T+CuC8p1wU2b0e/f5HM6eTiwsf878pfPlw5971Czrgz
HVfb7a8YZQU7bRCzBljMivRC8BoAAxZJcAEEUZFwtBb0bc0njFsdORcRoR++45wTDkl617IrOcHF
eKleMCQkmnZ9AoWafLHFZ36RZDGQSmKDTwQHOCR8PhTrVUxwV6jns1jFsKdw+g7FHDPZtJLNeAN6
R6weu/Loh9+vzp9o3/tO1SdITZaqtigBq1YaTuL9rmNmi5awwuYVG2NXp0yuMPFY0bFYMuiBMAGb
PhmlqBKqC4ZOaHJVoEFV4KZkuVy92mhMZot1vRzQqumoLEykrYinklbGLleBAFYLBZjgPHJJR7L1
aqtCJI7eNaL4QhTQ66KxJp51rYlJOGmbZt4g5Jtoop56GeQEpoBrxcMw1wKRpxxtHGmVSjSZQwOe
YaHD0XgVCGy0ls0dsZs6YU51xF9EXHcte8FZXkvLXcHHIK+YA0/R+ZIeHCV4VNtqL+D30OBg/2Dn
nacOIBwSAITMhXpJketCARxZ8xhF7Rh1CwerglvDuNV7RkUdblob11BFHWAom59CXSWe2HyfSHLG
qAJMXql443yKUa4PHqUBNg52NDRrAD+nxZ3tNO5nrI0xr5F+2kollq+97QaJxmMUzsDTS6cfrnxx
7sf7J+Wr2zKE0OmlM5faD04QSBG97nEJkBKer8+fEjqIQnU6JlmfLtQUREXEFIaEystzGplqCGw1
FVdMTrkKq7ZRi2DXAaOM8oKvEmk9+GkAN+6rUqyAKIuuD5WpYjOIh9dq0dlZxJgzupzUlclTtrS7
vD0fpp5FjGsU6kkPV3HJpbw2OLw7PrihOAhMbuZ51kQrO4juveihRu0cCym+ruIf2fpEQ3PrTXsN
qlzjKTR9wfL65OKT0aL0dld8WUJEeMm2yFzZ322GhTU8dih4J5lyHlH8Ar1d1cmmp4Y9U4NrrbTu
NTDp1jzOaU/NislfW3NeuxgHE0Qn/LXZ4MhFNc+FqXZXOqx8129Lh9UfzNUPE2vPMoN0Ek8o17ss
1abW5OUIfSoDn1z8SRz/xKez/99AciDR7/r/bRz8t0RyYONA6l/+f/+Iz1r8//iCUnG9+6ujplu+
dXX5rZNC2MWr9G+scLJ9/isML/jyPgsEYRBU2p9cswYstRqKHRcXlq/fbx8/F1kXtUZK1Sbs4DDi
Z8RKWzqxtbRPGD3HrdTg4NCgFbe2826xkpuT/Sn47VSihAbFnO2AT8ViAwTACz4qwwM24nt2KuCH
YjH8s8nTSn8shn8G1cb+z56danvLpz+HWbEObdtnbRx8FubvzdWLby0ufOnES1pcOLW48CbP68pf
vweeCKYD5+zAAZg0DBHwuXqhu/r+X5ZufqR6JgIRokQC8jeGTfQ7KXpcE1vjNRiF4s5IzopIUojV
gmkATjGccH3mg1IiZyjgVSYTiUQkKKAnpeI4WmzhH2APK9XfZtPWroFEat26kR2H9hw8nNm555DC
2XUHLh0pcyDlVTLlnGsAp3lKTthNu4WOiUjxFBMRd7yxeqsSHg0RHLooPYQ+4qFZzMewb0fmpZFd
h+bS2q8Q+w2O9VmU6W+YwyxKS5hqEwg3UHbUpWKUMjtby5THwxiJJANNoS42TZYt0pCFTF2K0kGC
6jtnPXGhbAo2HuOoE4CuXssjFTadeVgaC2YE3mUAh5t2uMGhGllr67Ef9plEcUc2DFtOYgpnLI3R
ECxQaEwzCKLyDpd0NNPIFtwa+hjLdtliuOiwAb+q9ZkM5ugSVmo8h+VxtLyWKXblM5j8TcnNwj/l
GXU34RbBHUVhxq6hqcOJ69YvkNAcf5s213tir81fF95Z4QMj8PIDYemjm0oAG/Cfu3dYj364uPLx
uxjO+qO7jx7+SRsxmTAkBjb1EffgdPo5KxHbOOhgKFtT0cVAppEDScoTvYymaGKcLJ/6rIkcxmVw
g5e9NpGTlmEdrJrEAuYyEzkokTLYRyRlmSbbZBeAXnjI/Hi2MbkOAzNH7VbVqhVrdiELBCKXt0Kz
3OO50Lp1L+7adnA4NCt6Pbc7tG73Doy2ugseis5DsR0H9u/I7N4Bz0S3sCr0anTUCv1cVAhxeLIk
jNAaG3veak7aFeglrFjmhb3bdo8Ms8QV/XW5Efo5NhvC70fFd36HQhfehrRKdmP41fwRoFO51ni2
Wa3Hpug2QoD4dXrDSw17d3L3DvfBwWwdtqldOmQXDgIp2MWSi/N+X/bo7h0H0T5pXxHvFDHehwKt
greUu47W7HqRLqZLL+87QKEqGm6hnXzBAaVKxVyxqTa+rTSdnWkcrNuHq63cpNbLw2Rgla0D1Bdb
E/bB7ITtwtyd3G9PjxRfsw/a9RyUGO5PKO+gz57XA+rrF2HRDtFFNhYZTg7tU14essk6SlZMeSv+
CoQs5+2g2mjxqJ3fvWMHIuRh8sEaHnBe7yFxEjWwCONALteqwWk6I+EkDYD2AnE6LFVasuBmtTuH
RuzmSygPA1haocOwBv6ujbSA+E1V64fwHmu4P6UsvV0viMUZmYSZzu+zy+rCH7YrLZA2J5xuDPP+
ie5sNdDVI1s8AgQxVihlJxrDGJ64kY7Hyzn6HbPLudiEWLGdomTFnhalm2yTGllnsw3jL7a9vC2z
b9svDhwa/nn4VWQvojKtS2rrvyet31nZ6SNW9IX1ofXWehnHOG7NzrLx789Tfdm+UCwUeZ7lYys7
mhybm1tv/e53lg1nGjArSLN2/frwoW2Z1OAwUVi5Ed22YWtNgJQwqG5Et9aG4bBEzh3Vcg3OjwPj
GG35RQ7PjyALxYCtm9r9pLv2P8W+Cf18dlb2aPT/wCBDvW8bLLD/pX3betqbHbEDIY00ETl22vmW
k4rAfT9iTyBBsPM7gBTuQKsl553YYu4b2oaDyZS7D//zpUquWi4XmzvR7gN2t8D7nXSPH2OLBKCp
FfaSjTl3d8NDsiTFhnXs5V86/EJ0EyEcLNE6+6idswjLcDad9eLptKIYqMgh9nElzxisWaU60Squ
k1b9eHir5sIBmcP4PlwAakyiikicQX0WHhXDierGwUF5VObqdhbPSuBcGIGIhynm+aSUrAMyC+K8
hINMxI0PiPnJlxdZrKUcqg0iDKhEo/f5YqFQzIHAO+OUqFTrZef9VNGezsg7fdmuDDrbKJZ97zaJ
vlabecXumYvbtu8ZaumYQXAYQ4rfvY64JnTiSKuzgdoh/iY1s95gok5BjHoJUlNIhjHHVXt52949
OzMjew8czsDfQ7uEX52oo/pkeKNChlQpbc/OxfnbK2e+bn91funCG+2bIALeW3r3K/6yePw8XYS+
K0zSMBzMNxinCzmtv/GtKciCi8cuJ4dE7WPz2FPr0b1P259ciJBwePYNTDeKEWM/W5w/vzj/4eL8
u4vzr3NgZTFUBx+sLcD3wDDdB1ut1EDH0Ry/SjYpX7Rv/W31DYB/20pBj1ID1u7tyEwu3369fekv
vXZEIpl0AggrWIZXVDZZT4eEQr8CDKTN5kKwkZHyhTrNfCH06M65pZsfL85/sbjwF1qDD6nvKDJi
FF3R+JzbHxep3R7V7GzOLrSoR3a2QfevEtPxjrae77UXq5c+Xnr/j+27n6Gfm9PSnIxkRt47iGwk
rSGnBNOBggu0gyGEqy08+mMJpTV6LaQCVdDRNJuVGZQ9ivkQqfkkmjtCElUx5gnRRqGisbV+VoCB
MxO9mN77CK2ib77fvnzdyV3gLjR+gN9Apz7Yl2x1j8w/9IrBVPL2URCMPH2acyoX6rYNjWEURI7l
jt+xMP6F4nVU2qFhNAmc235NG3UEdZJkII2lxHKq3TClj3Fa6jXIOS4v6XKU6SG/LtLRzGodmrNI
j0OCFv6HU8QR+ghF3fBLKIadBqnrE7l9MIb4ox8uozl7wIZy+vkMCGdvoIkEkozblDLhnNirqGi6
xrGm0Bft2KMffm/Bvi1ut9oPT0AvlHB3xcYRRdjEnyxqhuJ6Ngh8MxqiWZsYBwTbYg3EEj1MWmAf
58/ijHz3jRzn64xM0N9bGCgeNw60uF60uH5sDulO3HJH4wzGMy94fks1OY4LM2BkiJc7eODQYcCV
sLP2UdUxzKNhd6pu37Xz0IEdv+xS29Fxaye90Ivs2T9yeNv+HbtGUI/TJ3emErR8zdE68bOWANve
8uY2xrM5sgaNPAGMUnXiyQAIO2k/CAXz6TDUdyLuHI6wv3Tn1OL8Q84+sPA2+xzhoXr8HSj44/1T
uAfn/7C4cHZx/itTvP7T7qLiBQByfeZl3bdtz35eUS3prDvWI3SF0GdlBD5BkWJhBiFm8KZyAljD
mbBspEsGZ1RkMTzSYXVKv40fLa6Z20T3lLn63Q7V5Fi4XWbAlwVXv+XxhQuTkA2Off6+U5jZHrPv
eqKgweGB8y2DpIQNMV37AuKZ9nmihnqDfpq6Xs91nyr3Kl72zBgHxTNhADrAhV+bLyjWKXKr06IS
2M53YZcvZcaLFe9AXFU0GQm4Ka5EVGj/khs8mxm0YSBOmyFSu6GCuETKN0P8ad3X06us5os+O9dq
oozaJyD3Wd6sADJauLzEdy7lHdW1h+70KNXZrVI21jzKpn34g7Qamt8pyj4ZEToIvjpev5i3JoQB
F1+cwYiP+3ZYow4DNsb3K+lZ54Cbc69X0roFjpJtAzvNSlbFNVCbv569KvW43LO+JRR1osL9Ec2M
nL4asgCFyCws7UyGoYTLPIfSCs9uKCl5fCgnv5pazB4VbgvkQ5lKhAyFUKB1jdTTqqEoUOhwP7Cf
mswbMaU4CoHkC0vvGKWbYSWH+jQR2QyKDOOiKBsjBNt28MVQtkrhNKJiKrweqE6x2lSt02v2x4C1
b7IiRXU41QriTc50tFAqTkyaPF6dcj16yLod6MXv1indsz+vO/4ePGu1Cmt03XXqOW4MyBRjuSG8
wDeVFI4GqL7qOFjpkABycavRaQ5Fwd+27PpMEMQ5NZy+wmAJa7iV6zdJtr/16O6Z9ulzdPeDTBI6
w4mQscKDDgSZU39qX/ozX8liWc7ye+ts+8R1eL46//BnLv0TJnwGfrdD/PUA1teFFch0Eg8RbKTb
6YTuwVoXPwH8jdtmpBt7plo1ar1Tx6c1rh+3ZDLTw6ntCV3d06EtYRuObaVZw8GNb6NKY1p1zL5L
ZlRS+lQMezwBOXJl1Ov5TnbZuHu2e02rDMauvpBB3A//0LDRDdCqx0ysT1TQ4XiYEKjrvf+WJQNv
PPtc7Zw7evcGXwaB13RCmer4q1psA/ygCigtpUx9v6t6mLSjBPGUwdvrtJxS/ZVznkMB57unjDrb
obQmV3tKNsuto5lGFc20sTeAntFGfSrqsDwhb+f5vp7LOgYkTnFpR+KtJrP+pdmiwH07p81lQ0YM
kRPrrgJZDGSnbKF2Y02azhiC3Jshp05PThgyFfP2CFUs3jQnBv2Srn5beFvRDDm5wnrmCeHFrINg
c7sjnvaxoWEfzrihBxU1vDtrjMR4IaHpNIQFgJxHcX/hL60apOAjhRb4gcpQpPCsqxb2/d+Tos2d
ybTlIlVEmmGjWQRHnHUMjKywsCkiHUL7rVMr10+h69L8Hyn2k6K5mz/rMVWC9Vn57sTi/KnFhTPU
+mkBe/4G226vfPFw6d1vaemu4O3Azc/af3hTTBhbp7BRRy82MsoBh+lgAgxa4FGATQtmX6HGDOYr
UEuzYKHVQXMVNjnxGa+oh6AykA2yka2ytk5iAWOLwoxFQo8q9b1U2im+ddhCsxI/vc7mX22RyTTB
DDsV4nELmLOI9Rz+8dWiuRMIZ5qDPhWuX07vsPXlx0gCnJfT2Xol4J1DEuRVzKOHf1q5+b2bX1jX
zt9yLHkwMeUsz/7cvu1k260MAh8tzt9hpHS8KFWqEtAfM4mQH09wSGN0PIOKOGDkuKvYIAk21er8
7wMGDXuO9iup2c852UWtMBtIPrpzU+zhWRezcPxxsfG5CSAOjIHwitTJ5qV6dO+CV3k/f3np5kds
L4UMr7IAj+7Ak7cNKnzDxAl6pPDON9yMC//umFA6PDdGp6AUP4oP2pPxfz3zfY/B7/XA5/nZZ20M
2nbsmTlXet2Vf9RbMDKRXERjbsYiWrhlEyPZMxPZGwOJU9hEm6gMkXTUHxfYjCCtHnAGgKMhjsyT
a9J1JtUJyYFLxmnMo/qSTboUThIzycNYnS4M3d2p0haNjkQc5qBa+6fgDXqZumqtw8yJ5XriqWMC
JSlM1wms2/88/FUgpopOrhFXRa2fHlvbJ8/1jLB5u2RLaxzDdJvsTLqZW4gcaEr/hFU/cIvymlg7
5tyb95/CpEBgDF/ENzx39jRAn7GB6abdj1RPhlhPc4N2hyWicPQOTjnKig04UDR+mhMAuA/U8Kam
u2KMKR733jMJ3VG93ATxXT8bOVoQpoeu1hseJZhc79FOS/kzZyndk8ks/KpvTRuO+dqexFrFBKLb
nkOFyTi5hkl0Re6WYtSiJZgI8+xLfNPFSYDEJbEVjI4BLvuDGovqEbUsPSIjQ7VgoyQ5HtK/Qpu1
cCiZ2hhLwP+SITaKh1l3FSpjEWWrxgYjHBeXOuZKcGyujnvMaYlvZ0NKxtyClwdsuKxN8DWtnweb
KvSS0EncDlM+94IhFDGFHA4HhJDvJeOT8wPjWYpJRZjqhVbQcA23WMY0C7oC7bnnGmbNEyME3ePA
X5M2iyPFpCWieIoI+TKU7uQ24qnjJLummQZkDi1d/mL5o7srX5zzqpXEhRpNFPuFyMgL3ss79b5M
Ke487VPMQL1VtUs5pbLy3LWc841GvTnT6+v3bj4Pbl6HUo1UmzXPc7724lej8tcYn8I13jQJ72Rl
j2bcu0CqB488lXCXqtOp3B+KDuKKpBLefnoAy5868NExRRWpac4AMw0e1cLlmNAmtq0+0UJL6oP4
qx5m0kguFsOhtbshunwYppPAoNYZPBcJdgOBN4dDIJKEKG9vCwMpq5fjUJSqcPlwCOkxbHx8lBXd
DIMAhJ52ACGb417CMQ1nFfvPMxy0nfDCYqtnmeXMAxPOLPOLaJRVndEJdInCUCjD5EAkYtwMDwVV
Y+OAkFtSmtcEVVC2jFPF3ToBlbSt4lSTWyagknd/+EeVDByWoANOU4GN0C1zLwUr1ajkyoMXFM9e
eCssfkVxyZ8pfH2IuWmV02nU/MgAoJQTtmZCBnotogTUBIXFn66iAX/FSCEApyZhqttoPtvMWsNG
PkM9JwkEYrMpBAM+j+Vb5RrsGwCHJyLgA8Bq5IpF5hb7RB6W4VRHM5zOihM6CrbsObjVYw3Ti6aW
SE2r8lj6Zn20hdAwzGMH+vLozrGVz65Jhdyhbfse3T21fAvTDXMHumjjYJWGPXeUDkOH02swwULe
L/TfV658ZDlKwJDgcfVjfEzjrIg1H6UTZozpcxihXBVquR6hcLjlv3/whcWSO1bza43l3Flo3zO6
3r2UWz82N2bho2J+/Vh6SzI1B7+a8CUxZ/FNDyMFpq4aXe8wj2ge6177wBtVTUUvYeLphVhceAbz
bj26e3fp3a/oBZ+Z8DyOv5TDER6JETiBJJztI4izLlRiehOvq4r8UG2v9ti5lRqm185PvRRTZi4i
TLi095IQcwmzEZBLd7lUkEmRxqVwUe2Rp/9AXEXX4ZvnWg3oKb/Db/o790ptmDKpYKmKeKJewXmx
htKoB4pVjDvdLgy5pIZAysUhv/UgUSQQDZiMG+8FxYIHDGL9rHgfpC10NRymVuEYURuVGsQ1telX
sHVqUx5Z6k3a447WqG3q1Lg4JJXjStFBra1pn8QtjOj/leu9+6ecy0yjU1i+OvGThYDpHP8Fk70P
ifgvA8mBgf5/SyQHB5L9/4r/8o/4rCX+y+rp19sfz8vIp6eBPRIJ05nqLHy2uEDhSkQMyvtWmEKY
fEkBYfCScemvX6z85d7iAtD4m3j9e/0+RkkhXonpv3sfydpia4PVqE9hxBbMwPv20vUvli7cXL70
8cpnF6BicrB96uSje58Cp7V47CxZPigHSAL4gcVj5xwTBX8R7nd8+fWrS388B6cLlT67/N3F5e8+
EIRk4TQPkQPp/3j/5Mv7Vi/dW7r71oEXXoAeUOzqL2k6PkGA5xfab34IZw9b2ltsaMgZPeDpr+xx
iyXU5Xfurf7pI9Hq/G2HtaN4FeRCtHBDunKcwimi/FxKjOwbS5fuLM6fW3lwf3H+4Y/3zxRKdKc6
f235ze+WTpxZ/vDbpbfO0b0LDtofN0aJDWOMBiO+ogrvHxIZ5lfbDu0fzLywZ+8ukz3jyGGM/s+3
vqiKBb5+sAwUHmsl11IribX27Ny7K9N7g8U8DERt1anfW9NqfWr/4KFdu3ftz+zbduiXuw51q12r
2xN2JSM4cqk7dkLhcVyxxoR6W0MiRYk9BzvGkjFqfdHMxhNRm4xKKugaUWlUYTBwhFM5VIg3sjPW
LHRgzulbscF5Ah1xK+zPRrd86duVh38gK4+biwtfAd6atgxsRiI2t2X45Aurx/6ycvUsbZQz7VOf
tG99IJ3Uexs06vZN6Zf0G3Py+nJcKvBCQNcsG4wLJGDP1Pkj7XiVziTgATAUv1woWhFoEfdhDP/B
uYQ6UDxTxt/WVmtzwi82+trFj5tnT7aDaotxX349+Skgl3+ELPwTfaJRTMoCPRhIbB6K+CXBZrZI
odelljxv50BqCQvleZ8lrnKA8QRxLGd7ZEmZ12+0VOEMfJSwDmFy9juR6Q/nIzTK6DLGufMqPjNY
T9Y+p4lsw02FGk0aE9eFDmcbR6TtFnaE28CaqKQQxNLOp53nZkcmb9JH/HS6ItDWzJAGEm/K0Hco
M1UOw/yiwoajCuXrtNU8kaaEllXyzb/adnjHizsP7B6z9DMbk0TBlnL8n1GVQcAx9BXlQwm+j5aM
o3ZDZgSvQHW91kW31+kTRj91+gbdH6GrjzEHjJXECLPtB2fRughOdSWSLEqKnPaGTtKX96EspnbK
7+pN26tRsu1aOJmIrIGePK2rWwOcSi7UY0mlxRoGh6gWCuaqTsxIJwgHFslUKzk7bEYiJNyAYw7d
TgLDtTj/DrEpt1TPbA2Rjs0zbV7+61tLf77MQR+IvXt75eE75BZNBB1TGbVv/Q2DC5y9EFGjjQgl
I3lEiHj31WkRuVMhhUKbSz4QzhoBF0u8B52kEuszu/a/LBAPT+NSsVyUgUehOl+H0LE+cvjAwcy+
PfspcvcgX4gkRWZ34P5zdqZM5mJaTTivDx1+6WBm96FtO3bJ2qLyoNDislVLFt34m2FkmeTmZd20
ngzRiZ5GW7gLi6C7XPoOGEFJsFnOsdr9VjPipVe76E/RqyIWoMUQnDx3EYvjCDBXu3RxYfXCH1Vc
EfPBqVutYXdaQvJhxq5Vc5MwiwmXWsjyW9XQfnW7nMF0HsPu+yjiinpayzJ63kjaEApFDRn6PH9j
FXFd1ys49HZY/I2Y5iQkYadlx1zFNulClF4NDbrZQnWuwmUyvQF0NfrokkcON7D87eu8Ua8Z6d6P
90+17323+u73KHmIuJ1/JanilCMsUYQ4YNlR9IvBN84CbQ0lfrx/Wg+RIfes5kvqdpziK8KK6KlK
vVPQn+g4B4OPNQeD//NzMGiYA7FNUhELBE+UUY/fcyRQra964Iv3PgKKmmaZ19kVCjXT0VuiIRUQ
Zj95kYgeKDyw/A1t59Ezueugq+LE6GRVxTctVZGlXoa0rpB1iPtYT6osT1SCoyrae7EvoWPUbGKS
iunBBRBgsUHo5I+H4uujL3ewNrQNw6J55S7eWUXVTxCEGmJIbqFEw4k5F/62dPkKkBKWWBbnP1HV
D5hXW6hMycHiwYmlz69Inw0Q3B/dPeloIdrnvlFVAqsXzrSvnWmfv+1gQhhPyKhc24i1RTmungOc
dbaXPnoDxlRYZ9+qZQhCSA7VI4rxEZ/2qkCQPlsHDpnEOZgEfMOyH3YJODiMAXXyBEZgok24cuwE
bwRmBWhz55oapsqHZIXpPSjqNsYFzGTzGH1CFkL/CZ4dWRenR8RQKxb01cbuY4gegxALj43w3Tk0
GS5KJllcsLk4268ZMBpJSHe9AvSj1bQ5rU3Clw0at9x0gS6sPUqPPsujxTB4Q/ptqKa9NlTOhjHZ
UskPAGnh5B7B+sZS3Syn5EezoBIIWxC3lWlxwzc8q67nnIO+qL98A6MWPXp4a+nmx2lPxJWzzg0n
BTHTIi/T7r22uLCw/NFdzKmLcZtdHahgFoABfvPD5Vvv4ZY1az1F+OYf78+ve0JkkUuvbQwNH3BH
YCQpV/PxRLgF55d8pBxieIDjY+SH3YMo6nRPbjC33LAVeM57EFQZbaAwyOcnazxJcfsBRV5y4y/B
Kb04D/9d11gBRZcbKBEap8y3h7ysjcPWyNEmu47Wt/uewmiTT3e0JkZOY0AQE7eqOKCeKiiuIwXW
CVPIc2wkPIyQM8xZF+ocDEtRzis8uVf7o59x+sU7mjTohvOS3Xqc1jECk77bl28fA97T8fBSOTrB
Nxouw/26nQ5ihk/EwE6GtGQmBdrBaXfTxtWRhAzmeKgzA+lQ5iKJwEHIyOtmJ5H5NohHi6JBjXJ7
q8cyxw8uQqumsYC09D0pVmhSnipXKAbZkTPUuu3jCt1hmllCWYZ1buhlRaUjEiNbwlIyVC0UqI53
SYWmgNfbormGH1H4QapGuRJyvXAMPiWa7yR2b1/GMbY1Ro1vWPK7VlI+jGGIjwzICxNOoFH8dNYF
OEdznXS4fs2Sjscm/R/PG9T/19X9P+4DeDFpZ0toVv6T3Wt3vv8fGurfmJL5Xwb6h+j+PzGU+Nf9
/z/is5b7fzzLHpzBf7//Grjo9oPP9YQv21rNaqVarrYa1ohdKkRfBMRCgrOLDNwi69onricTqx+e
WL50CyW+d79q37njKOeXPrm8fOVTzGLP8QWu3126cNP5CW0tvXdNKJdPXG9//enSzW/RM/wXIwf2
77UwLMH191fP/sW9xwAykYzJ5NILwH7/rf3R5ZW3frDiwPk/IDH6j+TYYHHLTlY6x5IJ+Of2zU+W
b5yxREK3GF2ys3Xn6sVP2r+/B42kYpYbcRCNPx+eWP3wFLWL6X3ZD876zz0HrR2Hdlh8Mc8toqY3
NlGt5uMxzB9vyaiNN4gtIbVPFbNrn2ufv9B+8B601Q8Dwgyz75Fcco0GobWDdgKXPiQVhJ47BoGi
LzcPcfn030B2x/aF+3EcjthsHVEcRODVD95ZvfQRNDcQEzk1ztMifxWnKM+U4XbhrhhDuB/jIR37
GPgia2TvQeRS2w8vL998hxTZag5digmNHV49dmwVjRZOtu9/3z71HS8tNDcYE9Nj/Wbbvr0wlTL2
HHz1ub7Q5I1nYTkefN4+cdwNRCHXkHUO2MrJc2SR8inNwBkeCjSHKVV37LJc3/T2J6fbZy+4ayPC
Rrl5Uk0pFJ32HO91fz5EC/FPLAUuGiC224rQFB0/BVOxevGtR/feR7sOCXXp95/izIY9GfCkoR4e
pptiri/98o3v2m+dgp3I/bOyJZQPZ0QMYVoSgdKU3UjdHYwTOF+E3yvXPl565wGA3xzTQvNywNvV
Y/dXHt6wwluHNw0+i1i6JbV7O4M//wkKJHStH/dgYdxBbIoSftzBx6V3v11+6+Q6K5lABGdUhUW7
QWmQfglcieXOl5blxQpjwoGIlYReyOAnf6OkzMdpbCIeqru3AVnuwOLDzp7/FEqzur9flZcWF76V
u/ANwhWA96aAJxYQ2XwWqygRtHmnrc7fIgJ2QaoC8Xmn1E0Tpep45zROdTsgoVNxopLtkt5JNegp
1KtldLhA2iyeb6vM/FNngHpx17a9uw5lWEfRi9UNMzWsRyHvBhRaDxw8vOfA/m17Mwf3vrR7z/4R
J9iUGho1jZl86Sde41XrE7FatTaweXBzTDwV7lHeAKpYb6qYlR5uFL+hHHOfKF8RxJwQwkj+UXsb
dlIBjNINISzNmJrmSlUj+KYl0kESELIhuXRgqw2+EPTBCL4gfAxhgJqcFe7baWt2juxqGk1k/eF3
Qk4D+eRq04B5ZPVZkM7/IPA5IMaCroV9+gzDOBXvlkazi28Lei+z6oOTkbFrregp/OvtrBMZm02z
gtZUXrEwojbsprhNdT3eZ3VvOg7upRSUMWyUuGmUgz2Dt7lHKNik4i1IG6M5OYNv7ewRz8u6XcsW
6xmcR+gQzAu8Vx37eN5FBlfHfFwDkSvWc61iM4O45Q9SxgDyxexEpdooUsTHA79UPD9DE9VSHu3d
FLBzzpyTshMNgjJN9ON30sD1kXsQRZuWF+n9qczGoU26AYPZdMtjtiW1K6ym0TZR4zWF6kzYTTSG
Cuv2Wq6NVWf7Ko9t1WtW1B1CxHijvEajqiCVujs8MaekOpHxhEDCRi9/JWmZ33YvjqcLOzh8tXTl
HlvZiLwZzCigNuw23qQCrzh/TTFuvcX5aFS2AzXvIgODiDvE57jwCZbLQLmmlNmHuSjRGSEDCdKk
AiNSK+YRtZHjgbLoEYcD4k6HdPNHxAVRnKIbTBSbXhVUd/u9XFmaMdCqF7il+KwAPBcXBUICFx7P
NA7N0nDqQjIjhIDao+VfbjpvmjtDZ6fz/pap9rBcA5hj8a1TN5628VuuZGcrrRoSXOAIhDxGlyYN
PcWej+hSOAX4IegtpuOewrw8znM3uEKx43bw0wgBy8G9aXYNna7WS+SnTl8yFZIf3N/wK4NJujWz
1NyRoFwJ0+T478qfHYMcYIFewhy4V3JUw7B8NDIZUKAQmp3GHFHGXnRbWvw4DAHfj9AKaDcPilUh
MwEhycPlyarQJIg7qgOWxVW1PKYF77NEXnDRYGTOF4jDsJaMbtgy5w+h+MjAFYSd+MiZWg44kwJw
UJT/aTCW4GQHIrmH+wrVzwYMBJoWJFChiwOrQYioqrKU/1bSkafh1aMfLrZPf+UXr1ztCklYkpyy
j3PDuAm6J1FxEqhQWpoa5+KjLCraHNHtgTfTytZhba68O0p0jBXhbPOnMHbORut+f+BkMFEsu52X
ZKO2cem9T9l3hGLU3WpfvrZ8R9qjS6cy7dZi4jVsE8W0GP7TKWUI/H0OcTo28ZoWui1wQ9JxhCYK
CntBBt7hidfwLmaj9Zy1aWggYbD11vczFDeWEDPr7mhcJehhela2OJ5t2CSGAYi5x93fPL3ALUvc
FaojF1nl1FIun6ULX/U/uvcdmmzNX3SbJJYcFw/kSTsf7nXKkeuNYt3oc2y0H+mzjtgzw945xbgP
KInZHkdwXGScljz5Y2MfRvvTY2sip1TdvwLG2ccWDNPPIJ5wBfojlpEa8JynYM7phvIhzTwxcEIF
Iz7j2SNrWACZakeecY3MczFgEhj7H28NxnENsBejqcdYAkNsU+MScMcDFmH88RZB0khJZN0L0UKT
ogt1yU/VKf6yPBsNT/O+EMzqKSMVdiIRlUq514/NPctRVbF//ncRy3OK6B7Ys3htLMYamQPE4u3t
jcict1FuawzPhkRZkO/Et9F0KjE25/UR954IisE6HCykKsAsQBzCyy98B9uz+49jTX8vtL5x6wWZ
RQe++xS6IMpIlT672C0du8YJmxxdo1+dH3d0+fIgDjymnHB74g3GM+t+dD9JppseM9ysLbMNVaNF
I8ceB0pYzHmolyROfZaTQaqPJAolPlE4xBkFAgEFxVeVoJMdQDt5lHqBbky6BA2kAsGzGmXNPaeM
jmiK3KBtBL882LlLvjSMkbcB92LMDWuDiUA4071I3OWGRiIxj1bQJzw7RQKMnHpxiKse6XONhALT
iik9o5Ri9E0XhI50achH/7EFQNR6q9ZMz+IEzIWld1FEF7J8lgpaA8qpS2TxA77UA6oRdK2H9PTz
z1aunnXZ32oJKDgdR2aDmVahUDzK4iVBx2Un8N54ijlci2FaSnSepnp6AQzk1jmJG8LoMNtiVhCQ
IWCNmguEAfk9GvHTi9THy0LJ78TNoLtEFsUF5wHOWZygJYjwdozG6O2YEVFwgXB1BKakZcOGcDj6
WhqtiMZR9erbTW49fVqfsegK05vbzwofpGBe6PXd/uTrpXff4wG2P/y2/dYp9F84iHmkMTo6OY5/
7pkUr5axwSGqeso+FopGWVVMKYSqFRQA3bwlTE2cxMxObrKgKKNiEqALMT71UTWG0TvZah3BcYwU
PjMMSPdUuu2eSSHKwN1jz58GIjPrwHe/xsWGNRYWF72ishmNbXlGC0QO9c5siUjoT4Hf6nivH9eM
AMLKHX/E5c6US3u6dld9ZZ4+b7WOd2Ey4lokcPQK1rTDM6NTuSGHXgdOywHDsdCcVHuOytd7++FU
AB5jcMhJDJ4OOvFCQK8yWMnvzG484HwXaEqDAZkAe9sO7vo7gkUPuC0WIRWxZMyAG4wiS9fOLF14
gyyRPhem/G/cFXbRlBaV7URECi/CJIKFnRQO696p7axmUMMCAHM1lOnfNOAG5KvMhJvVI6Sdkg3g
CS6ehUPYZ+faFMGNwClZsevaM46DqT3aU5nKlor5HbQLW3VKxucWUJVMBXJUKVFzuqDIWzhO1C1K
knpU3CI2KMuAN+4nEXDjG2E2pDGmcSVfQU/lXS427rFvMYPysDo+x1i5UjB4HSdx/YEnwitcxAWf
vbhnK0IRDm7tveujF1uBpTeYDXvJLd6OYgTJmWy5lAZiXzLxCp32n/xoHBX0ABgqs4qvl4NIpa3I
QClbw7WQQXMqTZdOvQ/YkP0RjxkVmXp9QaZip4TZzr9Lut3BgspN/tFDio3g9Hc9iU++rHdOvgtt
2QU6GPPewa8MkjBx76cmvPNaTxgu98QtoEqHC+sNk5O2RkMySGJobL1z+ycax86GTNVCSimP86MX
TzHSgMzXV6w5IRnNqfQCEfXpJOxTWuo9aZ+n+bUm7qMtpvOPxiZ6y9dnSouythws5mxFCvfZLVkR
fnohBRortefg6rEP8OJJqohhI4clLkTcDEuC3erGhBr5ybyNCVgz1UIBMA+vV6t0dsG+5r3qMzvA
e/zfKW4awNlx55wrMfHTezH2pZtciEibp4BiJdvJmBbmgo0iHSsEmA/SYz0Jv5AayAxuHBK5dnL1
bGPSXoOmnSqgEAPFCTg/eI7ZyzXo2lGA58YVizEcn6QM3jGK0qOJMWcMIv5GtQy7wEZ+Gg2kuMME
SmN3kTECOkiESdZATkU8C4c0bocU7PjlhW2Ht+3FLzuwfesQjVxjdwSuOWkE1CTpfVa4MQkVxI/a
kYkINua1A4wBe1vW7g8RQEeevlPaczMJkyC7acSgNvRTmyfKpE1TYlVzuVYddW7Tk8WSbVFaXLTj
nHXHORdSK0u5gIGMquXGjAXTXsKPK3fEt27MzkJPkZa43ZCzQeGDQihpeh57r0OVJZSFVBJCy8r0
wzVRNxAMdx2CDEFcIyZDXvuu62peUz2NvWa3gg9+a8gJbGJQFOt7cSKqOYF/G5QNON9oeqFz2ULI
nfDYrNc80slTxIwl2j3gQPoQnjHOk/H4MNNUj9uD2w3mNhUvA+dIYXeDXo8U0qfp50m1nDlSLJUC
w8yJKJEcZ8BoXk5ashuLC5jtkk3U2DVh+a8LGIRBWmWETEaBRsWZhuGjoVerLWQKRJCm6BH6N9oo
itQQg5ZwtbayE1V+V6lGa9kJG+PRedS7tSbaqFZbzVqrSbigF0DCa3osXCIHTaGYmY9F9Vujmcd0
M6iACHnRGmc2XEcb1Ww9Nxmuhw5gyYIIeJ3micxbYhqsV/IbrFfCOJmvRNCR/WgzolkmGkyHDXZf
ZCiCrFupCLwE8AxI/sP4Dxl6dtzmZGijOUZwVGbKf/qe1BCcEaZFBstEvCB3cpehixH5RPSOBaOh
Bm3vaLNUqdGmoVTxUDA9S1lsSa9oWFFlFd0IAIqDaTFPrdnoLRkrFCt5dBWvh+D5cBjmPUKZLfTV
VIxKj/BCme4ZyBAQCTs24ZG2SWNGKUSwkM5zGq/kOU+hzyzyKZlE4sc1i2RbxEDjGKIPNTSSZl+J
2Mie3Yd3HdpnFqSdCfIp77sZAJgOc4aW9m1HEXAutXZtsoPVFqMRBcE+9+HS5dMuXs9fCXL0cZRu
jM49KZTFzuShrH0Xk3G/sOxuVLI14EGaRj2yOEwDVbdG1ZZ6WaxYkht1TkGFjLe33YCpCqyOd7AM
SOEUelNd+TVTNQ/z1PUqr6be4w3SJbBPsDdd4wUGdNG0UXhnTEo1upL0b6Ze4ro4hksd11bJeaX6
GvSszzTrMteix3wKOsyfAAGM62ReI1R8Po45EwccbhVLfA/UnMyw+BlwEQRMKlAuZAg8WzvIAyZw
s3e3RAXWQykgUm1QEcHhTuU6JMLDSMd8knfOg+eUe+KAFE4mPOxXYB68Rn2KdjFubvm93JjotM3X
ZESjqVCxEfH1sdro2b5GWO9OUIvw50lb62JvI/TT/xO65FoGdao6A7F2BfNTVS4HK4mlGln0TiiY
fWpjdVDiZOe9S55gaDn3OHO3FjMmFkyf/p2dGALShBZy1aEKpS9CRxMKmWimw+7AdZ+i0A5MFgSd
RskIh2Pt3fPyLum3YE1nGyAk5FBCKLRKPwup14T6hPu6JeLMOIUo1lQI8cNqTtoWSotrAZedzhZJ
oMq2mpMqVG/eLl9Ncvoj9W0daTLgfwXEcCe65OPrPNwHeVchqjhxIeRIxJ+Tlp7LJISBJoezeM+f
dpJfMlKM2yV6RjGU0WSLAkKo3DL5AKObpJdm46aReTExmw3OORQrSGDDs1Bjro/KDM+ub9XWU6xB
cdRQb9ejMcb6uZBi++r0slTTeri48Bdi+T90eH+OsmCFR/YejLid1KMb6R0TNWYxbNF63BCV3AyQ
4fVjc+WGFebHauIs/F3OYhavR3fvRkJatkdM2yngxZXkYKaRcIpWYoO1AamBML989MMfyTpm6V00
Xlo6ds0dknIauqNRzkVDm4Jgettk+rNvR0BLyonoNuSejYZ2nDPI15RrPGxuS5yDyvJMdB5LUccH
NyiFvL/hmxmnAYdge3BAlLbE3Q4qB9bvj29bPycsaZbunFqcf0iL7dJ8ETRtz8HFhbuLx7+UoT+c
+yHTuiO7pnX5xRng0omnW/78Lto5keOT0+EAl6JNg0F+RCl0vFLH9uiHh8vvXLeCTNzD3Kx8L2Bh
rrDd240jYH5SG8Py6c/RAP741cXjHy0e/+LRDxdXPn7XGQJUMIxgc8rcTSzdoZf0GrjIYgmvGznL
nbUvoKfSktjt6ch0sZmbtOga/ku62zq9euLco4dX3d5qhJ2uYMQZ0+c9BCPqCLR6hs4IB3DPbjcH
yUAzqpvfO12i7OpCfuDQ6po3uWO+rPQmtHTz4/adOyEnOXtwdXFGhDhaDYcfku52Ilof98dHz8ZU
DbTiZo+8PlFdaUamiItVoHqYcZMGhvq53CgOcoztrV2rarqJcxOWE+XHXek5byKq2EsVASx/Ud4o
R2hGnrVp9WAN8LTXZ819g2FEg337e1kqt7KIncsGmNgtijeogfCHH+iDIz2iQvHFD9AheF73UXgB
UX9Ode6kNHNBEqwxnAOsW87W7Rs7mT2aRN0OWQwCjRKDzRhRPvCFoXA04o6BDl+CJDkE6i22tGtf
+vPSu19Rxq6PmTjAd8UFDENs+BeDzCGbbM5GAQmbHZfNdWpsIhlMJBwva55KZ1GxNQ17xnzKaSyi
BbUYo1iT9L6TS4w0d+HY7WGDX6+Yf0/BDrav/sicMnH009M2iKVbev18+9I3yx+8jllORPDWd8mo
Ud5dkK23FV46fQYDlmHCEUsWuaKmU1ucv90+8ycohtcY4gqE4o7Pv/48LwfdDwNNheOe45Ezpji3
n5IeFSsqB4wk17Oa6AZxZXH+Q1QpH78qTSnUrpzV4qUvvM6kmC/bwtyHiOjDnTOO5XM3XFBfe8jA
mCUybNZgdGHOTB3xXXDNqvScIqr4fdUoqwsefMTaMsTQ3Lqnox5KCfVQuIOsEVGURRJL6AR0w2wc
/wNMt3fZDKA4vGtQPNQeZrmXPatHm5HReiTl8LzG40YPWx2wmAVZs7PcYomY4H1moScSUp133EB2
PKHAin37OoYGQ/Onaz2GBVu69O3Sha+scFKmEMFcOXpqAtOsADvbT8shAtWrc6SfxhE0QO0fSrgB
/Y02eYE3LroGGDvjwseZVZOn4CfwPgrVrPhXDaSGFlMUt4WCoPc0YVZYhEAk21q8aqcZ7G4KzovW
LdLezXtL397TM2l4Au6lrWSCjsYbSUAAavSaO0n/aAWXQJJgbVMQlpgCMzn4MuSNG/AUdGibkptT
vqskxcjLsXx3DLxGhBIMyA0mxSHrLj5wmlWRZNvC/ktt2c/0EjQmJRoj3+QWKxNGkyKv84Nnah7P
FLtDJsRQQIRGQ0ty45mWzLQFu25F17Oiy3ZwQq46UUY8gSYxScExkIKu9rr/zGbfGEzx+s32rQ/k
ZhYciXRNQ8MKtqpwgq2q2I9YlI3RhDQwoFbYa6QMohxiVhbxSrqed6GHHdOmuRumS662J2YZBOWX
LMMzVjQatYgb+yObqoolOn5PCZ3hjfyiReCl0x7ByBOfxSoj/x7Bg2YwiHEzHumaCUQQa8VGqKUq
cJ8CALs42iAo1IsTEzYaLIYHLSH74bIlB8sKB7b2mAc2G4jqD5OqqdeNQaLnt6RvESbw4PifhNZf
UEKej4lXRdG/s4oCT7aLdz3pzX+8f4paJC42ICkyNqvlB2B4P94/7em8usVMRlqPi3Haijpo52CX
lsZHhoJ950r75vsUsQ24+LN6XN81MpY9MJUaQ6i+9LODkn/SQWwRzJMBpztgbYGSXqF1KkcUmkaS
XYPps60wwwausTm6Xm0MGcz+iO5A8LgLQ7le8Piac8mK99Sq2znUI2UmW9CHV6fKymkStBcxPi52
WZhH4sbrR7ukBnouwErRagqJo0GaCozalM1TwBvr351zS53zQLKqIBJaE/35reV3rrNxPgd51gpj
A52NqgWnUVAi+VDKEU8KXvww00J3pE/CxQwNZgb7h7pkcnM63uc0G1nD6dJ7GlD56R7tTlHzeLve
hUXQ0x7d4k3NxCrsLGZEi0SmBfF2F5fOcWCcT3lDtHfz4fSR2nsi55nwYr+19OHfli5/ySbF7VOf
KvL/U2BchfOC7My2iDd8tqRwoRe27dm7a6d1+IC1fc9++nvwwKHDIYe7RcNKc6Rtp4wvZobM7oH0
ymzcGqQlkLPY0Z+Lr0jYR0KOcHvEjaNNAcdl8OwuUbPlPPjsrBUvuFY9Ux4XWg+KZo36sho80wJz
CkCi9Fb0V/YIJBV7mgFhRNRUYmATa0tEjeesRGzToBWPW4PJVAR+4p9O01AIYW9hD9YoQc4sw5nb
F906yy3N7Vujgxuz/k3Wt+pj7BO9fzw3LGdp9OB/givRw51TyAs5lu0UtEkOZ7vio8UB3L94uPTu
t71sxx0RJTDBGoIY9aA3dQI0BSpNn7F2RqwUcGrLl24B57Z6kWLxESFYuriAakt2LOjmqaX6EvTK
CSeVrFtZeWFiDffqqKbhtgugi7+lexmTnnUrrdXfMsgXpk/piP8qYFfEmNGC42fCmhNhpvwOx7/R
JbOg/jzWScUKDuD37FYxH44gG+nNzOs9UHOTsI/Jlv4QB9TArbVvR+alkV2H5tLaLyeiR9AJ21UW
tJtR1kL3fmo/JfnSAWfGWolFToJWWbaLotaghe2qLy+Esq1mVcRLQS5SiajqyNxoPUAoIBUY6+ee
SKoLiGSnXhB4tRdSEOZMHyKhqjetvQhV1+sIepHM8NMhqJ0Wz067Pl6rnCBXIDRnSNuGNw4ykURs
W32iVYap5ugR4bzdyNWLRLqGQ2tM5iPIUS2WzeczWQE3jE5LJdJsCjPr4RB8n7RLteEQu8rqFz2s
58GFCIRH8hoA4ZEPhzhoAgU+kZDdzJwq8IXXPbk1WD6nYgvsvuXkEOLxBfaB7Zk7d0JO0duIVQvn
McwXph6yZBuKyzEg3xt3229eCmxPJnXrPOpPTi9d+lZtkJta/utbS3++zHO7cvX68id3RTvQAlq8
1QQfhj/DAvVwI4rkBuRR6F45k42ctI2lO3GsR7eSkTHSxcmffO9kzATtAGpwsDInwzPJ6+r1kjDP
M6U+dZgjx1h6UMt5SteoyGn682VoukPsLy+oN/sF+UxjN43G7H3Gu3S+iI9EPAMb00Bz4jolmcRs
SHpop2W7eBmAZJAMH2DkJMDwk/BgIjLXJfuEKSWAqo1soM+De+1NZFPrsXcyqII8TxSLCGH+IMwd
hmk66avLwdEzl41TJp/8vJW3hjspT4oP+FfxazPNI3WU5pG+dZ+of+UOXMsHWCVSRGXoGgKNgZ9+
IsDO+f9SyYGBIZn/bzC5ceO/wdtEYuBf+f/+EZ8O+f+8l0lhYVMYt8SXlGZeuPTl6+3zC+03P4xQ
eFw2fkeFI10Av4WSGjoffsMB7Va+OAdy5uL89XXeO6qP7oKAgpJuHMSuuMO3xFGbE3dVOSJqEcor
GN/6xuLCQxIGP1y+9PHKZxdEOpHj75Ps+gfMvfXj/VMUETEu4iY67CIJmjL0uxB4TxJf4Yib94oV
jEkoDmX0FV9o337Qfnj5x/un1aRexmRdnvRb6w7tyuzc9fKeHbsyOw7s3EWu1zGMxgeHIXPJdd2u
/5XGhvBks1lr/Ec6Hn9lZEMEHpDPRgUDSmMpdJzFUqPbov+ZiG6Ojm2QTCyA3rN7/4FDu3ZsG9nV
ty6CjW976fCLmQO/1Buuh0Ycx4TSjIWUAOAXc1lUIWcbCD224T+w6VfC5GT8CkZJBWgju0ZG9hzY
bwC4Nl8IArZ/1+EXdx2Cfw3gDFe/fCmMETIq1p6d6Vcaz4VxfhjWwUN7Xt624zeUw9o31sls3T6I
sl4lZ//uAAJuYOxU6J2NJ9lMtbW+bltsVvK7AxWYkX02uVUr08mTuRuW8cVdO3zd5ei4lHB3Ajhu
dHLC2eQAJ344e/a/vG3vnp2Z3Ye27T/shVXk4G+ZCRT6/dVZLmA6DluDkQglLzdDErOidXsqQ5gs
0yQllBcY4szzXPBiINjnnMRKCfFuAg7YejM7gZ7r1AbePgisq1VLJXLmqkO/3YwYidggoCDqreAd
H8ZoCSAS6Cg2kdYGtWkqiGov3oTDyjjoVbVQaFB2IGcYjPrVJiGvapeEGyXTQGWC9pjk3xwDF+79
cnjuE2BPprK5GTgv6xUPWKoPrE29OW7TSNWsFczyUrgWdYhbnLH7lMS+rC4TpsgxihO5Nt+euwRf
nGKfz6gMI4LsmNuYU6STm+jj9gGD3DiLaG21XHMmsWq+KDRA9Rtok15FK2mlLnK59ArXHSbVRWWf
0sxFCGNUXhXDnNZ8pRxkczUo5Irl1v6ZUt3XPa7uCQHUtWGlUf0u1IG81QjZ6B7s5iiTa40qqlBP
voWGVGbyI1KacTfMVi+UQBF1S14XReNYC7GmjdcNWqluPsu9ISR1xoeUNApYMKJHZKAP3Y01aqVi
Ex/5EtTjpyzJhn6oyygpJUp87K0ES8f1zDPZqpf6LAGWy8Um6tVWLZyM9OkPUuYpRHQUmOhQNnNT
+FGJX07SVNNHI57GLSQ/LMmhcqhQajUmPTk+AkoPP+Fnba1Z/33lnbdULhXvRS+QHccNGXz5lORS
z7Yfnlj5bB6tOeYvOoyw37lm+Z3rkX/iQRdCnBQb9Wh/Xjx+aXHhdevgDouY3wt0ofLZ4sJ3MMrV
C2cW589baWsWcHFuzW2kYharphRbdMH3o3bsxKftNy+JStAEotXa2ghxKuxjb62+cQ6X5dgfxIrw
KrS/WkA7hPlby69fXbpwkVfW2lfM1auNagHDTtOye9Yahr3WTsBHJoyiaygRfeU82c28uzj/Oogc
fz92TzGD97R4m53BpEHS64RgavXTj9ElbPHYWTYMWzx+W8w7miD9bfHYOSVa/EXHgwB64i0PPek4
tH9iNIdpiMUwbbWG066Ix6nSb53l2wRpvXBi6fMrSvwcTCKPYDwtGw4AFJX4ABCCVQ/EH+uYKbLC
d3Ixh/bH8IKnFnBqAlSNIQ+cosDILvKjhp7zZmhWm4gYY9IFfVymQ4UBjMe0gfEgNmMigM/QJqsQ
YxMdZ9Zklt6gGr2EpJEfLaeW9kJQur9fPqGcIHxYLJ16q/3mlR/vz1vbq2iAy37bfyZ1wkPAPiB4
srNeomdCFY8cq6GWwzPrkklAnB2v9BJ4gItN9PcPPvzxznnLGl365vrS6+fHzCekjKL6DW012lgn
voTjg+1/4eQEUoQ7jJzPMJ4aUqAbRO0+VrcaTFgPe9wlc6QPScfj09PTMVRdorAcbzXsehyYRzSm
acTFiKMwS9FGtmA3Z9DGgo62c4vH1tYcjOLRvQtEQj6jpfyOQ817xr785ndLJ84obhDXsK2FMzjq
hbeJKrssA03FAzL1uA2v0Br6j1d5fqSeyUt0F48t9IYzjlZCQ5hAzKD1/tPZgHPxVvtv367+8JEc
k8YM+XvUZSJ1omxcRw7GaEQ236F0bF7rHF78El0XU4cqwrX1b2Fhcf7kozvH2nc/s9aPY8zZcg7v
TGPwDVCrVYs2iNdYb+m3zF3WydSquBFOBS2iphJaw0KKjSuYV8zDfJ8sO75xkiRYYU2jFPEYH4kb
87WvLbEQC6hBjZv5D8SZ27T7z8PSkSM9WRehCleU+fH+GQMvAuggWCgzO9LzzlA1jD3MaTlTqfDh
Hlix6xHhKi7JugavrJndAFrUvnbGCu/ZCacCtuSc9XNeMSJgNK7ytXf86H1N/wFcmyuN/f601fWC
wUriIUpminzXgMaidy+0Fy4iWXJ3vmOgvwYq/w8YrMKkBXMerhj131c+uRDARVgd2IhO02yNGuaY
eGOez6XTZ1Y/PGmF26f+xN4TeGQra7Dy8Ae84RlbE10gmRM6jzdAZPlLYVjRYfnvJ/FQXJ1/c3H+
Ozj5+Ofiwg/y8uVjoA0gQ6k9AJkISj79yUap1XtAQz9pvCw2IRPgTjo8k1TzW45e/BkX7qFr/ihL
ARPXrUtSP0HUOpA98yLP43Zb6RiI30vvftU+N7987W3H4UaYjOIhreza0w+hlz/eP7l05hJQPdyn
X7+JXBGxfWtrdSBmwBZxStzAlGhxy8NgAc1AduqNu8iEqZbvC28rtARlYkL/NXKhIGlbS19ehZ0i
TVdvCwM0vn1E1u6bwImhrul6EuaET+05yDqSxeP3du4fYWbw0R1UdfSmEfjHUTTBwuhqafWWI+q9
G0G7W4+1Z8fbE7Wg0GuyDtIQr7Kz9C+4W5MOgI/jR3duGiR+tQXzxtXbVbAMsN6QOda1UezQqntb
E6jQXqe0/ffzXxPP59yCEx34jCiA5rAmKIZUxzGe0b68igyZI48oo+D+kjsYnBK3V47/sHTsGso+
8wuLC29KpD1t5hbd3cuyEfPpaasDZ21FoyIoEexnsV6+CsID19CiQMmkwVpS2oTPNGLZ+sQU3sGl
lJis3NWXGtkJG8McRelCNYpSSVQYxlhb5JXJVmvUvYQaEz/wJga+K1eX8EvVd9C5WSzZw9iFRjNv
1xUrck4wU2wC+6dd4OKtkOjxaHLMc5Er/edkgRTHXdGHuRVOeTLfS+i3vd7K/ebK/WplZXDe6gPm
6gNcvT+R8N0bq0MbHDNVHhRBm/gK1pki967bvcNyJ6XPHWKf2uE+rfF/2Yr9G9l/1bIVu/T0rb7c
T0f7r2SyPzUwKOy/BvoH4XsiObAxmfyX/dc/4tPB/strMh7bqB1uy9+fb791avnW1eW3Tlq/ssct
KaOfspRMx9eZ2bG2HdyDoTduSnPtG0DbX8a7J+HJA/UuirAcdHtjpTdtHBqMrIuKEANS+n8os3eg
ETirGhcX4MlNdGEWLttO81bYCb8TwSR0Ow4a2qNuhA+9sCO5ObmJbNfQsvr613DUWRvQVS06XkTJ
3VWj8BkKXRsZeZFffCMSioQ9p9S0PY4Qr1upAQ4I075zZ/XaW3y4HLGtFw8fPjgi/Q9xbDfa588u
Xfgb8qyUVp6NzKCpIDs3mMbVG+8v/+VB++5nK1/8ZfWNP8CTR3c+a596j1j+GxT8RFk1Xi9glJEF
+EbIWrQcui/APWe68RVrc3E138CQYQsPrTjQR+3WzYXsrv5HzF8/+uHy0qm3kJvdC/9wikEqqHlx
LV0+3X7zb+2zwLfdY0eulWsfr178RHTNcakXE4DyTPvUd+0HV1UDPMydJb9PlrM553uzWYvlqtUj
RbuhPeP4pPJRsSbiI8sHaI3c0bgPtojddF5w6HXnVzV3BF5qLbieQib7QHLFLlYmNINB8b1VLzlu
lusK9WrZas7U0L5MvN9WmVm3zk24p3hZy+sb+Ts73sC/4UyGDPAzcBLiycoxdSvQ32Y40We5oCKy
C3BaQBfwdgb/WM9Ylepvs2lr10AipRQpt0rNIhbiL0HF2BQcy4lvQQWBnxuvYjn+ElRsvFgim0Ao
KL/qRdcd3LZ/197MiwdGDvPkAMUr1qsVDj2wb0fGfY9eW27oroioie6/gukJrE0uwlAbyRdmXXlp
T+bFw/vg+bbDL3Zq9aU9UKtT7sQondPRVjE22cRg45HOhqRPx4bUZPCIl5yHt+1+GuajI9te2JV5
Yc/eXfu37duVOeQbwn9hZ7LR16A/sQz06OchaexIbiDVeobjBmWa1SPAOMqsgcy7wTzj806TfvjA
L3ftx9UK6berGK6da/vymojnspjXVA82qAKaxqYGdfdevor+kTGWoarhalRmyzFdBgv+uYlh4lDO
HgpMtSZHQPPU4UrUuQLljgpqF6PpzgBBwnu1cL8wQ9JG54uiYB4fwuU72z6rDBg4nKgOyWQBQR1z
OqUMRm5ugi3dhHz4IZCHnJ3o7BJhbI2RQEXuSQCGfwKDejZEbE6LLMfGY8I1juUIcqqRgeZlIE81
iieGUO4xYnqn6GLchCFMmYDfW/SxfLaZNfXGBeKJciXq5bK5STuDR6W3poSIiRKwUAwLiVoY2ATP
n+DWYiI6FiavLDr1UHwz1VPaikk5L+QTpXsPFcEKFicKslLXzejojIRM2sVOlgPrvnsNFERWjmiC
r2IVQk3IOXisJmRlvQlaH8Mo3cWVcU6FJ54pU0LeppinQBlcu2nxTDevxvjisqrfyS9UrBSbxWyp
+BoGyHHJJ0f/YHYh5g0C4moC+lOZjUOblCh+GZ46DBAbVo4wyp0GtKkeRii6LxvV0YmhZpoDf0ej
ybFg65zHywbhT93gzIk/A4QvVwNNckMZqWqSGjRYZ8BU2ZBOSHYgIGeE/GhrL6BpUxRUQzN1Vauk
PK7TDoCQi3ZpF4+UMNGSYqTl3lSjWBOiY/hs+qKGxJZUI+2stfKW5oEiTqODpPvcHTeGsXd++Evg
8Nwi+EsPTA1yR7U0JfNjEy4HhKgmtv2IPeOmPWy2aiWbi2AE5C6plcrZGkkOw1o0c1+qrbTVObOQ
UhSDsms/XbiUnisYFo8WiW9gHi8EPpOlLwpY8uIKhqtk/DLW53CCHer3mPTHBFsE5H8s2HrMUO+B
20PjpBvNVxGLien61bbDO17ceWB3Ztf+lxF+ZcqNiI7/YkBugU8y/4/AD4X5zRbhpHg5W2rZxIyF
C5QBhLQTeKXB+oHj7y4usKnrDbYCSVuzErSMcCL2smhhVL4ek3w9WhSOZ3NHWjUzV0bYTpG+9ecC
5ccN7IuC/TB+ATzkcPqqxw1nlEEg/ry+wrea1dajbkJCYizQz7pjCu9xXnnC7kbmuVgzW49NvNZr
zm71iFScdXRHHeiZ9Oie1WhtCKV/QAfZyHi2YZNCgOp7YnCg1jxTHkeX62oLQClOJnErnEykBqzn
LPyDsbS8lanvRJOboiI98RYrNqpQiK+2mvUCXfWFnv1N9Nly9Nm89eyL6Wf3pZ8dEcEAMEhNtkRl
VJAKzDkNtWAaBDIJ5p/8+nnZg1HKERsDiaYJtZwdrWOVakM7Hpi+uWt+Owy+5Ul8ssVKxga9+/JQ
q4JTInemVNL9bXHhNqcTwcvj775x0lwYNHR3bi7d/KhLjhTuFGMwboFpQv9pju5Lj0MSwzMVsnly
f8OvDCBmyJC/yTih05HImLpBudWOAw/5hwUEauXrq2S26VoJiOlBY7PbpL39gi4zHyzOf9i++X77
8nV5ZXppceGPeKspxI6GvJlWUfbZ8rP5zLMvPrsP0JXL4cai+Dliq882G3NytysExEAc3GzjlAug
Y4YAMTX0SBe6gwIUY/iFaLVQUIyjuxYHtorvV5VK/ty1mtzvi4TU5NRI0dxrBdRwkdF3dIcbpQnE
f54pGQtJz3uc3CRTBxYr0B2lJf/we5uCiru7OoShCgxB1S34FF7zGsI6PWMtXT6GseEHrUf3vltc
ePvRwz8tnZ1njIANgkeaNfyTHiKjg2n31MI2a7h1ZeMdtFQAt4XCx5Ew1erNNdTR0nii4DGlVELI
I8FSd6d3E+Nc8QWCYsoAnAXllVeD2olgLepZgGVUzkIwXsHHgEnDU+vKU0h+TiBW0y4rwVh8BK+m
sxe4GoWKwkEoOe+oqMecU1DEcKESAzwXEbJZi0NJPLyPY0DMMYdU3hgo3ZeymrrUKpW8I64R7hUq
xkB17gCRoQtj/V7bAk5knNUrhgHpaHgEiEbntKHYsJbymHKBsj6XmyGVR5hpTAijGtOVEyZ78gwM
F9HMTuFHslSFSp//nWgLXotvhjLEZh1x2Sxl7+IrnkLguJDT6rOSEQMISi0Fk+J/4ybrakwYXgNh
49jANADYnNN2nTRGTsT1sBCPorhP3VSroYinH4LzMiV9rAlV3E+U5xEhOSHV3FxXtGx9WiYsPQPW
nEoOKHC5CAH1WOJGritp4NjoMh5UB6Ejtzaho7vEkRPyNXUAzoqjzZ4PivTgmDcTbYDSrdZnDSQ2
KxGUC8DzNjPkL406o1cqIe4NQNFcqUfTqcGxJ5JdOske3gFCaW9xNBEq2tO4Bdwud5cpig3gw3DH
AIdRKmJGs2ItjKkSQX5wtDGYDYwnMBQKdbRLgB2eTifRSEBY3pGVQvvkCUyrYDaQwGwLZnuFkFCu
agc4XmjjpaW82Y5BZ8VX0W9NZ1lskD6tkrPDWKpPqbjn4NSQiHfMvmf4AsBNDWRQnPd6nomGvYW8
GI5zFeZCjQzmEEAGAQ8y+Yz8uGScMMFxuJoI344R6YnX5UrAgFiH6UbdzpOlBWmtwuqtfOywvHHf
Vzy6p9Kn2gTE3DpiX+azdrlayfAtfUP1oSOUgL3Rwsh7IiS0eC17chCvb1+EaYNtFFab2Q4YjU0d
sn/bshtNUUQGeARSXc1VSxn3jiGEhePJWFKkL+Lr0IlMGRrNToCAYJcKcFCXgeN9DqOxqWnnKaO7
rJThaL0uGmNND/7iJ0cZtPFlTJQVQxxNkM2e4Y12s+BglmHnAGwPoyCWUU88gS1kiK3Hi4jwrMj/
gJlWq/XxYj5vV9KWQBTaNngZh2qDySqw1dVKaSY0x6HtWo3hgUS/L6+CktSapgZoWz2ba4qLQ55S
TutVg6Ok3FDPCSfv3JhXFYvzqFBS2J9hAgjLU6+WMwQwElKmaZK2DA13EvG23uAb619H9+2IHsaq
httqMb9Q1ziTk7iL9dRceDdBHaE7B3VctK/VB6Oi4JgRtrEkoIXsX5++jvXsdIaNcIyj3EGveIRq
X91qnsApeC4phj2xkWIZ5p7BeO7GjX7POQpmGXbhG921Q9JIMuPOWc7svyGmJTfqrTMWm0KS5c6L
viD4EaRtF/2BrW4wNFcdkkVTIZlrU0Fe3Gmt5mS1Doxk/nGQF/HWh71N5L9dvJUr6NkqajvK8Y6a
LqL0ZJyASIbWWWTqkaWwpBNA+sLUhHKR79umeheUIbu0gYdbHX81jYya3PQyfFUqkUBlHPQ4I1BP
nQxKHqlf+6sqJ8zeqYSnhDZM0SgjMbqTtcPyRlYnY9RTmWokzL0zFeHu4aYA6abSjB6eqdHWgEO0
JAKJxbEzz1u5STQJaw4HN+fAwhuvKEKsVykydaUapdiznWuJHuy1KxPNyRBNUxgNTWBGIvqtqT6z
ukwJJBlWbwp3j1YsRjy7KbiOrytY39NT920j7Hk1jbKoCBCAXfWiC9pRCXTBrxwo7WnjC0L+aREC
+fA4NvPTY8Kvoy/AvrajB2pNeUE1sm3frgOH9uzes///azhEkhDuwMx4NT/jMk8mFRJ+SjR06TRh
OPw8MxRKsEInoc2OgLJl2EoQk8M/t1op1HTg/43n9OycBy2p/ToNjuxFGI6P3hK1wzOygaOP5W0N
j5XZyFczu3cd5knwxbPjc8LLbRr5PoVVBUxGBYFq9hqDH/SF50+//hIGPlyR3jmvftvwAuIg2b9t
hEVxZsVcoQntF/PG404/XH/biOhR7cRlIF7iwBLGMTDxUWGxaVTjcUsBeOuhUzH0eClW+EHE4WdT
iYSfb/FMJ35ox+Cd/5y3I+4w/R2hWqOhEbsZFfwZpwfQGZzhWeXYnnveehHYMgyb+bw1AgRjBLbP
8N7s0edBCmpODsdD3g54bI5Uo9mgPa3MDZlEqXWCzaI8xHyYfvXi5OdtM7RlMrnVa5UrUpC1Kvkt
cXgdcpZo0LtE3hDeEnXQBymerRXjHJ78tZDHGMgnCJESUKgzXauX0EBsY2iua5NBCNhB3goIiab6
Rzy6c+7RnWMrb3wb0YSuZOfu+Bh035RgKjRW2fhWZ3JauUmFQzA/jVxlo1UuZ+szhpBJZbusVIBf
VWBa6fLVYKXU9Z5W/eRqrUwt15SXd1kUSDL00K7n8ALEX0XGzydz+RinbRi3UVjWwuyrn6zTAnaJ
cvAVmzO+gPhOCzg9fqtXf8HJhqLr6xRq36nAr5Xo+qJyQJB9qUZUYu1Dm8ZI+95cA2P+ua425DSA
9FAs42U/PgtPToMAlsX0enamiWzSGOVaGA21aqgNRF/A0Jh/MOg2gHIKew/EmkU4r0p2fgK1450I
Au8Ro0AYksgIe2dy2q+LpzIKeqBZGmNQQFnGVVTt2+WAIoihaGcGfwJKUAKr8RaMDBs095wK1luV
Clr8kT0I42ez2syWSJNDxv1OMixUsmREeVYjmxsnuG71tUJmEasDaDRJz5SzR1XI+JOeS5CdAFBh
RDmRqmHftl9nRvYeODxirjMXMMcSBP0NKCM3Lqd+CQJEexYhBeGP3KNM7jqvKFIVOjPgS7g+GkKi
Kp6N0d6jbM36tu40W26mC71OxyqI6ZnAfBhJr1mR/ARNNe553DjwJ6CE2NJQCL/5C80FMlCdjyQH
blfyYCQqj9kqWasbmuSMQkDBgC1loYLS9ZAUgQSxWAGqN5rwE1K6+8igchnz7yUTdIUKf1H4RWnF
gUcFJUDgOxlexDAQcolwjyjOLmLKWSlGSHICXsAZF7ADQwLcxtL7v8eYUkp6II3xGOgUu8I/FwG+
Avq1ntFhwDitlpaVRRlxb1G+5ecnitqsdbNUidVZQRl6pY5hFDkcMtkmcMxmeXkXFRiTHvMPzb9W
voxXjEZpbvlx954wHH6a+6CANrBKNZSPZTW/zbMZxv+ziF9gpCogw0SOeGZr9D6aJcOakV6BMFRA
6gEzhVRm2A4EI+K7R5IfXIaGmGY6O9x1kVVRruWxDGu26cIExGEv0aOPrVYM9dBamivMGvC0B1Qn
FErTnKGuDpnRNMMnW28cq3K7rQ0eN3gWL6jhX928Ps3jf9ydI3JtGcSotbL/UnQx5gXT+/X0BQRD
Ki78kMEDEbRZUSlttPbwQprrYXnXlNdrUyIi7S9ozcS3x+Y1hInx0yR4/88Sqx52njNffqeCyBOu
QRzTCiO+P9XFEJbDPksXBw6Zwgg4gvN6aiuKUPG71yUbZCeQPsJkmyzL4A/VVE+aoT4WVtz8GLHC
b7r91jkNPQwqTmXVvI89BoywK0t0gPXgFyLssA3agXq12nxMoAZwYu6xp6rlHbeygVw87Joz5b0Z
WHaZbs1BZ/7symdnFuc/oSC5bzoG70+yJ19TZkezY+xwK+NcfBm12Gu7Dp14rVgzsOHBQHYWofFG
USRlKqzPNpvZ3CTm6XyefKIQE4ZDwtJ4/Voga/dcjddMAlLwzZP8uDw/27WG6uMdmXmOPhLLVWsz
2Pvq+KvhQp9yj/WYRM+xrvzXweNvymdW/rhCvVTzdG3RoMd9zCYpnkoPLVI5QKtSCfOi0y/JsQnn
h33b9uynSDG99aTDeu2XNyhBa+Q1k8H9YPd6fYG70Y7M6fcyVFdcYh48MPK/7xYz0+Hy0jPIp3Eb
9ES3PniX7nTXc8Wug8JpaFZbsA2kGjVcCE3b4+lZnLW5UKS7/oBCSJrJmo84AeZgJxQqh+65SOFM
6q9/JpKl+00EOEfp48tVy+VsJc+meEGHl/8eElsKCTtU9j6YU2+pScw/wuK0kaPrjVBCf+OcObvj
kdRxxXz1GKCvmmiH5+F/zymGvnNiwMMU2aDeNMwlfvgChUp0GR+VJjQrhGZFqTnLCfatem/59TmU
Q0/rUrXWpUfV2uN2qH3rNMbW43Bya+oWcKtd50qUeezOybS0a+uZcKszd2xciJYBDtGdexcUz4+j
J6et2XHmj7t2sVa3J2zTnsVPPZsvthrODYRyBSHuINw9yUVhT6bQuctEnvDTyRGUMvvNsN8p/xuQ
MqgHIDkOoZawEmuHUZBAxOhn+e/c4/eG0bPzgrbPvdl+8LrTGOd/m6do+9/AMj+6e6Z9+tzyO1fQ
5ZIS5rSvnVkbMvJKZzps4l4mFp1QSh3HEurQb4pAwa/ukby7lgG0ankK9mJs24nSKLxHwoE3K7AY
gLHDpWx5PJ9N+32KKfYq+SlQBNZyLioa9ngQB1+msksK+0wbCwm3voC0Yc40Olv8KxE1nSPoz19j
r+XF438U7rnzdzAMOBHQpUvf4qvHQxGQH7JFkw4aPyT4IopQeBCYoCNhcckdUjzDB2OJAB0Iftaq
ypafOqmORUX84xJyPG77UGucs7ukPBPV0eFcb7cRQGw7G3a5LFUhpIdpVVMQibm3wrMwhtH1zBqs
H6NcMnhywelEimuTBppHbuQVgrNVBDMsBZVj+YgQS+RSh/OCsWDuCdR7vc4WMqBPwmXyeRnEZVbH
X3WstpST1UwOxBE/rLOXRclimzevMEybGB/WT0DnOdQeCqpsVyaKFdvTID8MOfGRApvGAFgUkFGv
Lx8jhEarPlWcypYCYeSLhUIxB/Mz44HivmDT83q5AxQ0+UOrO3JK9EyE9g5gJQNno1xteicfH3Wc
/oZte+vgo451QICuZojkDpO/iyJKOG9C7BZlAtGzqCVwXb31IH8UjVaIQNBK/Gdr/awsO7q+mAfq
QInM/AEWvNaj+Ol94+Ttkm3cONLGEV93EqzXInX6tr1h3EgpT7+5evGTpzLGjqYH/4s0B8IeQh8B
3Wibg8D5gT+hUUHgHT56kCmuym7v9Jh06IsRwCPgGpFfh890oM+axREfibC+cCqi+Z1gU6NqM2PS
+cSATcT1eKwJnk7XibXQTReedr+NnUSLBHI9qHfonBb4V/SN28fqwNyy8BnARD0OwxF69PBP7Zvv
Y2wnDqU/f1ZeLvpUkmvjNUxhgmgNaVzq1Z1y9Rd0N/e4QYWoLVNYIe/MK4F23MCKTqAdTNPAcfqX
37m3+qePOEGmjO7/tphDPcxOgYL3BYTZ8UyUgiZCURKUVtGsKQkC3Tt3zN11lTyL8zf8o7LCsfHs
EUOigqU7pxbnH0Ye+1xgVj8Oa2s4G1gYDFRMGqknihrSc1ahwPjYYSKMhxDb86nHEDcfIY990RVS
xHY13XHANTwGM+T7D1SCzit0fvRf8z2pIPc4QhxLOqqpkSLFqSIc/dvdngg/a5LnOmOr6B5LYvhN
Z104rcrK9btLF27+eP9kV2nvSXG1VVEC9PwkDE1BjQruGLX4eQqybgli/Xq3VClUnsgOxbWQeDIL
lN92tyFWosCqUZL8QbaUCfDYgfy2g8Vwh/FyepWf2BwElzrDIenrdgyOvnA99ErslfyGn9Mqm4eZ
b/iCIwZNmoRv2IBsB1GuTokZ6kO4XQ9MhzC5B6acKC1RDaXuwxw2npNSdqin03INR5oD1zK2/OP9
U86dQfsBEIcbnElH5FlXUvQ9Nq2QZm8d9SH/i+SetV6XdF5MEcEK/3iWdq3BDp90/ZDhQh//n2QB
g8wXdTBPicr/v22P2N38sEf6/7h2gD60e/rk/xmLSVX79DlKZ4bc+OqxY6uYUDoQ6/1Ms8klHT89
783uYXXwo4XWkR/TTXMQPX+MUMgBdx+1jogybV4EX7TEaW9cLfUjDsh6uVm3bSjaZxUnKkAYMsJB
wyyXB4b2PUqhfYWNIsX2Vbo81iWur38UQSF5O/ZFStKh6KEe5GlT/wKkaqMBRBAWBMa6Jd4iL6Ld
etFfkHeLxXEtGq7pwH/K7IXattLYZx71qcEo4Ymt6IO0xP86jf75T6PeTyI3fHQHY/A14epTVeYL
iSLerE5M/FTmgP94bHwSbNOknSdDNex1lnI4rCHG8Jr7zklUrLj1ggQD9Oz2o4d/Wrn5vVd4k0kQ
nNjPpCE+Z2Z51ngtXc/1KryuhckDsI/D43mG/dQZPBbVccwbrJAbZNxZcl9wclI3QvnRdHSzX80G
gxZuoTjgAIl9DaTCt9cQIJ5zN9qfnF669G2QCA3o0D4P4uSHTyIws31+sJUqx29Zi6kpW89QCyLh
Va/WSWs3QmrAEGtR4ZCALFW0Uo1i8i+fXZJqf9STpZEnCyHanrW/+n37xKc/3j/pLoHJpAjWaPnb
11OJ5Wtvs5ZD2J5jHuP7ZJl0duXq9eVP7i7OA4CzrtLDfLklJxOmCLOZ/QPnUrT4dOd16b2P8JJD
2LwdJ3ObT9VzEidXTFgvk0uGXU86s51sZY0GgAH5M/15sCznfmltyHZHpOHD9CowI0u//3T5O7z5
Wj02/+jh1d4s2Ghwgtz9I/FGNvn09+DC28ph2HkKnr4p2D+5HRjKqyYzxVxBOlToQQS8Gdf8zeYm
s5UJcgryxwAWXQChDnYEKR7KRQ44jOeEeeqnsiVhNi2MplMDisn0qAeWMViLGNBoaM/OvbsyI4cP
HMzs27OfAv2RJUHWwLXrQ9HCPKsjEVZPjzeS5IA+FB1Y56Fse+nwgac6FFGiV5MMf+o96JbxXOeU
f/keJsimVAw8F0ol851lpTotgo1SyiZKgxAwYXiRi55xR5ukcwlhmigUMrCyfBigiJGD10w+NBYY
344c3nZ4l0hlnhdxZDJ2rQq0Dal74pVKACUPpjj4ybXqHcLgjXqbMs8TfpBJFKgHMPtw7oKNe590
uOJKB9hmZ36fs4YSc8ZJ0KwqaihFweJkoH9BCgWPCoriU5LyMVsn5pLtP1C5g4LBKaH3OfdN++41
x7KbXWOs8Mv7rIOiScw0cVZePztsAB0T5pl6bCv54IJU2E0/ZkqKo35GfcdsY6bRtMu5Jk0IeSdQ
YBG0ZCvmbJ8usEMsws4tGxqu5Ho36g8AofRdIkLvMH86H4KerTLRHEfXbSqmOZ9ZgGwBvlkXY7GY
SRTDz2NxBkrcvSDioXcdzTDOvCt6tfCQts6fWS8qvCCehiYqyB/7SIadEtgPGyMezGSO2HUKvtvC
qIim2AFaHdj85UwNBpOhpMdet208Y3OlVt7OcGq5gAsAkM8diD15g3fTj/OA1Qv3l/YePrRt9cb7
q8euADfK9CZt7dx5aLB94tTKFzcX5x9aszS20fU4KIoguX5sbt92Kyyf4/HbyPBbeKWaOUSCwkN0
D+Tp4o/5PS8IlKHVCiiEnYIi0x2K8FRyhKHAGKCunuPvH1y1aNIwv+Dq/Oc0a+iY9+P9+TDOm+VM
XNo4cxZMXdx5Y5eytQa8atg5eAfiYCT01KMlxkHMKY7XzZYEsA9bxAYWgN46fB89zDRq6HTfauCN
h34w+gpEZCrjMBqmkU6F9U/40997znCuNglAMq/WZjLUTW9z2su1NZWr2/li09MYP8xwAFTT+HwF
1tYo314VG1Wf0qlZL+K8yfccuUNJMIM/jSCLHH/N5c05LjI89XXefbO2Xjdr/gaAq6i2JiZrraa5
GeX9GlGAqKWM0ulgqJkZ8aLbMD8wb1fPFA8738zFVdwarmup5v145GLEMD8IcsQRKzCM/3Qo407f
cNNAfbpfeIp4qCpJX/niL6tv/KF9/qv2HTSdWvrwKt0zqOa4y9/eXrl+Km39nD3XnEGtH0vHBgpz
QJ+Wbp2BU8EpUbdRPYSRiUWpVGGuJ9qusQFuVFgkxzpd/e8rb39lebrefuvs0uUrPr0Z9r1r1zv1
fA2a5n/SyClqYgInEYaTUtsdDKbA2vKznQd2HP7NwV2UG2XrFgqcX8pinMhXsyH4DcLC1i1lu5l1
8pmIAJLiKUdlQtcvOikprShg33BouphvTg7nbWTmo/SjD6a6Cdsv2oAdbQ8nQ1vXbWkWmyV7674d
1oszNbvOedks1o1uifPLdVsazRn4i8RltgziSbGSTjwPonZ00i5OTDbTyURiavJ52DK1UnYmPVEv
5p+nq4souVSk2Sf8ebxFnaD0nulnEuPJRCrxPLBN1Xr6GXvIzhc2Pl+AnkcL2XKxNJNm/j7aKvY1
spVGtIHpTefWxcarR2dpKGlUiAykErWjfZtTU9MRDXqyPznen3x+vFrP2/V0snbUalRLxbz1TGqw
PzWYEi+i7PGdTg7Vjj6Paf0ADdOpTfADWok2JrP56nQ6YWEbII/CP/WJ8Ww40Yf/iw1G5tZNJp3Z
sBIWVqQRYKCvNNaaq82KAW4eyPaPb1JeJ/uhNMrBzhTGhubWFStAasT4YE6f5Y4UX8OOiT7DE6ev
SRxZcoA6rA0o4TxSB9/fP5AcHOywDIVCQVsDEIOqjRqs4/NimMkUQEvMrRtvNZvVitpRtUsdelOB
s0brQCqVGxy0ZQcSgyk7OcR9mOZ52ZiA7rXqDXhdqxYJj5RZhLHPrdsSZ/TcEue9gmi6dUu+OGVR
qsHhEMwZbqTkVuQOd+/YJVB9H0x/rp4tNIUTyOLxPywePwdsMWWrWLeltnVHqdrKWyOTdqkE8v41
awvme9k6nm1MWuVcdCIHovekNW2Pb4nTC0s3Sb+y+sElvJhRLwsWzkit7z0yznTTRGDdE5+234Qq
F7HY/JnFY/NaHol772My+pcO7RXWKasXoNTraJoyf35x/kNsAX4eW9gSr0HvQVgvW0AgJqv54dDu
XYdDwt18OBSDySBME6RDpHGjHTtZLcE6DYe69jIEJOy3rSKcsuTjWajmWg2YekIMCz28hkMgs5eL
zdBWNEGVF69b4lwEFgs7CP2Mw0LBL140Sty0FVMAcnpRPBxkTCnKa8DpxfJFJ0BcrY4sUSE0SglX
xjotr9Tx8K1amnLlpeNxkarlxQMjh+fS4sfBA4cOk6MRZntXxD+sQkpRfx7NsAtGJm1DKCA5q6ku
FTCc8DID04DJZmE469YBA5fJ4KJkMiQmZPjaJyMEA56Ndf/2r89P9SnnWIKP1WZ+sjYwhsvQwAD+
TW4cTKp/4TOQ6h/Y+G/Jwf7EUKp/Y3Jj/78lkgP42kr8ZD1SPi1kxy3r39D5YqKeRRWQsVy39/+P
fp75GV094qWjXZmyajNAPiv965AglSU5QbpvTQ3EBoWiYfH4eXExvPDZ4sI1MkoDsslZjs+Rcu8e
aR4OAjNNiebo/XWipnfg39WLby2/e9bR8iwe/4ief8qqwXVRa2+x0jpqqSCt8NDAvu3WSzsPxg/v
OChd90izAyz29u2H4N/xVmMmU6vC0RW3pgoNVnVlapiPFmgoPAQq2pyxSGePR3IEWtr/8j6bySel
+Vk8fkH4Dyzcbn/9CYWX4W6dod5/ZYUbADTfAso2jGc7QKUgdVk8ifHHbzPZQgG5zhn4VQERv4iG
PtDQnh3WoYMjVrh9/j28aoajd+FrdlRAvegCAP+oferk0rsfR6wN1o6DL1nQJzwx0P8WpuJLGvKb
0BcAps+uJdzd0eLnC1qTz6nLqKC0wqTRi9ftCYyQ+lysnMta/279YtshPLsXj1/FyYda83c4fE77
zp3Va2/RQSw8aZe+O9X+5GuC/Dc6IQHyTRwRHPxLn19BbSg2dpld1haPQ0f/JBJVh6Mi8TlMRTSK
AkWEMAvTjSHXDmxOHTjlWKEFNAjk72KZCvNZc7BaLe06aufgrK2vE28wybn8juDk92pDfqvb8pur
QHeezDhfcVXWrRvZcWjPwcOoqVTMtgBJyFxI/s6ON8hNPUPXeplMJIKnllJVaBkAOlXgk0v+ihUr
cOo18ULTrQIn38hvRnYc3puhDUUpy/BiPm43c3GomWuWYvn45s1RDAhUatazMfTlDflqHdq2bwTD
nFOLz1jOav54H1i7D2j57nhMQpY+/SvsPhNeE071J3dvZ8Rw4yp5jUrQv+hY+5NrS9/eW37nOp/v
oalyrDGdrdUwoQP6NoaSQm+Ib/ybEUv0DypFaGtmXEYZ1R/FKgFK+Io571J+EM7uzqAQVmzYOe4O
nDS+svbRGvBzesF+vSAlEsrWMjnoVJOaHEolBwZECZzzc7yJxc3Gwm2e4Uc//H51/kT73nemqRbm
itvtPCDoESRqsEF+ZY8fOrwD9v4vslNZC4icmNmK3YTlr9uOYcxvgVLlsCuF38qOYhlMsR5r5rCr
FUymC9sdv1J+Tyg8Pl5XSxPEetkuY6okfD+0MZnYtGlowFdoupdCBEl0kNLPJTcP9CcCgPVQrlpr
Ks0mhzZu3JhKDvmKwReQ9inbEy45ZmHBJUxtHNoUVNbJehUachfaXCjTkkixKWEo26hCuzDDlG9v
U3JzylfCOZCwxKAfAr1HWud/T6vZytcyvEZFamRocLB/yFhqumspxAyERbOe2DxkMSJbpiV1Kkyv
tUIhi7eqNvWj31iiUapOC2UosBZ2PYPmKVjcP3wsXm62MD7HOKvpXKqiFWri5QUsliwxJ4QpJgYZ
oKgFDJELtJlT/FIqbvruyXbvsb8V2Tg8PrZaxnh8oPkouTG7RY6eaUOOHlMQ74LIMkudQ5NazRxA
NOrYpghd3oGRXaifC+icmAViUDBLsDoHYhPSLzx7QrrKruOYghO7sBuRcXyiZwWR8kXLYN9lNKKv
YjzG+0+ZeJfrApNBYfSXrn+Op938NRNHGWfmz+HS4BsyaHHr8IsH8QwMOipDIh0NRZ4niyH3xjDE
pzdnWEu4CvSQaAOe0tIob8YxKkKGlZZIbEYV24JQvdbAvKwteqPCa07WENuVy7nQBKZyq5CyVpSc
k0itOVX9TLPlEaMYDTWOFGs1O0+WUtDdShRnMORdClF8nTj+kjGLR2yFl967ZiHL4kgNk8hVE+dC
s/nut6iSmH/P8vI1qGh6dOdY+8RxVltEhPJDJKUKPWNUcSjyyC8JFYCr3W83gds9Yh0mpHhFGkap
UXAMHJQ/dzS1jffsdiUfLoRmj8zhIk+5Bjra7oDJLWeP2KSi8TKRPjaPEtBiyPjqEc8le7VEtrAF
MyNomFV3bfzZkyQwj42Q64njFDBscl+n107FOE8Y/dt5h5Pf5eOtEpItk5WMMJGJTrMf4JG5YVg6
NJRpNPPoeajU2bnr5f0v7d1Lr4CEGV5F1Emux3gXoO7TYBLnbiWHCIxZG4atpNwtqRgQ8GwF5AkU
e6wXWxM2CnENK/yfu3dY7bf+sDj/B6uczU8VyToMiJ1d3yB/o5sKWmR/Q6Kja0UrjVJYLMOGtGMv
hHgUZ2oZL5fjTbcDmUnoABqFgOjPvhvkwkTNhR4XFHS6nqULQK37Ap4zRUi/kNIoh9Nae9qqHKmg
z2dETm9/zCLlw31ix5XYFjBVqNQFoehDoESS3vdVAJvrTPpB/kUTaJ5KEHVBdhYxUEGKJZl55Yub
Kw/uL11coGi5V0nslRLypTvwilfgZzzOMooLDe/4ELfi/ErMB9LYDDC7DTqCnX2AGwf3AZeNNWDS
miL1nrp16iL3VsXmImENW0t0XmP6TmvrsDVAMavo92hyjG0yPOYXame4YL9uMTkOgzkizxTnSMOO
OlUNB4ssN6ba1up2ncatTIOnnVzlAKb0oM+/epRo/ck3uLHDvi0vkW0gJtkHs/aIsOMtRMCFvzEn
4djnOMuMooZMGN+o1pt2Powajhj+I7YDcQfxylTZfi6EiiHz+0b+Oc1tDgCbvA1le+6YQZase13W
ZCmYVWI9QhpW6f5p6GmOMDznDMqdwHC5VhakNMuAYFss6ZtCaxkhoWGm1LCpflCMcRVGNwWc3rBG
r7rA7hMAlQty9PAIlX8blTa7T7UxFa7bZlcgrnoxc2ScAKUGh9YCIJtHbUolXy2zrfWaGnfVmdz0
WipXMBkwoBCmOMTKyURqIGTYbzoHPCYZL3jgkPbBGKlEVTWoFW6f+JJuBNka+TO8C1w4s/z2V+2P
jpOX50NNhdq+dLd964OIs/mAXcbV9W4o0Y04X8fHc7UW/v85/KcAo4mjIQFabzjctp4oRpsUKIO2
um4nvDbbzhQ40HSGYSjWUW/8xmd0y/d2+8R1a4rnB9XIcJixJhkvZVGTy+fgNxbmHnbK3Gqf/svi
wpt4cs0/bP/tL0t3TrO/2NKdSzxLFRgzEwdMSU4aMDYISzrCMpbYaiXdUZWzQAeHLRpwMxxOWlu2
kCcHluyz+lMRkNSsJMzKUQUTKO00SDqSFnrXhG614yDyx5+LszQUrx+NPhfHOgC34Z1W3MVUvFSN
8/EkgBvceLyUyrSOsnofDc9gd++soyKvqSvpFZ5IjiWrY6QqyNHADi1TYnIUZIuVZkcpXHISdlkY
WfXEmSt8hSF/GDIMxEi4DtqhfXZ5m+xgOsjfQIwNL6VVTgSYjIgVj1u46btLAAqgVGJgk6O/QbNl
oNHsUeNoLzyThCZXFh7NvimTwcTQZimsn3xoTkHWkPAygz/UXUwvt/gYfNHDhIu4eYav6Ebg14HM
oZ0H9u/9jduYL4oNtDGZbWSbzTpQTrLnbxSPZgqSVyZeTStw8MDInl9nXti28+XMr/bs3bt/166d
pgUJDJeD9FltI1zI91mJPhopddrQQGAsHd8aqh9fJB3glfZt13mj+Wt8+UdCzH0iaN/Q948x7p60
VxZ+Aay68Vx5oRs3X1WhEcglIPw6A4IpJDKUkHDAeo6QUPzRik1PAl4RU+ofy3irwItL+iqcLgk0
0G8fqgTkX3EYZ/XDiAtUAjl1qKsQxGIlWyp5lhLpcKlKS9eT1iyh7ipqS2wrrzNAOYf2JY4mMA58
fNxROISQ6B0F0pTGHYfbzOsskCYFqmDu/Yo4+ov3jXGLAhJ8QpjwOUhZ+IStbkA0W/iYnrvuISx3
RVB3xIvPeKCiwB3t4hOxi26ljy1Qm38/ds9CLhwg083l0uUvH/3wx8X52yrHPn9j6as7y999QK6v
zEhcIevOB+ivilzENZAKVy/dWzx+r33/+/ap75b/uvDo7kmSxhcCL0nnxT2p7Iuch2YCHSjQhQlN
zZrVSjEnhDY6CWCa4b35YJBnLq+Ghzo9Y/0C3WeOv01TgPG02pevrTzkrCdfEGd0anH+5PLndzHU
hXvre8vqH3zWCvOFnkVq/n3bI64fzqM7b5IC9TrbaDntiQsS6i7ZJULNPk7dk9rEHpvOgJ6zErH+
QemrqQt+Ghwa2Drl8fhMk62ynVL6VuYpJe+xBmf5HW22aiV7FNrvYwN7ilQ9hpLc6JhgqtqvfwEk
pn33M5hASw1yJBDk+D2yiwMOa57jAQuOCZ9r+EtPtCgbhOdhNrdaPnWSzRt43K9m6xlkaUinqeoO
XbaZ96EbWZ2iZvR1KUtbGCXg53orD4AbxSpHHX3uuTVUJIP4OgYOX2tNJc7p2mvwXWl0pFac4Bg7
5PfqDkEF6Kp7AWbTJq7EnXgX66iEzmiKCn1AL9H4sjglMrz4jm1PbBZTlLXAQ1hnRwLcJhmdpRCE
hgNRZlLKpPawagYf3p7PZd8WSMIWUH3yEKvJbIB0ixapvpA8rDz8g2Yh6dBK1VCAjTQ/BOJ4g0k2
SiJ0Sv/MIV+es8Plbik2nn+HBCOJE2aPbVsYG6C/IY+rY5faePnflGj9GPVr1eLjVFXCAu7csy+a
fLKBOEEFGVw3aGP6VnA3i7IKfunBvGUMG6C3bYKfwK2Cn162CwHxbJlkL1sGP71sG/y4W0c2hdo6
cSQ3bPSDtPPiAMLjxj1taqVspUJ3hAlR2K4Ao2U75eBr2NVJZPrwP5pneaypYgm9IBBdtG1QJJbN
59VJ8820MVu3UqHT5PhaRJnpNeJJUD8gR70BH27VTvOuPefJlGup9McBCpP2Gq+GcGOUbEJC0hhn
SVTqcgQOPsmtCFalz6DbSCm4QhK33xotjJyKgDgs/pLEbR/1bxraVvbRWDlbC+vybJ/TT8Pm0IYG
Q65oigTlwll1dkV3ZhAlHLDK5bDj8YnOTmhgFdZaiFthhbGK9ME0qFfUkv+Cys535b2XWYVikvtT
SimupU4nvKywFQUWuc/qj8gLbKEImKjbtcyRKdWAQZCfAHOG//DaM1DkDI8phHMoofAGJQIND/BR
WcQxt7P13KTLL0A1ZBpi+yLqApVjaMaGIQocR0pk3dn/UDdnMDpSdxbJ/EIWagCHLDS+RD70EzzD
5285Brar858vv3N9+c3vlr6ZJ+M+isSDF2Psyf4h225KIaXXyytpNzFsZSszYcS8ktT+KFdOJUUj
JK6d6Ll2f+QW6h9jTVXA9ZfQCJNmHbs4O+cQz//52xTPnHW+VQm66NDxrB56ZTQ8+l+vjI1tiLwy
huEqlOZoEkYBMp4kLsopqCaOLRG9drJD/1zhA8tGhQjSmJRdw8RBDe9VkVdiUTMYcS2c3Kwv2Kgr
vTg5ampZqBnl4rGZssz7WeMcrb3Wp9JRscEaKpxWoWD7rrpcgYNeF4qNSaVOg2SO4DHTa6U8h7MM
bqODUMPjELACKD0fVHUyBTLo5DvTY7NOQanjhC/Qwx8ohkvy4lV/z5c3DiZj5xgvPeXIMhUJv5+o
4M5DbT3a88UDLFj7iKR7YLr2kaQ6cE4VVD8EN4NzGHdMX/lGDGcwEfEfg94QMyGjKbO5raly3FDa
OBC25noCWwgN5JyyrK9Olf1r+toE2Q+/1LD/c/cOvuMUBMLTr1y1XMvmKFsgHlF4CclLjHV38MsD
9O5F8aoDMLQNzYyjoUClivPRrLZyk4RXTSts6gwfE9tK09mZxsG6fZjKqwW809golvOZKegNO0S/
mj8SA3GzNZ6FBzHxvEMHG/ZEGR130TIqL5SjCGdEPt8Bj0n3GABFnXhMtMC+5J7JZ7GMnQlwfhEx
KEiowuUgrQWuIvRfXDiKhaNK4eFwbEPk58LIpkRBKLxjmankMqywppushhk+FotSsSgXcyH7sbTC
5nVqrzFggN1AH0ozfFFF7XvUqdKpLT2xpxE2Fok6eUE7wAK0aJWyRE46Q3QLdoOrrrRIqepbaDqR
hJyQ4WhY+irwYUctv9J4jgtGRcE0PMFzv/EMHPzmYTH8YrUH2MXqmuGKyw6bXTHsDsDRBR46DsRU
YBJWimKlnhsTe0LuuKCWtN2AZdkpuvdW8rArK3oLxDG4DXCJaLFcK9m46Qkbem5hslrDP0jpghsR
cTyjmJ4oSnEzeoHvMCiZLO1tOA2mdaJBJWQjfDZEqSy0NB6l8uiwvqa28tlxcxvwAiG9UnHayvcA
mVkmVH01Z0xoy+/lGKjYGhCX+a8gospvJWyVIJVgEUqd4c/p8ij5YEtZDf6kSRrrI6mdv1u/ozAz
wAziHyFMHCHWvjYqmS3WEb0qn+JZzY8a8pE8RfixLR8LkiN0TOQQHhp+wo9klBma9d9XPjjWzfDa
68cpjCwp/+bC33SAT7V7hZBlje5FsmMlNaP+ONrkxffvOjwm2dXh2fUH9q9HkejI6HrxbP0YS0fr
D7zwwvo5WKrt2w8Nz8J7ZlIxKNbv0CtL9TKl9x6Gk+OO/Y4ZXirg5YahRFDHU54r7TEsxRd0h7bt
G57FhV7vZdmpxRBIrm5cIgD5O0t13hyeRTQ0hUejxx2io1EcMCpkCAOGU4gveeqEqiASMLh+9mJL
SUz5xcv7xizg79zVeHV0PbChvpUQTKVgJ8O/2HVwMLk5olUzM6U+SNte/nV0MJmyRvbs26nVV7hE
XyXGZb7A0yoZmVe9etBCD1h7/3PAUi9KOOwhLHj78rXlO7eGZykukJEtZFwkKi4YNCzs4+64GBBM
wV1RqY78GtdAHorKavwWvIvDLHFTfuapA1IjPgO5iB+k5PLx/XZzzFG+Ds/ao+tNTBF3pVhVCrhc
jZgAYCmU1x7mhPoLpYgnUIqpbIUzQ80ZKmE6irgMC+dyaaCo/1zpMAND1kHn+Iz/Cs99mIFtuGD7
quMjeAhzB43nOXdg57bt3jJw3PK7Q4JD0UbJj7jAi8SCMB4rhRTOxNv5p0Ga/cFLsvUJPMXQDxq+
To0m03xasTrEoNQUqkc0s7ZC5OMl3KwaFIpKC5dddLT9bMFTtLaQ5hsb1e0x8clokRWP0SiD1bXt
hibprC35aiP1i1YrgRDc912hvJpFMToYCr3vBEVGiTSCEC871ccp9dR2J1qLgE2VUUYXADQLwajX
CM1ZXlHaXQvFHJKuQTjgnhOLT/jzeZ6iJlNY3oe8i6fV6BwUVWnQbPzUIQAqjd/phAkHnjJ0D26s
HbpIZCbUiBhEscMdg3MHIpZfMcwk6oDPYvlWudYIzwq+NSPsWDHWqbMGfW5wU9HhPj2W6RyaqVIw
o2wjVyxyL7HveYzdljKaB3n5bOawh2UL/4og9MQfQAIZ8/IniwDUOf7PUHJo46CI/zOQ7N+48d8S
ycEUFP9X/J9/wGct8X+GkD1e/suD9t3PDFeIFCqTAv3cpnvIO+yksPLwh5Xvr6rRf9ZFrVQiNdT+
27fJ1NLlU9bSn75+dPdLr+VRONsoZqMV2PjA4DeayQgJo+0TX7bvn7dGfvmS1T73/qMHVxePX6Rq
fwOomLwGHv5wbnH+1vL1++3j55YuLqxe+COIS+zZ9+jOzcWFWyKYyfH33Le3rmiGotfOLJ16ywq3
b/1t9Y3z8ZXvTqzO/37PgYMj4mv7zu32lSsRawNQGKja/uTC6vHr1p6DAIm1/3jLgJeGGCHnzpeP
7mDGrdVjHzx6eBXgWeFdE8hG4v1jamDS+lX2iG3t/hXZXL51avnWezASYZNKcUetcHwqW4+XiuOY
FkZuVgqmgz6hatKkle+vU3y8axyTFL2ub368/BGIlDdA5Fg6Ow+gd+84KGZx5caZpa8Xlt+5t/qn
j8jC85b180QskbBWvvik/f0tjtNqhWUo3CI2+O/W5sTSe5/CtJG59hVyjf+SVkC6o95+0H54mRDo
qQXqEd9b9RKGxBM+RRxFqDlTg+mQkYO2VWb+J6P6iF4ATYV+okEI/rGeAVi/zaatXQOJ1Lp1e3ft
3L3rEGXtIyY4YG1D6/btOrwtM/Kb/TvcsugV7paLYjBUUfjFAy8dGskcBMD7DuynYEIb+2Et1617
xrTXDJtrceELcnd9g8JGfYP213FrpIYxFGiX8G6zwi+N7IxPVlvANhw+8MvfHMi8vC9zaNvhXSOs
9RolWwy2wRXmt/SHDHBlmKIy8C6YDwNjJqatMAqWdjkLohxGPp6E+g1oVvwQMXByA/koyp75bD0f
TQE/EU7EkqnkQJ8FgxzEmzpDuQEulxpIbcRyycTAZmO5TVxuYNMgwUslNm80lksOccHNGxObsCDG
rlELThYnJnO1loTXvzGZonaHEr5iZbssiw31o+U0NLtxSCnmH21/YpBHO7DJVEwOdiiZ4MFuHjIV
E40OplJULJXcnHKK9RvmLrWJhprYnBw0lpNzN7iRBpHc1J9wyxmWYkiA27TRVExC29zP0DZvdKck
ZRorTXBi06ZNpmLuWGldkxs3OlNSSRnQKcV9G9icNBVzhjA4JIaQMhVzhiAWf/OQM3F2Klou5upV
LpFIMhYlEv2blBLebiU2ifZSgxtNxUS3kgLZEoPJAVMxiZMDPBeJzZvRxGoO6UMHksCBUL+U5/K9
PQfJ5N0b8Uo5jq2wSm4i6+AN0wdn/4cmpfNFZjxbQnVSPjMxninjtCDeAl6KzzMWEBugQruL26FZ
ABdYv1C3bQ4wn7YwflefqL/8+tWlCxcdFkGa739j4WEeCA0Byf4Ae9qn98blBrhTVpgncOVj4DA+
XnlwP9K5m+Vx6mZyIOEADuwm/bghXDpozq3wvu3xRnATCN3p+8AmY98RQue+1/KZRkNdllRiwFkW
9eNbIitcA+rQyFukVv5c2pWL9MVwlLgtmFY/JQLXUA8E7irvgdRL3D6K1nfZUqZYy4C012rYcFiI
FRvs03rInCCwfhYzansOTg3wOcYnm+gRGhkXcwivVWmh6lvCSyb6PGN2mEnr0V1Mm8heIuxfHAB9
Gpi8zMR0Bk1cAnoqoas8YVjSDKt95w4AZExZ+vOHwDtSS8SwDcaFDVrIJs4y06wemalmUN83Me5M
rKcZkRZWRG8UW1plVa3wwbpdLrbK1uGiXZdkAkcGqx1xY2z9L4sulQFhJ4OcVRj50scbEXCoUERn
V2OH+K+eUKIQEjGZscV8Fvi5iWp1omTHKPA3IHgctc6tpr1PvI9PJeOzomdzntQs4iZkeDYkS0df
KGWnRIpkghtSDBc8ds6e7sJPWhP43UdcOEbWSMYGafLrxsmvy8nP22hAEw5cP9PqOFkJuqwPWZLj
PQzFslKXYLyYN9qsKpZUHAYhLurLGCzcDFbH3CeUhTM6TsGv3CZbNZwDvA+rVvINbplY2wDzYtE2
Vws5SjbNyNhnki+NhzEBYiwheOcw1HGsYxNjiqWomLnwyxgxjnC7z9pTydtH6btHMet1sybpwBme
Q0+bR9ki3OOIjibGRD1FkCKMSoBSNsmZInkqRzs5fmrp3a9AZtUEYfYMskpVDMJbzR2hXN1TNmAd
5l69+AnAjjgukro7d8DECsgh13dC+rY70yUshkdT6THtSiCUDknpDot09WzI5uw+yjerx9oBMGgf
qBfEhDX4V8Nw0a4oMIwoxtkVRUklIzpPToj89DhH8DjnR58q1sfrvtTovt7mqiW2HWg0g0ICYREy
z96swzK64jguyqgKxpqjm8YieHyQQWK52LQIW7R6Ai1drPSD9SKj6p2ct5uoqqaIQsTcTHSMiqA6
CU1RkColsMQE+pWyTWgYZqSQofv5hvWcRb8KdbQfUsw+n7P6lf2lbMekSEM6MR7p6UwZkJuLkwbO
MHOGp4pju8+y8rbKzJizxdTsC2En30JEbB+ZfUZ43rVvXSGVmKq5iu85GCfewROhCnVDFL9KbjJ/
xDhd3RDpQKXc81qv01sYCvzg0QQLQ1cLOEFhxfVdwdZigzKdw9yFsUYfTVvnKBRYzksfDSeLCQdn
5zwI2KoQyZ+c7rhmvATabKNGkdZKuA/rC7R0/ET7w695SaV67gupPf0DeRZfdVatff5C+8F7ctUY
j5AM+bCKLzsoqTw95pRYqqpFpvaS648ksKy6vGSnMwTA5YBCcv7jAlCUATl1qDxXjNUFWYwTWRyN
JscoZB5DZZsRj9qFe9LIoL7H03Hx1D04ZbFigy4H1Ssi2y7XgvotLHEw6ZwoWMQU2kBQX9i2d2QX
sCItvBdXqaTTHwcyUOzDh17aFeIbtdfYrEvt7WsURgqnN2zqBL8OmKDgCmLSPHJ5dFxMigwHnce+
urJgVMpVZLBTburnS26AThNcCP6bpb8VeByRDbIEx6vDScEAtmfEznMettsXtxaS1gwRYCScvsri
taxvoPkRF5aSbM4HSCSWw8lH2R9HrfQ6YGpopAm1CTfzWVBDWmo5bA5k+MdobTLbyDjCJgY3qFZL
WmNaAVgdvs51KwtZMqiqeK1U1Kicg+g6cUgDqig2za+xmSz+UZ7KXckRP8Lip+pF4uJF2p0X73u5
9GkNUbylhD7H+e5rxV2OtHcJlbL6bKb16feUk1OXVudZKYPbVJBdOQf8y+OuOFXOoI68xEn8wrrC
m44QMXVO6BSRb1gXKijYh1sVGVaP0t3pWjWPanM03dAKjKr1XVsMgQtQQaGshKTVvFDSL13+Yvni
vdWzf6FQmN+jqmD+NgcZA/6eT6+Vh394dP8+nzwep7Vo+JU8282rPWAcnuKwYrjHXJ811WltE4tz
nJKbSmMIkcRQYiP2DGiXVEYkRdSz+QWMRLDwporozPURkOdII9vvG2wyloj0WQPSeolwqAwc9SQs
HEXsyVenK+HJ6bTn7PewA3zDwWtBxHhyelTZCDztRAhZnnNey30wxvOSy9ageZR8YsKTmRWRypOm
t0SBWjSTHRc7HMgTGEHF0cmOButiXVwBmauelQSYJFPmhJ1RyJSf0S6AXSXtWMQDnRJ9mmDr2T57
aoH0q0oL7iQqI+k2CVIF7E6DnHmnw91ASE2ssNwuuUslztcelkfTwxoBrWWx/TpXCVI1uenYGV0l
OxZwsACIbA5TaZPaljcig8Xdpp4njqZd+O3xb08pFwnUsk0DPE6+6WsV+HGJBRus4HqklhXCYlBF
lBU9d6191pCH/MsEF5kcEBF0J7NrVaCKleo0xdDShVkgte991L75PqY/b3/1+/aJTznGcPuTaxSE
6gxIB49+uLx06i143j51D8Nh6ZaTcbtVysZQUbK48LrFF8rVCbwoJtavVcMErUKGXPr99fatDwS5
qeSLIC/ZeryVUABwNdJ8QBtaER2KEtFIDdUDx0WpyJoVmB1HlUNxLtz+adobb26GSA9ajLLk6ZRw
FxQaJGyKDAKNJDcmxMfagrW3OD01S5/KOMpNkzIkMMSIVwqVkCQqkaRXsvMTdj3TqqD2ws7rmGSS
S/3zpJgd9CbbKxX+QYI9u3vSXmQ/Unz3VKV9xnvelCgwBu5T7jUrb0VANq8CmHkUFFhoB4gDTEDi
YwwAwZnFFSOarlkhliIeF14JKttH6xG8k3AVmqVklQ4u5csbThekMTWThJbLHHoxmNJeK+Y/mWqh
0LCbAk4isFilSpC05BRiWf3esK0KJUPmoCAaTHqP6WRqTtAQj2Zcmf6oHHzE6xUmLlBMvab3dGw7
R1bHUnQYdCyhnFVB5fCGMeCVvCUMei+u98SlXsBbQ2XVW1XkXIMJlR5ynhWRlyNp/arFty4q4rkL
4SlWQrcZDEfUY1F5/aBnO6H33TClQ9X/fSjQZZHF4vrSyYhs2Bm5q7I5iiBB4qySl8ZhZBrZKdt3
+vBvn1DE9LZTMhT1DDKmQcH7x2yzWgbZnHMhaYeQYonOXehiUO7kUBKDgcFCS6xfQnOz8YkwUyXv
UDAwUy4t40f65T+MKUnzx+J7xDlzoZonLqdI4Y5fJyn8FBaJW/1DCSnC5VF0DhQ9RboZ6uaoAU8p
yHQ4Xx7VmO4xP5caAWYeeuAH5yC0C8qRftYAxoP1LjCde+8CEudQTK3Lo4hm1JOAwMMXlTFEoVFX
9ox5WEMBSOw+gqHINyYDkDG9b7IJqSca8/dS3b/eFrxGIBI64ycGZxd7zWHwdC9ixMUMBoqvF/O2
Fym9RQXhVsqj4YKnkGBq3DKE895SkrIq5Xx963RFsnz+QfvydSG+oEwDks0tceOx8LZitX2NLZ4x
auTvv2nfPtk+f27p/Q85iv3K598sf/sVhWv9s7QVf3vl4TuL8xfl9QjyW8znU1gxYvBZsYRvxM0B
q34EeyaUqtOktHGGx0ut/GzQZYlb23BDxOwgWSB4Zx7B+Z95YWqHrc5+MrNjtEIA0J411MfpeSkU
Ta06HLRiqoJu/8lYwbPuOmzfa6FpJhkCSTlZVuOhEQ4Jk+WQYkoCBFBNuUWIj0x5kMQT8ew1vAaj
UqOSuXS1NXj+Ke+9PM/YOqfkM1b71J/al/7MmMeCdvv0OYxgigGV58+KnEAUipyM668sXb6C9u/z
Z1HviFexX1lJC0BQRvo/qLd9Do6vXD/16M6bKrXCxefuiQuvwJO5zzIFooXiVNZBD54DBqaSSjL3
9Ei5ZpLqqhXlJ/jI7HN7gFTJORE9Oc3clR3tMEInMZC2Kp9SnGXOIzwsbO7+fvJtx9+BolQvfXJ5
+cqntDpX8Ir89DlciIV7MlvtNbJxe3v5I7TNY0JidAVxVqr95ofogqGsFCINT6tjNoQp9GCveyTM
uj2VQSZW3h859bxMMN0eua9VVppeacjugHZkOICvG5FJjGdwKrPLi+8rvEEp7ucpeq3kcA69VvDw
CD1UE0d1DyXVc7eH4gobbSit/9JwQJVCuKa11ZsmAj8S6x1O3ElrM+srix+PQKUjkPquz0U0r6jr
wEK/eAnJKR1QVherWP3JFKXToA2h0dzWeW6VeGxeeI6o1oe3op2Dj2qgVT0Gg9a3hquL9VX13HYi
K6c9GvPXm/PjkH9ZlWPGfTga7U+klVMGPz5dkbsyQdoi+ZnI1nDu5SVJgAJEwYueqbiAbKLhGgxx
oPpxV1EXAEX0z2GPigIq2ruywC0eLPVTmS5KAyrTBUQX5QGV6UmB4JbspERwS3VXJFDZYGUCve6i
UKAywUoF/MwZj3MfT0XCrVSy4ucZixl/73E8f6v90XvtUye9vL9+8hI2IzL0dpxqZ2a+ad4uvMUc
yMo+kWygSN1w6dv2g7OUOONzyYZv5UNAQSg0gG1/+G37rVOL87cf3Tm38t03NKqFlY8vt2+dNfMQ
hvNjmBgv0n47bfEI9GPFGRWXWqc2IN75jiJWOoi3mt5BftBWAfluj82CgT4SzZQmIGM6jelFiyE/
OYqkIpqsKxK2WyAPe8lau2JDASAurNeiz1BqN53W16S+cCGQZY8i+pv9VcaMdXHHYvPdNQcRo1JC
mBvFEjoJl0y/ioGkoWDsMJZVaR+V5bUzlg1QTvFiBtfQ9U9i5YKLm/RMtGBdVT24KMZCPpUNL4H/
APTOnRS9OjJKmMfXP8EMTp9ePzg/K4/gDGvA4Ewr4AcaxPAzaN9iKaCVpQoA6xEJBEjfiiowfesZ
ANkoOwj4TVOPnaX3A9SkCoZRNIHQEcMPxy9zMDAde5hDPWo+xnRO2NVwHM3k7RLdpQqzGKGziUpw
tPXFw63DTiO09fmxejw48HwHxMS405JTSDOH9xAne4JMQ0RJzUDE5Hw2Ztxx7j2WO62q/sJ9706r
bLMTQH2hDBC9K2VPGJbdWZMx35p5BJcNzpwZwBj71EECdXq0Toej4wmC8qyvUkzhisYUmwr8dLrL
8bk8jLeKpXym0SqXs/UZ57YFZQTis0TiAnHla7M2IptrtlC9U0OuEIZlVibzzYFyd11sVE2qadaA
KlfTHcB5L7k7FHWolEm97pZwqY2xXGd/AHN8jVusg1q9em7x+L3VC2fa184svfcpfF9euLt06aFw
sz5+ytWCA3v8lwft2yc5EEdnJTe9EuuFW1m/Sxh2uOOfXDeLCmll1TQ9N3K4gwm8IdOKwO/BhIcs
SSlDM05wt5H6WGvbiwq+9pPUvq8YPEuiuY+5Fz4rCrcn3ldab7x4rtMuo79V2RL5AQGziM0Pe4BI
z7LRdDIBPHno2d9Eny1Hn82HgpUVflORMRWFyke4nbJHb7AWPy4xYC8N8E2/r8BWf5LV7HRGMD55
l24yagMHprzlpTBrmwPMVsYcfzCG6+0PGpmqTaBCqSt8snchlMDdz5sf9rn181kfTYylCnMgN153
/IOs8Kxc7gItw3q5oNazL6af3bc+MhcJ9UjEqdgzmkMYRTqgPJveSAJLp8+ApMue/yCz8lXbOrGO
rtOFuoDoqOFxlVBeKy55XdyUOjXiyVFFdTVDY91S2HkR8YPu1k1fA6q1saEZ97XSWCd7B49LndHk
gXDKa/bg9atTLB+4wz1bPtCGEj6WpjOBT3LTce83ejAZQnS1RGwGXdN1vp/DEkDgnf2vXpVpZ0If
G6yJFVGpsbGuj5L3sT2cqM+UwlzTTFDk9do6Sbpk20qAZuZGPeKeu/wb3BIGCS64nCuOBZfxilfG
klJUMr7UhCBjCZXR5QKK1Yq4sHIUce4UbRCzLQ0jMVIjys6eCtqSRi3loGU0Ek0bZjxYiPaNopto
3LGCV+jtWNgsxwZV0SXVoFIGOTSoqF/qEAtGf55MF9iLDlAqSJxm6qgfKY+6Jvhj8KAHxdmGLvqx
jooxwS6Li2jqi68P4a6mQWabI7eRp9nHzYm8wHKl189ZqYFYAv5sdpR9z3B8PorORFGEKEgjWixc
fGvl+impYFc4QsEJqqTOzy+Sit1DRxX7ZF0Dz9XtCvZWbWgD9A06u2loICFM37IzDTiRCk11v4fd
6lGCCdwLVcEpEWNcuoVhamCcS+9+hSr3+Vt8qc8heFb+co+jSrC5xuKxeS6//O07xP1gjrz2+dsr
x3/gED2S/mQKxaO2cZrDbk95zkX47FJ2hmLzc05Ejcxp5Cyqg49IebkIzBw7FBEOitqJZJ+6T6JK
Xzzt4iZ1ZtDbm7i3BTl7HAWKOMM4h7JEUTMgBtXi/J0ltNpCAwt52XGLkWz59rHlb18HRpfgciu0
/QFZ/ap3sc11dToqz8OIvXg3gRH1hjZGNETuEGjSCicR06Xvn7O0Il7hqU+d0CB2LtugfIajboLo
SZg41FHByqKrAeYCTfVZA8DvA0cB31IDigAsJhLT56n1xMaTpXCZqEyYtmVULRvxFhaEmH1GHPjk
57ipB7UaTtD/b1Ni3/b4pAMyVwXmkudeAahg0gbZxedU9N6g9MU9QeWsma0WQox5YnB4ne7+8ppl
E1EV9Mt1zBJ99d/1KxWAyfNVgL7DY2+dQrHZwOMBeDl0g5BlPZK+Yisd6BQ9ma3np7N1NhEI9pKA
r529LMzt+sVXOT6HL9JNGILdL7gaP+pQR/hiBHGy9LoPo1n53OHUZhQDC4PjnLpOLtNHC6WbiYQ0
suiOXX3qacF9p7aik1dTS3RM13JNpwrm/U0mxBHjdDKuLVSETFAS5Bacinj1Sag8d45nv7G9NiTJ
lnpGI4uqY3E4WNMwZIUOVjo9mug4oALNc9ZumxPC3WBw6iHGTpsPeqJPBpUU7KIo6zJheDiYijpg
dX4twFVEFtCxzSGIhv74ampY55JSw1rxJAu6amzZJbp91mDnms6UeGtCyz7/Ux8J9XCNPjDiuaGm
foqjugkG3NCA6EV6h6HOpIdZ8NJ01ZXFkSH8aKZb5qi47BO2g1DPY7PjgWESx4MgKTY9JiiKsB4E
wWfvY4LjE+gN0ByLIA8AR8431NHNhDwVdR2AobZmQOSprKkHgutOeOlRU7snNNXkreLsSmRJ/DC0
K/uIYwMTyHg4W80MTjOZDgKn4i+JM37cdfT58EpXALsafb6QiVFAQu9VgM/NEW0+HwscVPQBc+Qd
ZwKcJwaiZ5BHXPtM/7vuEAQn2RUSTD8FZ8P5dzoYCV4Lh6tFqgOAnd9m17lSsYFZR9BD19GyC4Nc
WagPZIpIJDKaTiXGdN+5XnIhYTBCkYoHhRAs1iH9iqrAjTxGMpWG52Iw4mmqEOJwjo9+eLj8znWQ
69LWzzEDmMMtrR9LxwYKc1YYxD7LfQO0G98kC3PtkydxS4C4vXrjfVFbY9WwXKowF/I3/ejem37L
fQFCYbCcLqjPlS2+fiw+lOC+nDoJXeGAtpZa2uF/MF/Wvu0RQ2c4ZDBHtJbDyFKWNfhi4C1Er+KT
1u/c4MCOMsILwXTSi4mJL10+FfqHZrUp56K1bMUuRVvF2GSzXHoKIH2fjvlfkoMDQwNO/pd++D/m
fxkcGvxX/pd/xGfLz3Ye2HH4Nwd3Wbj6W9dtwT9WKYuxHl7NhvCBnc3DH7y/s3IgHoO8KcNAyMeI
qMOUspnSPVFYUqRDoelivjk5nLenijk7Sj/6hBtQtAGnkD2cRBjNYrNkb/37B1eN+UZ3VMuYHcLa
gSm461viXHrdlkZzBv+mMWgcHq7R6PhE+pkEUPZk9vloFIgjhldNP5NMJjelcvAkB6I9/BxMFvo3
iZ8p+J1NbRzYCL/Hq/W8XU8/A0jYPzj0PEEsAER7k20XsH4Zhfb0M5v7swM5BJDN5TB37zP9m8bz
BXwAhMWuAIBUbnDQxgLlcQRYGNxsJ8afx5xtUN0uDMAHftVa9VoJ+pfdNDhY2Pj8url1z82OV49i
SmNM08vdgV4dnVs3Xs3PzJbheChW0onnx7O5IxN0JqansvUwjjvyfK5aqtbF7wL8LsASRAvZcrE0
k4Zzp2mXYYf3UQI8O8oP+jCxedW2XtoT6jtUHa82q32h/fCvNZKtNKxfHAz1NeBLtGHXiwWGR9mW
kwO1o89jHNzopF2cmGymk7FB6GKr2axWYHUx+lrDxmxjfRivNwvs+yxWThcrkwCpKXoqfs2tiwE1
HM/WZ2vVRpHCdjTwjJp5Hh7DWF+L4pF2FI7X54H9RRYgXSjZR5/Hf6LT9Wwtjf88ny0VJyrRIgyq
kc4Rnjz/KmzsYmEmKnAx3QAu3o6O281pWKTnJ6BmMgUDqWXzGNiEflipBDxRprc+MZ4NJ5N9yaG+
/lRfbHMqQm/z9WoNk1BDM+nxUqsOEnLtKLySKwYzUU4nAV6jWirmLbFI9DYCAx7HKNSz2nAM/ace
Yn9o5qd5qjclEupKDNWOIrwsHOcOvGKF1qYT2CFl3P3QTWpG9L6ezRdbjfTmzZtl09xUytOTjQkD
ItKWkhPRaQawx7HqkVnvXPcP9CU3b+zbPNAXSw44M8oY4y0wMCix/pmBbN7elHAAT2frFR/o1MBg
X3JwUx8sZwBstYQCvDA+XkgNOMDtet0Pu39z39Am/C8ItFtAhbxpY3JjEiBXslM6PshVQs9aED2m
o0fT2Vaz6mJrwoCtPMuC7vWOjtC4xbt3dnoScCVKOyVdqdLOki1uQjwZ8OGJgjpKExQcupbFO321
g+pjlV4RYYVZAbYentWqFPtewzaQsZ6n2kwiYsnBhtbz9CTO1KwRIX20UasZY1W5uWrKXapCQV9W
LsRHAELEyQISfZRPuXQSxEKYGUmzLX31NonVs7AQksDsuLP+lWrFnsMnsmfyBYWuhsIT9aJLPfAH
k4oBgjQxMIuPorDl4T0sJvS2Va400nW7ZqO9E/QDSFezr1ysoOiUwm70JQv1CA5ion+NtTdrtVNr
q01T5NTG+Q5awM4ExYuSAypZZxKJYKxJIOH8pd85TK2E5ZI2pnSD8LMbce5+uGyido/UirMu6NRQ
EDmH8RSBwYxWWmU4FXNpWP5WKVvH34jojdb4rGHD6OSZKFR9VhzKmwJIujLDzyTGk8lUyiEy6cli
HsRHgbRRPIA3SbBbizoePi/P/kTi2W7t4HkEY5nA9zBZYeDQ7Ik+bQOJX8RARSLqVqftZMUGGtwP
ou3Qma7gBdfVJ/gtxLB6dXp2jUyEu5LjzcqsRKqNSAv7/RNsIoUeTO1IZVzurQspVBYeu+GnjNBb
QRIlm1LHyhUQfMNJKBPhMjEQeNHky7/vxLp0oHmSMiYGMFungKcf6eqimiCJNw6g1EAyJQB5j3DR
NDLU5k7xGwEqNZQcSEhQngOby9ftvBEOPXdpvgDRKDtrD8TF8rNGc+vMjK9ht62Jlm1WSBmdwFDN
f5xR2+lCNddqiB6IH7If/HO22qKcGHTEdD7NytVKdVYVIVrFKD4jOtc38sI++B49ZE8gkerbZ1dK
1b4d1QqMJ9voc8oh3aWHNkoxkjANENviMDYzzNhoEzWUyCYH1kj0Ex5e/vnA3vs76uVzPcLN4PMq
X1Sr20Qznp+GDkTpdiJN/0bxAYy5VJ2IIs7pTB49JqzW2Up6DttG52Tpab5Ylo83D2T7xzfNrWui
AnRWsBgK6cX8ztlaw07LLx4SATUn+5p5B4s3e7j+zkzi84hHUSKPadSwPg+LB0IaCPH8rAznRsnG
NgJPKTPx4lOrWc02mq78R2Yyz9d59vkY487hdykPDiaed5ktRilNksNz34siKc/xlxxK9Q8E4plL
AUEkn8zm4XxkXsHqx3+IrU/04f9iwNGr3Jt3xLQP8rwJNDzfCARBaz+fbUza/g74RuEMFVkdZXH4
1HLaK06ozMcmD/OxGdaiZDehAmG2IG7Pm0i9upfU7V1DQdjAj66JhxxwuEBH5pWg8Sy2Stlxu+Th
Pjwb1oB1gokRuDPggcnUWnnAZFPZWch1gahyRN1skoINKRwi90dhmYjh/D9lO1/Mhl0UHcJRRmaB
R+4L5rJhEuYcdYgq6dFGYRFDxfK5uXVb4kINtiUu9HSoKxJaO7tu5YDQNYZDDDS0dZ1lbckXp+Rj
0kTQU3gOw630rISjwm49q5inRoBqZkvNyZDTAIrMVvVIaOvf3ztvrVy/u3Th5qM7N2OxmAtiSxx6
5O0Z8GqyX1kCDsdwFDdPFDWM2VLImqzbheFQ3G2qWbEaZUtwNCGL5mU4pG1M2iqYnIytX+hhaOt/
Xzn/IWXdWzz+J5F45fiNLfGsaXzFmmdsuB1CW/ccTFvRaDR4XopAID018TAIbV1+/eqju3dlkCmM
jYaQ2qdOarBYVlWHCicMDDdkVSu5UjF3ZDhUq07b9WqhsL86HY7AfJ+/Z728r33uGwy7dut0+8R1
bmNLnGEpM8+oY9fhG64AdpknOdoo2XYNpr1SsevmGe1Ry+I7X4wKF78uzkfbGIXHYc3e/sRJHH5V
5jL8Kzm4vIX/ysBdP94/ReaMX7Dvy4/3T9MsX1mcv+1EksJYUBiT7iJMzlbr78feWUdoF4BhgM1y
Kkz4JGkBHpTIswXg1+L8DbSrXDgDHXRTeB+/t3Th4uobf1i+9PHKZxegs4SGYp3WbUG1hegMfA0x
dmXHG2JWNCRh7UGIYiRHodBwCHku1NFjj/74JvTmmLxr+3Tx+GWan9MaegiALgTpKYjT/5XFXfVn
fGevRR5CZ3jlVqlZRGgXPv3xznnr0Z3P2qfeU5fRCi9dPtb+5NpA+/xXkc6wBKtJfbtnLS58Qxjx
A2cg/fH+yaU/nnv0w+XOMJB6IY7995VLV7FDK2980f7+60cPb7UffE5XkyJfZteeFIowSX//4CIB
ocCFK9dvYgSyhevSO+thZyCYsCc3iV35/S1rhH5YcWv5r19jjvjTp7qsE+zKVq1Bc/HActKvkjH4
cdoFJ8lcFgb1Fe8dF96WOKAWIhveMUpkwqOHkexn0ah1eNt2K5m2Dry869DLe3b9CugVvWrACQq7
QGJl1ME35xTKjgvLVEnbFYqPR6I1MSDe6O9QSnZewKvJ/q2Y94Mvqpd//4ZCbKtTUcwY4rTZaI2H
tkKfMVGIIKlA7/oVYJLmQU214pFaESs+6xxPonhjaoKKE3eg1aAnIQuHvL16dDiEyqVUImENDIWg
TagX2ChIJ3m75O1zVGta/9F5ciiDGKz1F1Z4585Dg9ahbfsi+hzVs+UoWkd6mny26xRBRe8UAV7C
P7u3e2dKZTSQ+dhS5JM8W2cogogyg5R4FiepuNUEROlzLpubtPVeH8zCYboDn6cN/VjLtL0os3h4
U1/rc0dZVh5r8rDmY86eM3XUOu9HZUIZ8lpnlGBh1hR9KMuf312cP/eks7m48AUSTCeZddxavfE+
ng13PxMWJm/8Ab1kDcxNw8UOyRMgS7BJ17sAN6HwP0wwD2fHw+vFMbUe2KD2yRMr113qFrw0yNLY
9Ya+OuiWkEp0mEBk3yu5GX362g8vL998h6av3LB+JxJQs1sCPu0ADy3XHWDEWsp50CUMrwbQezOn
aRNgQcmuJ83ZooEioQEPfEVznS6dieKItNGxoY4L63euuQ95UiaCEEZyMV7UYcKfMo0U5dveDoQU
H5RLv/90+bsP6Jw7TSzJ36zwL7JTWfXohO98nsLYoZ4LhJQr7m98Ut+6pTm59e/vv2sRFKwdPrgD
KsLTLc28vlI4bXD2V6KvQllBwJt5LLc1AMcd5M1VazO7SuH1TnXEXeJh3lHZDYYXh24ZeglM3dfK
KMNEw/68ePxSvHuPx+18HeTYJ+i0gPBY/XY5HMwaj0QXAJxun19ov/mh03Gnr5Iz6tpVVxY0EQn+
iv2VrNnbqxfOLM6f79Rr+KUjiVdmNSFxSkFiqkOHiSoL8kpMTkezU1B028u/jg4mU6oA2LVicxLO
g8MvHlxTpfFxOJUP7zhobd9+aE0VGcFpS6QGDTU7r4Y+RSQnoVJIWaZ6q/JSqVnPHm7Vx6skzX5w
1Xpp7+FD2/AMWT12pX0WhKMzwNa0T5xa+QKkN42b9pEenfh0JSV/P/81Mu4esWb1/b+sXL1EMsGZ
d4XAjjlaP6Fddt9DTDoQOKnl0pECK4gChlsDTbXdyxW8psDVWtI7xwc+KSEwFs3rV1lO0oYJUth7
H8EWSQ62T/lODAcgsf3FMnQMlR2ofdQOUzk4RSPpVd3xJQ4xRaQA6akd3wElg05+REsDx8CNtJVg
a1AagA+u/8H/5FqwwLt67GM4yJhzsEh7cYWxsPusoAfbY80+K3u7Tb/a1yQzNavzby7Of9M+BYLt
m7BLaGN8KfUJnSe7A9fbMzntcky1aphE7DDOTXgW3ckr+Uy5WEn3J+ZgsBv6ETfa975bffd7Pw15
fOhDDH3oMaCzZrB7E+urhcJ6bIVRhtdi5drHqxc/Mbal0nPaNUGEWFNKhnHPpw1EnnToLArbTd6L
0KuQhREChkOVFm7mkAWPQBIOoZ3+cCg1AN+mMJ7QcCg56JFXNva0sIZDXZsf7Af5cNAUbchXc60y
oDWa7e8q2fh1+8yePBz/Sp/XR2LUKZzL1fnPQTTp7TRRvvq4WjpWurK0xLeyrgkWceXhHzAxhqp0
QuXa98TJnVw8/iFRtIvEHp3qipkKr8N6LeJ1RBYNV5e1OH9HFY+cM0yVBOwpmLeGTmb52F15AAAe
SpW+d1bwi9AK0RQ52qNU2toH5/me6MiuQy/vOhSkQWL9oKI+MuiNTBMt1c3+udYUjXhu31g8Pq9q
HJnkLr/53dI381Y42T7/Ffq7UyqIa7zPrAFLrcCwuJqqZEFtBXviRwXzpLFSW4F5eXQXAzKwSCg1
B/r8B6hPYD1rAngvQr96nnktCoMpq0keojsmybgTWt6UxxKx6ZNbceZOnHF+Eo8o9N5qKUdM8b9r
n/5L+4c/os7KeQTEaOndr5yfQsWPjNk10l2K51LFiz+RbcdvdCmmDgHvx2giCbmi9BvnrMkXZ+5+
14bf645Xse3vf37XWrrwFcVOeN2v26b0NT+AiMNJR6zwSKnatFKLxy4PRIIQwblwDZnPTOdCE0ZE
96ZbNW36np1WeOXM1+2vzi9deKN98704xs+4+R40x4UVml6xp4E+hjCqRM6erJaAdRkOPXpwRiQZ
LE7ZwE/VpmrwL5CDVMioZgrsFa+xoqbcvT2oE2WoZjpTUuJMSQ45R8rQGntB2vhvCI++cVrnm2Cn
ebsC2wO265YqJZWUTaHxfgs25UH6S9cUIJbAGLiYr3i2hvcKB/EPFL5+cenuBaVwnBtda+//Qiv7
Ic0hM1vmMaB22TeCRqs+VYTvoa3yW1Dn5YKHtspvQSWzeTwoWnUo6nx9wlGuXvp46f0/tu9+FjS4
fLFQ8A2uUq2XcWj8N3BVbMDtQgvKyW9BJe1sA4gE/htUYpJ2P/77hANeOn9++Z17K9//afUSCF54
OmGOGsDS20E7ZCpv3CBDDtPl8lxr3SH7DhxGknH1+vInd9tvnQvco9WmkVTskKTiV9V6Kb/m3fk9
o3X72CdWePnzu0tfvj6M6mRkf44B3gf1pmHb3t54mg5UY/cmcxg4L7wUdhVjFBwJyTnqLv77ygfH
DFebQP6Z8P94/yTf/hqYTi/LvvXvx+5ZcHKuXD9l/QKZkuNvi5iO82eXT3++/NZJPDcxMYG1cfBZ
TJC08t2JxflTlMrg9cUF+HKSJftHD/+0cvP7xfl3KYPVA7r8Vln8NTBz/bDQB/aPHNi7K4iPk3ez
PXBy6gGqz4O42AVZmGJaSd3Lh56rXq+kos2ha1YiX7rEBDoZbcCa0UJOZisTgAN1u1C3G5N7qxMN
XEpnR3eVUjR8QKjbaEbCsBFJYUotrY/0rSdnbuTM/37hOysID3oUFDu1A8OQLf33lXdetxybg95b
s+v1ngdVrfGYPrT8ZicSwXR0M0ge0nq02nIvRRSL0tBWZD/xBvvtjsIIQCzAOdBtjyf4Ogm2WbnY
BJKP51cM46rD352cKDoceb4B0veOcj6s6nEU+oOzQL/MtzhocZ5OeogTIfCfWemNGchOfNp+85IV
JgrayM7Abv7j4sIfF+dvLM5fXZy/DRxXtWaNNG1iwejS2WrWGvB9IgvMEpz1Lov2f7KRznTLkab5
AOHBgxR8bP7Rw6veRdsSx3l8qnRTk1h/24I/OLnrKQsKRuLMZ2cIkd4/BgLyn2gOLi4unDGgU8+w
p2FuJsk0zs7WeT+c/cRauvgtUcKn0ADG6I1mSyWrUGo1JrmFtx9Y7fvft099B3S3ffP9JwIvV3y9
UIyP0IPDB0fgVFi68+XaYXfayrABJuwKD+K9uyg875hsVY7MWO1zb7YfvJ7CK8BHd8+0T59bfucK
nGY9tr4W0sVdyEiiIts30pU1n+yK5bD7QCh16XdXLa6y+4GFQVdo7/6WkekWj8N/94GPUq8jJRv/
Z2EatvCVR6QnA9luu8igFpuoZyvNA7VwAUND0B7iW0yUug8cfHTv/Ud3ft/ramnHmQTcxCDGIc+9
Y1zc5MkWrHCMGQ5OihTpsGDd+IyBtPXirm17g9VFwnzr6emLfAyIaxb24IxuHOZKkhgwa/XDE8uX
bknbhwts+BpZG2sSSKz1zVtvVV6kcTsLDef7OWFrC4wgnIhLl75duvBVjwd99UgQfGe937lmPbr3
JhLK+beYqulz8Xb71pWVq2cf68znNSS/KFfhKG/QtpqwxXzZ1rPVwB8vWx6N6/K7X7Xv3BGZRR0u
U9qxGO75lH5LTamDX0elI0n/JoPfS69yibHn125bqx+8A2Kix5YPrfvw6vJzxbzzS0XP1qn/v21l
cXezyiPANEQuUR29FRrB534XlXngPh8keeKFPbs7iBMF5X7r8aSJLtaZQLfGs0fENajfghKI2+L8
uTXuaFXYKEz4hA2Mlr+DhhYoa3ggYBKPYAj63Z1H+2PXARPJAQJ9eWAZt/oeWeHdL+3ZAMc6Xj4s
3GSbOFdr1Qn8hD3TQIXXbvq7b4fFSxabKZd6ql/OHSUGf9+OX8Pf7XUYF8ZpWisYTe1GP9BJq5SP
5pmfb/QOSdf38c+ea09n4UjMVydCW7Vr9V+JxxajnwmUHwt6kZsANSZa7sWJqzXudO7p21W6DjoA
69lpj0wD+N1g/avGr5CrjO6gQ/p1AfCpig8GCx9gvsUWcM9D4L6Z714Dc69L8C5U5xRUgGJu8A4C
tVmNw5Up1/gttHtaYDcGEEBuC6ozf80iIgRSyeqxY6vzD4W65tj88offLr2FJoWisIkPWZw/K7Dt
weftE8epl0+k5xlKWyO/2nN4x4tBdFlYZnWmy2s+oFX7d/ElpRmK8SiXzlxqPzhhhT0kw2vkJ/dI
YzqKQdtbDdYkdFEg6BWlN5/ZJcaLwK7mQtTS9rfXpIKSnsM6fra48B0igHB/glZbdcfrabIJ4l86
Hp+eno6Vi7l6tVEtNGO5ajleKlYAb2GjTWCUpsx4KVtx7YKN1h6dYaH/iSVN485h9vSvFpbfuU6K
zAtkY3MD+0o30tDdR/c+pYhrQomRNpvWKNPomR10m4iKz5Nbigx0NyjQdzlhlxBD1xcrgCClkpSy
21/9HgaF0e3Wwk0HmSDKRrxqOcRday+qboCesDVrjy15BWpPM8BtClXEO3+w2qc+9a8dErAvzq1c
v99jgz4PNL1J2BN4gYptLr9+tf3m39pnL/RuVtEDXXj7E+0e3om7h65cCwsqgVj68nVg6Fevoaqd
rUqhjJBKBcnWaETNZCWjO4Vv0hArGUOfNI0m0c3u30++nUosX3sbtkX75Akg44JUnX4IM01OOLdZ
aY2dJPqFHmg/3v/g/xbqRbuSj2K2nxjbt0QpFAQwFGkrlfi/gIf/lz1pqWDawmOJnsr4asXKVBGz
5vEL1JHygInVWLoDK/5w8djClnHNJjdFA3GnEubx2FlHf4FPjp3j26Cgqfzx/qlfZY/Y0Wol+otq
sUIubDSkHaVqK2+NTNqlkqVRCpIV+WBenL+OJAaEr4sLnJBg6c8fWluQNmy1U1EiT1vi9JPuOFID
Itg/ra7UpJwi6glI8ImoWs5FMYKtU1POxdK1M8u3T5Pr3zk+G6GfCmrWVJyo20aNriFwwZPZB/pi
PnlZqXEQuywY0kTOjsG3ht1s1cT4oJNBaKyuMnIfMt+Dlifk0Z03Vy++ZYU3kbtUxCL1wZXFhXlY
FVxVyz/Fj374K5wHzIl4/DGXPsfEEmINcgN5PHArebROHJBLER6glgBv228BDrxvDcSS1u4XX7P+
065YgxbfqpMwe5MFMOyT2EUrXzxcevdbffVOibuxIQb799OfWDwW9Ps8tmBa2zUwQBvT1vZtO375
0sER69+tg3tf2r1n/0gQLyRd8J4qM6SJguJKDP37XCril1S7GHZ7hVRdyATu0yimbufRbavkD5Za
cN4G3o71pGLi+1KGiYB+vH/GVTCZRmQ4n7yCeFfXDt2USeG/22+dcy2N4IDBzXHXNUWiO1tMPXNx
4TENj3BS12529DjIce1zy6MbWr51dfmtkz2Z7Bu1jV49vUQQ1NPzOUX80pcnYe9++eiHP+IxceK6
pxOwrYGDCuAH1rhuHi/WwHXz2KWtbcVqpYnHNxTTyIlCTTalrYOHdu3YM7LnwH5r+569e/fs3w10
Bb2orB2Hdu3cc9g6fAjITbC+W7pjB9AYwjUoErVz1Siq7JRbVFUJbpJeFM1Ah3BLWjSVQnJzImek
ZCp/3jFymseqTUdQoxQjPAaADl61XPdNQ4aj+VucrogsJr4hPei4UTBxZgwVFiETJ6iIGG7AlGcK
eXtoU9avNfX8zNH9bDdGQnc0GDLH6NzUg6+Bh1kgh08YnDh/A3E24KDq2Ttb+GBQPAucejWuuPD6
dAxlacIxmJDBTJZChwADjaG4fzgHrCLdb3bysiVoFFk7ihkHTD4QHudI4cgYJO8rADGDhe5q8u3r
mGoFZLWTVjj5c2sYk1H6vCrX4jRLu9/jeMT+ld4ZwwQ3fi9kHMuz1tJ3p1b+cq+HiapjWGDPNG01
+XHqHdfskREOGiVjh9boguz0wTezMmPb69bAYN9Qgqb4sSfVmBKPGsDMuI5088PF9puXOs0Wphgg
N4kOaOX3pYG2O45f5jXQIWuz4M1bl7ZwZhA2iT+dUReTPADJqEx4vLw5KSDFrXn8SAMibP/8LRHA
RI/fj/aLXnOtSKcZxhj9XfatTvh72bwE1O8mxr5V6AZ96qT1O5EpYPXYB48eXsWnCWuf0SffxVuM
5x8E18kdEI3qWQH40dLlU0FT/pO7SV97YPH1NGmBvuFrHY7Zwt7yVpgFOSvbKGajlWodWaNGM2kB
/cXEdBYPrgf3aY1XW/niL0j7qWnX2J9IOlp4xi0Qx8mARHJsdGhY4ZdGdkZ8D5nI9shvE4WSaYR6
ZeS8yz05HaVkaV04gk1BN5+9Ls8fT/SS+RAdGTVP1PkFJmfy5L3Fs7nWRdJTKuLFhJZV0VkH2UVh
jProLloeedZKyOL///aetTuqKsv5zK840hnvvVK5lURwNJBk5CHQLZIFOL1mZbKSStVNUp169b1V
SZii1iLQKCg0jtraCgoqtrSO2Hbbow2O/hdDBfhk/4TZj3POPfdRjwA9M70WtZRU3Xse+5yzzz77
dfY21gr+pwNu4/2r7bPXyOS1iSVU2Vo2uYJ9rBd51ZpKLyODevvGX+69fHH99C1mKk2e8vQtzvFx
cJKSkH7RfuXqnRtvmz616ydPGe3KvbZ+6nW8SfSHiyABKb0XWn2igjkHFuvIv9HRLgz9Gdqg1tcu
rq9dRQDWfoXKvf+zSAxfiP17JkX7zH+2v71497NXN748BTwfavfWbnDgCKAl5zEm2Wvn4RgCgnP1
g43PP0qz1XRePSWikHfU/mp1oeQJVjJyhE+P1FcnYWpe2Xjzi41zPCkX7rx56957H6IWifSYarWu
3PkQl5K5U23AMNWSt299fO8dNNZpfpT97TDUGA2Uh3j302vtr2+sn/oWdVZrn/A4b39z8u7LX2kT
XHxtui9D+n1xcn2PnDwMRZzdBl4btyWSBnKhR1fwU+fa185tXPqK3MLfdkz/VQzqma83MMJe9E5B
UPdqY1th7YbDS51Jj//t7tMjafbgqMyEe5dd97uPKFVJee+tV9tA297+GDPHwh9OawxDjY+DLCtq
GKiaeIiAnbq5cel7SZZPA40bFjjHY2JCELWLAkLcbdpsqql8Wl2Qxfyl4QXZhz+TsUBtX19U6BEH
mfNedod6WEE9jCyYhpvGcB9w/22ugqd7COxmzcmeMBOqrd109V4Gkq8igzCd6uS7K9BKG3OujRpq
pde6m0f65C4QsSIbq1bhxE22vlfCa0zVmlfhiHRvvm3QVJOmSYIWhi/JdZjTTTIiv3ldwHnX/vWt
Ttx9+8uPNz7/Sth3Ln119/v/ECNA1C+9n0bDk85w5NOadIaLHP5xTiXBq2hCYKpizWBLodLW4O1D
FSAJybDQXZmQJBuicr91ZEPSGJFNuMLtymLkPYzAp/hPCpAcavnol+Ixt+wK8n6xVh/fgjhWF/la
40AxqFf945TveueWklcXULF+WEbjg8eVRqm0U5aHTYsZ4AtibFx0uixfLMgL8qqSF+QxnR3WOQry
ZWXBDsTEhLAsx/U9OhTs7NTju8a3WtPZhYwoY0G7aT1ujVqP58q1nVbG2oXfS3X8Oo5fF+jrVvz6
y0YVf2y1tsKPnzz5zE6rNVWedpydW7bMNyqsAqVJsMsBtF4M9vn+GDv7YB4oCSIOq+Ptf6puOZjk
ySu5qOnbw/pIzMIeLMjnhLcu69L2oPCJM4W9AZm3ZGIBS4zCd04BZUXqSbUq1LEoSDC9pUsHGKqg
2qjbK8UKSCTuTL1OkIQ/cXK9uipmOzB98WbHLFTXWhmxfWRoyMHsUVtyaC0WeopytaJdy9UXM6Ja
qwdjzZYxO76HyQBzK7liXcx79fyiLMlJKpH4w1wUYUphcEGu7A1W/SJQXYtTHHK4WHjXtOS0DR6D
cwLWDtNLFfNEULOYuRDgc13XRgBcWevECYBEJmWEd/gKf7RoChg6DGSpwQNQXWzKdtw8+svRdNhN
z/er/qj106OHXxA1TEom6InVcqih4rz9GNasLjkCU6auiAqg/j4sYmPzLpUWJ06I2QPHjk2KgSaW
Zo+g1iw1IXODY2maXj2xYWAFdPanWdWI9suG5x8/Smawqv9sqWRbRq4Z2B4gw+zLwSDmYEnnXNrR
z8N2devVBTgSbIvDY8K0zbnYMWABpoIZGxujrgiubn1BWaOTOnRS79ZJ3QXyMjZmoTHB2hZ2AbNH
Kd3glY6lJ+RdOHl02vGC8ogLC/KluVgpFYlCFZKu5SmNzRexU9OjNQ4Z2yBloRSLJK7afS6MZBYA
CWnzhSseWZYoSZLh0IBYIkZA48WFHPQF81+szVXhhJ1wV/xi3TsG1MbuRmoNcgQ/Fr0KoTxTPItY
uE/ZEKqj9qL8qIKuKSED/r1iOU4UdQt+boWuC9nB8sLBQkbkfN8gCxjbtDPVpCp6d2FZ2D7QgFvy
Kgv1xV0jjtwz4U6GzY0bGcqUczXbXs4UcTpnB5p2MWuHVQeHHecJoGOtzEBz+3YxKA4BNXJlxvYM
/8it2kOZZSg35G6HHer+ogqvLcFEHIBxixil+sCxQ89Dj7O7atXScXTZEfOAr8hJVYj996tLwIlI
eq0ecIx2CilAGVfgkB1oAuitrSI7Phvb/EBj8WavQqXARvNnQJM4FV5byljKwxu+aiPptEYz2Hfj
ktjyzHc9r4o87apwvuHTCVHiUxmXwUKewTILUR5HKIXQ0ewHOPMxx+SBJhzldgBkwGltHTd/CXt0
oAmUN7ecm8Fo4K3Q8VtPviWhAnRAYMIFeGxsjPp3miL6gh/vNGBXEAbVsocgBkySYIgOnLI40lE1
ONGS54S5Hr5XgVNFEaU5WgdEz7kkMoIYBt3NuY2ggDlrZ1CBi3MHglZYaHGFyuBF/pWcT++brfC1
T29J9Rt/NVegd1rRGH9f57qkj1fvTHIe51GilizLibEpswMDTWhN5eaFb89h4gx7u9Oa3dlnu5i5
N9EumhbCpqGIbnoY0CI0dQ004R2l/O2jP23fS/QHp2Aohc2gihW5Ky2FseS18c1ZZLTsxRUXE47O
4C70ClTwxpWjP3sxUsqKGQwtpzd80hDWYZYjOYz1dIz0NdPKTpfSdBNx0SvMwFuzUWW/66NxZXeD
xpk75HRZ1HiEhoqwK+igj5alVS4JdWiZk11wdm5zkqAeVKs+j4nGPSkgSNTJCppQVi/MaOztZyK1
9a0TTABQ3Xd1HvAWWt76aDdif+s83nQbHHWZkpm8JU1zwt744teoq0oraKY5by32s40MY14SUpaH
uSedXr4lfnjpdbFx8+Ttmy/xK5kovp8pV+a4DtvCyMu9SfKjTHKdqY9qO0Z/EIdURGUoZ4cFjSTg
2aeGnEglw8AXaVynAsdE4P1sCmXyS4GbQBpF9PbdtBzhmB0c4y6nvleUNGYpxLJp2cIpT/gsHR9S
2s1Xd1dXu0m8UUcgS7FxNuDDat3PzaBlYeaZocJMAIxrZSHAbvCUGnLE+JjY4TCzwv10E3B7TaHy
rEmZQbJcGV4862vnYbWA5BNsxWotaJFLDxIR/RiFu8bCYq1RxzXMBuQfymo7qdn/3fraK2jMOrlm
mnjYmsM2SQye8s5NvOhmKOiV7vkdsrz9JYxjbj+Jd94lIMPbh6hb8kvFhB7os3g9tOCtfcKr2HmS
W4QVoksh3gIp1NQR0qcp4gO7RojcEl4JhOLuy0YqBCodohLe6kLVEVWcsv7lkGAFu7D3TL6YxUwC
IDjO0gKUgZMFFnsGlcQwDHpWDGaCWrU+YR2Ff61Ri2NdWS20P6hdO1eQzIXaB0QOkQLCOVVAvSgs
p4eTM52RYCQtchoKRgMCIfyN/tIzC3Ot/btheqnfbfLSHRANOx2AEyeGnG3hO7Xx9LsITVHAUm/5
HCbQqh+PgJzqjhaF2sBpO/R3J/ziOhh70+gHy3ftgw2TsamJ7xCjK0Tf1J7CSpH+2tfeunf6ujg4
uYxBEMMo69AjdLeYg8WvAyOXnynWiDmT5lEMdIhoijZq4tDgCG1fO3dwUth6T4qBIcQsAKBYi/Rp
Km9h3YW9j6g2oSEzeIxSkpjDogtc9YEhd3gku3+3HJV8azaMKXnIq33/z4Wtrhc44VDQp35mYQUH
wiiEUNo0drJh7sguOjSajcufyttBth6ErKw7nJYEl1im3FxgR/ne6vx84NVNoivYs2VYUl7clm6t
ESzaU1bMrirYetr++gYsIqmOEhw1Sogb517FOw9UNlEq7H/aYYLQk/WMOlQAPTfFPAKXZP6ppYwo
VuarGUGNkxCqQqpz6HYpdy45LfTJVDHdI+YrLoHNYKF6QVePWsuB1L5Apiob+nJMniTeKpdnwmsb
dZ6QvGtE4FE9ko0gJv12nyTpNJLCVV673H75JvtojIoUavrP/PDfMRt09MDrQunSKEumy2HpzPYh
gkbdLmLrDGis3gd4aCGmTU07tPTz6Ws970a4XwHSvhjZjrtMXedZX7u2vgan8kfra1+yiRq32azm
pGMtKF5bM+izISJ1xJN5SeXxoI0JdV0qMsKYdTsezpFWaNjzRZijYmUGPWBgtMn4+pwo7/IZ9gFX
l8Y+uf3f79z96DfS5YMITkpVDM41/sN754X0IH2dybqq1eqMw/rkhyEcRbGhGxup7eqag9S1Hn9c
PKZ+SOUOPDJlEUfE3o9FXu80IfkpKWu6wkHiaQgF1pAwwFetp0VB0ys4sk3dMVSO9LcHJNJeHbLU
avZJtWSn+D2tV3quuk2KvsYCoFhCZZSJkXdTf+JUaJKMbVF8KfWsgHb0C3fnanx3mpguJNVFo8le
EHrsVblMXq2aX3wCDf4JCd/6RW7wp5NWdwLdhJa6SGoceL5L9VU3IrP1dRashlqyyJkgxTE7pVji
GJA+bKlbiHYk2aQBhGoJN9zY1u2pSQnWzrfPvte+9P7d67+9d/6PMXs65yDES2zSpU/5Hq29Qf99
xgZ3vNf/xq/u/P6C6WhG9yxVuhIrzRwYN98gW1H3jzeV9lIb3NBuaLlZ+JPVxp+dCT0ra2PZIuc5
TWmQ9dwyLE5uwcvQvVMqlQSlkwdGaIio5Y6jUQdgYu6H9B4zmlKMCg4SFhIj5ulMza5RhggF4P62
2JNRsoRntM3T3JZGdbXtIy3oh2EjLUkXdBl2pIIyqA9HRJHDcvkFCEqwjYnnGzNaVrV2ygUydPp+
l0XKKnYODXvNsldfrBZGrcnDR48hswdkYRRtpbCNcbMW54/bEhin5fSQ202gNCGzpLQfxQvfldDI
NhkrfIUVzFreH9JI/FVuDCECG/NTSJsflYZQWStizhAFfpq06xRctuxEjCpUQ1sHzFfA3x2soYFj
BeV4z6/AAoMUhJx3++Jb7e/evv3NBRB7eilJOMlskmHEDLMDTeqkxVybtissdvd0UEl51fhB/iDK
9EKuTAvJ/IMltgkYMttnZ4JGGb2m3FypNFNdQm6lukScB0YZMBqKAtmlOqb/bZ+5fudPt+78+UuB
0so337BQRc3+8NYfxd3frd358ObdTzE6nhnTpP3dmY3fX7EiYwZ0pP7Ikg2Ct7kQmNXh2Cq+h7du
JB8ESlUAzWxa0t2Bpi7ue2UsjXrDWbInGMVHxeHnnutrEQulJN8vYetVPZJFJ9FIx2FpNXhiJMIY
SvuVv/SEP5Jep5OqzkyxY3YKHTbqXtDinDvyTrnxXoFN89sXJCqlTepU4EsaKPATqKuMTgXJ23mv
WLLjZZH3iE7M2f8CSBWiZbNiz+SLjFfap4ol8IILT1D64OzoxAuGRZjVGn8ShHjjabBYnK/bvUgt
pwNNMxVF+pQWnO4NLXdoCQgUvgLxkO7I20nh0+mjdZ21NNEFtIag0kvZjvY6sHTWVDiUwtlxwjk/
8uwhYy+XaZdjVFv/eG+Y/Fw5bcB2mW1f5bns8NDI9ijDiaI1FJDa9bQS+3f3MR0yn2pa97L3vpdO
5kdNM+lttikzaWoStMNHxfrpd2UmjVOfU5x5GTBwlGeFKnaYOJoWtWp7i8GSeQ4v0bqhzqE3hFgq
FeOXeLSo0MNVgt+8Sqzh62PsKlFrt9Y3tSwS1MS63HdjlMgVWowdyD6fxtFWkbY9TZoDivVD56bV
B0HRSV5T6DglemV9+ihPMRYMZ1it7yRnRxWPiwPFhcXBSd/LF1HiFJLxM9mRav1whTxvEAXYuQN4
5Ubes+1cJnDGxnPbArdKRTJDEe4Kqh7KrXatV86tzshUrbHKaHw+WqqFtaeGpifgW633DMkG09BE
j4ZxkCFs9YF7MjNsss2jz0+qBLGwoSXQEwp8V9abKQfbrHLAynJiPLI6V73V0ibQUXXCzZeqVZ+O
uEYNz0x9wIVnLJxSBc2eM9csDOFPv9spX3Wl/tUgzYKn0sx29EyRIncH5xLtS9JP9+mcic5O28U+
baas7erdIWxmIwhglEAN54KNtz8OYcWp7cjBhIEa1EYnZ0wMgJBDP0Xljuk4SSGb2o+Y8u5nXXhS
2KkE733eOEcjR0sbAJI2S0/qpYoVirj8SLsh80rVSoU92HsIk2GG2+RuY/FmdGTHjqd29Npj0ayz
ndrCG8gy8K0Yfmb4yREFudS4sTzH/p39dKiyxkY1bCvkOUxeqUzYLLlWwIl2UPP+9cqVD8W9Mxdu
f/8BmZWk792Ki0H8/XqOnCut3RhZpaXCzM7KVkcjPZLAi9hLId46dEnR4bDTDwQHeSN/Ucqu8t2Z
9bUPSLhkAArecjHvzWCACNTlJXuWgfHI/6pXX0SzshzIDsaZaC6lPt5Ml/Y0VVweRB2XhjPnpnGi
8HjH8AhJoJfPCJlZVxw9eGgvkVZ4MNJLGOLsukkUO3ZgUlpu4DVMSr7UKHiwnafKucJyMfCmSWNk
yV/YHRfteXpwZt6UDvfoDvO1mXy+n4ZSdxq0QH6dy3DowYaFQxIW3B7KwO4Ij3ytItlHIa1NTcdy
kCbsA0+A6iyOgN37gORysZ0ETUv5SW8gfKQAfIoNSx6pro2bRSpQyo7aqhhSUVLU/dBOoVFSMBf2
AFA6GHixflx7qxesCdR+jEZf8W2DCfwbf0Xc2QT/GbUs7VgbltL7KnnlVxj2Ts8tBlU5+OHhzPAz
TlhxSrcJvI7Tmhbqt1K1tfiCkKGn1pvOSiYAppDn66dvqTCyYZ7J9bUvSEVylc339P3S+qk3UE/N
d3hvnGvfeFdbyEkTjT0bgvQhSrXHAaYFXY0ydWpzCptqM5zT0KTQNdL0RH0ZDbfDxTltTijPAYum
fcWHM9CwG+TmvRnkGctzjnhCQG2nF8ccz9vYydVLp17CLWlC0Tq0G+PZwazgvV+p/IjCgkVsPFuZ
zWWMb2WpGJagxy0zv2JPkTyWFjIhpeA8bhPWP/aidkZWxNjeVNBKX/IoBxnQnSUXlxgPj/BwYt4G
bWS4jWtdDJ90Imo0UoZL2QsdPZ2bT281cRClt5tSFUO+fhq64qlKit+TV4NC8xl+Is4M7ESPZmj0
opeXUCeslFDQ9iHgAtUJT/QiNGqpZqGNevJx3DZG+x+5HqcV893vWTVwJSfVd3narnEjnAGvlPBY
bIrIbZ1bN0hf4MrDyelcvI+MGV0ycVnmQllGIq6Hl4Qr3oUR7Hfz6bf6HQUnyemUdavTIFKuSXcb
Ry1XpNRJfFykdWOgPe5OcuDoJ61YwSt5MndetFsc1LlXzNzWs60QKwwcYfOslE9ijg50Gskg4nAO
iRJGWkbTT3eiGAkWHiOLipfdVZMxBkdFSAUkm86UAOTOWOba0bSQH7qq3AEnToQOZpZmAMwIprVx
kBNEMpEQQpIaay41VFVCAoGObRYW2t+d1wEzHEuPRkkSCdUhNMKqwwliu/nePMccRpfQy5/yEyR1
chQRqSw/192X2QjBbl5B6iwT4ekTFWz06TXXy525O1o0fFSA42V/lgNlH/C4/9pR9mLTjeB4urSC
r1P1COlD1y7B7AMY3kquLj+XK5b2ANeF7Q9FpOi5bquFJwoa6kueB9xJDreOuWrAmAVz3VyTtblY
94iRFIj/tj3ZUDqQdtpjdq/cJoY1CLDY5IDg4h1ovF3Kvi7Bz4v1RdvKwm5DKwciUVp742NiJKZO
u+/56DojJlLSTbjORnK+eptiIEeiDm3FUqylXyCMGtNn2ZhegpYnsNYYkIsK4taLRw7uqZZrsFyV
us3CyON48gdjIyNDsxEVbY9tbaR7tCL1cvXdJMuhbxTibN6vlkoHKJKEGDQeHavW5G84TKBZWWSX
eEqiK76KsrQEKbG0pUqcp82XUM7N7jty5PCRE889e+zZ50/sW817dAkyW4QNF9ShFgn5MC2DKAnC
KZf9+bNHXkh5rXT22b0wVeLf7BNHG0B5g2C+USodP8GZcmEFq/OUAyClAWmBx6+FYjnJixoy3UAT
YNdyZ6mihcGUU1FinZpjJzafySmPbspU/x6VIzN06ClWaj2WntNmWkYYgHwZURAes9MJqmDLNptb
H4N35gXPfvxk1AX1/rxjmojKo7GNAicibZMM9FMu5yqFUYCjpT1oNKjsH5P0fjGjOhhbNQMIOrQZ
35jYfOvckDgrMb+u//2p2MSwn8Zhb8KRTI9YpSAsBrtZbqFhY6iTiiJvMhcjnowG3lQU1gh1nz6R
nNEI/hWPqWYpaLbQntG9kwtoJXJsuKjPR2DgG5w2hKVhDk/YWPQ0NXCHwXnj1wx6OaAklELPU1cX
K2W5zmZWWPUT4nNyIRNOWA/g0GVmyU4ZWtwFEGZcOeVhku9iQa9sRrCDwMzC3Kj0o6Ok5F7Zgnce
DLHiGTX5gXIZFDprrlGkTCxVRmBu+WK+UaofN17iQ3yJE4CXteq5St4zO14uhI1jZvRIw3V8KTBF
ufEYf+JjjILEXo6ct4Op9c6+Fpyn8z59/5Ir3ZFU68nnEAJI5x4mVhjyHzETTd5qj1FEEL9szyYz
qQs477Bsa6sgb9n3KG6lmRPhZSUSvS5VliRIhrf91l798dsrs078ROk55wzsZjZZJwqZnMIH8K+N
xVbp11FSxWbpZVUwMnQmVIS+h+wtc1T+mDb0mMr6lEDnPTKixHKojIQpexMp4u4n6nws5v3TiaBy
46YmVlnKfKl5j8eRT7Mq+C46obI3JBsT2DpALFr0JcrL7bWPAUmh0A/vXsUclaydz2p3yPW1D6xW
MuNFx/B5nYNn0lg3Lp+88+dTnDA2HB26yQJ5yy1UqkExIKs5B3qj2LMMyyiNTRp+WCsUtNqX3o/D
wtHQsGx+0csvMXrkAT2k2zy8yrs4etQBw7j/euXNr6yWBCXvUqDA5B0uGJYwVSZ5EHnrIJepkjE3
/VbnTA2JiCa9kD/VeFVw+XHcgqWfS9tVqunqqf5NV8nkin8flqy/lfFKXYvAi2JR0xMTu18e4FA4
IXWaL+Xqh5hCCd8Nc94WZmocPErdX5u9P4JyH4saW0XG66koqVHzNB9qAXurvBuVcHxKpaoatDKW
bpEUrJQpUitY1SJsdneEHcZ2iIUh4zlnscxAFs/fAu/J943XDPUSieWWOY9V3N5YE2SujBgqJUo4
EZzIS5w4PPcLL193YQR+0UOff5nV2NE4Yk8Rc1wCRo9ur+KXkH4xxQk6BgKXxvF0LWzDD6r+KIWc
whifcrWja513KSwbLjg3NW6mIlMqEzMZpcpR9zSFDFatQCVkLLAhzBIGk8KQ38fyyilKW1vO7NM9
+7Rc4XznFe5SP7LLH+g6SZg2vernvSiThAynfKyjEEbD1SnxUaZZNyE89TpniIwGYtupeEupVu3C
WvI0ZwHCfjlLgnUUR9uH8BaO4UH49th0RqgMS5OYnFoHSOzFTssxm81sTnZVvfVgsMPBb4K9Rr0C
bFYfNsKe+QUMdYn4fjxXLsFBE5sIM2BhLwWsihDXQQGLQzLL4u+oYjRVRcuxE3srabG59AL4xmlp
3W185AUXbwn08pbjlNHGjTE4fnMrJvQLjWJXnSBnsTZ0lNwxMiZhknIrpntf8o6H4UvwM2WR0J2x
TJGRTVnt1y4I+9DhY3sdeE1BaaYzU1Yo9MPTe5c+2vjtG+2bv0PbKl0NG615cNTPN0oZD5Y+U6n6
5VwpgxdLrOmM0atSK1DPbJm7un76Q3a6C1sLGrD3YIoyJL8Xl71MroDcYsP3MkENSmAMyWjLGEdZ
uSxnLEwlcO2T2zdvbvzmD/CTQ3XTQHBPDyoFBZa8ePHOm7fufv0eHJ/oF7lGZrs/YVZFs6LRU1As
N0qklzbb6ZSWgluOwlBbrsGDyeXJcMS4szIUrjfa2cpise4N4vGKfZy+hCI8HulnKYcMJk7o0MaU
BcJTdWVwvoQHHy7aR5fufnD+7vUv8b5dz36BkVqpDAJG1T2pM7OoO6bnf7r9/Xt3P//6zhe/al/6
Y3RsJeCBS6y7QYANhQPOiFxmRivZ3bRS2gNeRw5PxFodLqM0V8rUa8hsNDWYZuDHghui/9TSNEde
3qmLwkap1yK6SDkBluOEDaomqxyiE2uQn9k/OW5QKxXhaMtY7G1XRT4nHjay2toKDArAA7uxOiF7
gIlAKWEcX3eOFsmfNLMF5akHJCgD48TB4QeaMBkUWmgJvWD5oUpQiXftcd1qCNASCSc4mpbOQxkx
euAndBh4kO45Uj5Hxh9o1mswFXFQovE1MZhla2scnIQVRtpnI4TOqyyHFC6ONQnmNcQLR2PTMiJS
z3HqACyRMUaGJYvExrZsjKzDgDqBn2T8/vVZeKGid32BgX9Qk/cSehjIzCnXVSCo79fXPrkDfNav
P77z9fV7l14yY2Dp9BqmtfT+r6rL41x67/ztT3VD8x3yNhkh+4+og3Ft9pGZskug45/Ik1RM6fWc
Nk5VO3rAx45XHESyAKElWj0kAFLloTFVXXQPG8LRtBTqq1oqGq5XAsEqWWfKK+mAGgQ1egjLwLHp
KKbaAE7DnGNiREynhu62MQw9/bD06PEA1veLh2Zu9Zg9qKuamupt0hpk2IH6MuYpASIjRnZs0qKX
xj6nhPIODcnmVguTz0a3Wmx3Ts1lBOEOz86kXy0XAw8vp9uKTTTYZxlWvCf/PKttPEZlqT7qozLV
ne4lcetUwTFhe86VYIaBXcJHMrqL6Z3awVt0VSsXWLNKAVYooJTh2ZnuoLmqNHqG410n18x4dpTQ
25CzpEQmPosxxRANekswFAk+tYAa2Nbxvc9HE6L048KJlLbqq4TUVnSuUvRkPVpPc3Ds0nbUyVEr
q1M02v0Enkmmz+7k0B+JH9MdLXU+5Bha1lxTf/qgOLgEOPiz3TEMS1d2rwIThLp9Csa06pohK8JX
8Ej66EhVtvnKVrU2Lp/DCAkUE+DqVxuvXeB5loETQvfLKFTYmBQhuKeko3f7+zP3rp41wnil+8Ma
qML5GpgIpqGKMYIJCWD7/FvkYXlOfm8Z3rJGsKSUQHYPZMVXudv7OZLUPt+UwdrwQQmpvvJB6XRS
dcoLsYnzKWFZNSmD1m5FDNTJHQcISqopsb726vqpc1FR8XUmJjFj9I/fntWZHKPlT92++Wr73IW0
fR0JB7U5c7ZaFDnAh7EqGdFNH/fw1yZCWDe/NLAQD+4VoM+wTTsG/H+ZxQjN6Vt9K8l+lmv/XYw7
ocGuYYpA5Gx9zdb3M3SKULN5ceFh+4DERlOrrnh+dX7+haqMlGXuA6t95nqMCLFDPnu8if179ol/
OYTpM+9durVx8zXcGzJWUpxIyZjQQgbSZimddhaQICuyd3jmzGluKihnKtUVab6QrnX9+WRLeTOW
K6spdG3pmG9lMXsIiCcjys8yhbQ3Ki+W6n7uWMOfq8qTjG08P7z7gXiq/eU18eLzx448C5TiM5q5
C5hF/PLJe2u/h4P2x29f3bv3yA4MXyPaZ87e/fRztG6q7Ky3v/ncdd3+Q7rVEYbNSWuce+u41dEA
RCISDoVHce+z3947eQUgb984f/vmSz9+u6Yk5Afy5trc0km38K6uwcAVDSJZHWS/eR19c67mQM2k
m3yR7p0Nzpe8VYqDmDIcwJeDaHJF0pMQYTH6dqwMI1WvIA/KqbZ3kAczPRahJUnNW4A1lKn8gGmj
jIK7spguZ3zLPzz6PPo8+jz6PPo8+jz6PPo8+jz6PJzP/wBvZdr+ABAEAA==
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
