#!/usr/bin/env bash
# ==============================================================================
# Google Cloud Compute Engine — 2026年12月 最強構成 Minecraft サーバー
# AMD EPYC Turin (Zen 5 / c4d-standard-8) 第1優先 + Intel Granite Rapids (c4) フォールバック
# Hyperdisk Balanced 10,000 IOPS / 東京全ゾーン横断探索 / Java+統合版クロスプレイ
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STARTUP_SCRIPT="${SCRIPT_DIR}/scripts/vm-startup.sh"
SHUTDOWN_SCRIPT="${SCRIPT_DIR}/scripts/vm-shutdown.sh"
CONFIG_OUT="${SCRIPT_DIR}/.mc-gce.env"

# デフォルト設定 ($300 無料クレジット上限 8 vCPU の中で 2026年12月 最強構成)
PROJECT_ID=""
INSTANCE_NAME="mc-hyper"
ZONE="auto"
REGION="asia-northeast1"
MACHINE_TYPE="auto"
MIN_CPU_PLATFORM=""
DISK_SIZE="40GB"
DISK_IOPS="3000"
DISK_THROUGHPUT="140"
PROVISIONING="STANDARD"
MC_ENGINE="purpur"
MC_VERSION="latest"
MC_MEMORY="auto"
MC_GC="zgc"
AUTO_STOP_MIN="65"
IDLE_STOP_MIN="15"
VIEW_DISTANCE="14"
SIM_DISTANCE="8"
MC_DIFFICULTY="normal"
MC_GAMEMODE="survival"
MC_MAX_PLAYERS="20"
MC_MOTD="GCE Hyper Minecraft [Java + Bedrock]"
MC_SEED=""
MC_WHITELIST="false"
INSTALL_EXTRAS="true"
USE_STATIC_IP="false"
ENABLE_SWITCH_FRIEND="false"
WAIT_READY="true"
ACCEPT_EULA="false"
FIREWALL_RULE="allow-minecraft-java-bedrock"

usage() {
  cat <<'EOF'
使い方: bash deploy.sh [オプション]

オプション:
  --project <PROJECT_ID>     使用する GCP プロジェクト ID（省略時は現在の gcloud 設定）
  --name <NAME>              VM インスタンス名 (既定: mc-hyper)
  --zone <ZONE|auto>         GCE ゾーン (既定: auto = 東京 asia-northeast1-b/c/a を最強順探索)
  --machine-type <TYPE|auto> マシンタイプ (既定: auto = 8vCPU最強順に自動選択)
                             第1位: c4d-standard-8 (AMD EPYC Turin Zen 5 / 最大4.1GHz / 31GB DDR5)
                             第2位: c4-standard-8 + Intel Granite Rapids (最大4.2GHz / 30GB DDR5)
  --min-cpu-platform <CPU>   CPU プラットフォーム固定 (例: "Intel Granite Rapids")
  --disk-size <SIZE>         ディスク容量 (既定: 40GB)
  --disk-iops <N>            Hyperdisk Balanced IOPS (既定: 3000 = 追加課金ゼロの無料ベースライン / 10000等で増速可)
  --disk-throughput <MB/s>   Hyperdisk Balanced スループット (既定: 140 = 無料ベースライン / 500等で増速可)
  --static-ip                GCE 固定外部 IP を自動予約して割り当て (再起動しても IP が不変・BedrockConnect 最適)
  --switch-friend            MCXboxBroadcast (Switch/Switch 2 フレンド欄1タップ参加拡張) も初期導入
  --spot                     Spot VM で作成（約40〜70%安いが稀に強制停止の可能性あり）
  --on-demand                標準オンデマンド VM で作成（既定・中断ゼロで完全安定）
  --engine <purpur|paper>    サーバーコア (既定: purpur = Paper+SIMD/DAB最速コア、失敗時Paper自動切替)
  --mc-version <VER|latest>  Minecraft バージョン (既定: latest = 最新安定版)
  --memory <SIZE|auto>       JVM ヒープ容量 (既定: auto = 31GB機なら18G / 15GB機なら10G)
  --gc <zgc|g1gc>            GC方式 (既定: zgc = Java 25 Generational ZGC + THP + SIMD)
  --auto-stop-min <MIN>      起動後の最大自動停止時間 [分] (既定: 65 / 0で無効)
  --idle-stop-min <MIN>      無人状態での自動停止時間 [分] (既定: 15 / 0で無効)
  --view-distance <N>        描画距離チャンク数 (既定: 14 / Web管理画面から最大32まで変更可)
  --sim-distance <N>         シミュレーション距離チャンク数 (既定: 8)
  --difficulty <DIFF>        難易度 peaceful|easy|normal|hard (既定: normal)
  --gamemode <MODE>          ゲームモード survival|creative|adventure (既定: survival)
  --seed <SEED>              ワールドシード値 (省略時はランダム)
  --whitelist                ホワイトリストを有効化
  --no-extras                Chunky / ViaVersion の追加導入をスキップ
  --accept-eula              Minecraft EULA 同意確認プロンプトをスキップ
  --no-wait                  サーバー起動完了待ちを行わず終了
  -h, --help                 このヘルプを表示
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project) PROJECT_ID="$2"; shift 2 ;;
    --name) INSTANCE_NAME="$2"; shift 2 ;;
    --zone) ZONE="$2"; shift 2 ;;
    --machine-type) MACHINE_TYPE="$2"; shift 2 ;;
    --min-cpu-platform) MIN_CPU_PLATFORM="$2"; shift 2 ;;
    --disk-size) DISK_SIZE="$2"; shift 2 ;;
    --disk-iops) DISK_IOPS="$2"; shift 2 ;;
    --disk-throughput) DISK_THROUGHPUT="$2"; shift 2 ;;
    --static-ip) USE_STATIC_IP="true"; shift ;;
    --switch-friend) ENABLE_SWITCH_FRIEND="true"; shift ;;
    --spot) PROVISIONING="SPOT"; shift ;;
    --on-demand) PROVISIONING="STANDARD"; shift ;;
    --engine) MC_ENGINE="$2"; shift 2 ;;
    --mc-version) MC_VERSION="$2"; shift 2 ;;
    --memory) MC_MEMORY="$2"; shift 2 ;;
    --gc) MC_GC="$2"; shift 2 ;;
    --auto-stop-min) AUTO_STOP_MIN="$2"; shift 2 ;;
    --idle-stop-min) IDLE_STOP_MIN="$2"; shift 2 ;;
    --view-distance) VIEW_DISTANCE="$2"; shift 2 ;;
    --sim-distance) SIM_DISTANCE="$2"; shift 2 ;;
    --difficulty) MC_DIFFICULTY="$2"; shift 2 ;;
    --gamemode) MC_GAMEMODE="$2"; shift 2 ;;
    --seed) MC_SEED="$2"; shift 2 ;;
    --whitelist) MC_WHITELIST="true"; shift ;;
    --no-extras) INSTALL_EXTRAS="false"; shift ;;
    --accept-eula) ACCEPT_EULA="true"; shift ;;
    --no-wait) WAIT_READY="false"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[ERROR] 不明なオプション: $1" >&2; usage; exit 1 ;;
  esac
done

# 入力バリデーション (バグ・誤入力の根本防止)
if ! [[ "$INSTANCE_NAME" =~ ^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$ ]]; then
  echo "[ERROR] --name は英小文字で始まり、英小文字・数字・ハイフンのみ (最大63文字) で指定してください: ${INSTANCE_NAME}" >&2
  exit 1
fi
for num_var in AUTO_STOP_MIN IDLE_STOP_MIN VIEW_DISTANCE SIM_DISTANCE MC_MAX_PLAYERS DISK_IOPS DISK_THROUGHPUT; do
  if ! [[ "${!num_var}" =~ ^[0-9]+$ ]]; then
    echo "[ERROR] ${num_var} は 0 以上の整数で指定してください: ${!num_var}" >&2
    exit 1
  fi
done
if ! [[ "$MC_ENGINE" =~ ^(purpur|paper)$ ]]; then
  echo "[ERROR] --engine は purpur または paper を指定してください: ${MC_ENGINE}" >&2
  exit 1
fi

# 前提チェック
if ! command -v gcloud >/dev/null 2>&1; then
  echo "[ERROR] gcloud CLI が見つかりません。Google Cloud Console 右上の Cloud Shell (>_ アイコン) から実行してください。" >&2
  exit 1
fi

if [[ ! -f "$STARTUP_SCRIPT" ]] || [[ ! -f "$SHUTDOWN_SCRIPT" ]]; then
  echo "[ERROR] scripts/vm-startup.sh または scripts/vm-shutdown.sh が見つかりません。" >&2
  exit 1
fi

# Minecraft EULA 同意確認
if [[ "$ACCEPT_EULA" != "true" ]]; then
  echo "=================================================================="
  echo " 📜 Minecraft エンドユーザーライセンス契約 (EULA) 確認"
  echo "=================================================================="
  echo "  Minecraft サーバーを起動するには Mojang の EULA への同意が必要です。"
  echo "  https://aka.ms/MinecraftEULA"
  read -r -p "  EULA に同意して構築を続行しますか？ [y/N]: " ans
  if [[ ! "$ans" =~ ^[Yy]$ ]]; then
    echo "キャンセルしました。"
    exit 0
  fi
fi

# プロジェクト確認
if [[ -z "$PROJECT_ID" ]]; then
  PROJECT_ID=$(gcloud config get-value project 2>/dev/null || true)
fi
if [[ -z "$PROJECT_ID" ]] || [[ "$PROJECT_ID" == "(unset)" ]]; then
  echo "[ERROR] GCP プロジェクトが未設定です。以下のいずれかを実行してから再試行してください:" >&2
  echo "  gcloud projects list" >&2
  echo "  gcloud config set project <あなたのプロジェクトID>" >&2
  echo "  または: bash deploy.sh --project <あなたのプロジェクトID>" >&2
  exit 1
fi

if [[ "$ZONE" != "auto" ]]; then
  TARGET_REGION="${ZONE%-*}"
else
  TARGET_REGION="$REGION"
fi
STATIC_IP_NAME="${INSTANCE_NAME}-ip"
STATIC_IP_ADDR=""
CREATED_STATIC_IP="false"
FIREWALL_PORTS="tcp:25565-25568,udp:19132-19135,tcp:19132-19135"

echo "=================================================================="
echo " 🚀 Google Cloud v4 超堅牢・自己修復・並列対応 Minecraft サーバー構築"
echo "=================================================================="
echo "  プロジェクト   : ${PROJECT_ID}"
echo "  インスタンス名 : ${INSTANCE_NAME}"
echo "  リージョン/ゾーン: ${ZONE} (${TARGET_REGION})"
echo "  マシン選択     : ${MACHINE_TYPE} (第1候補: c4d-standard-8 AMD Zen 5 4.1GHz)"
echo "  ストレージ     : Hyperdisk Balanced ${DISK_SIZE} (${DISK_IOPS} IOPS / ${DISK_THROUGHPUT} MB/s)"
echo "  外部 IP 方式   : $([[ "$USE_STATIC_IP" == "true" ]] && echo "固定IP (${STATIC_IP_NAME})" || echo '可変IP (後から bash mc-gce.sh static-ip on で固定化可)')"
echo "  Switch 配信    : $([[ "$ENABLE_SWITCH_FRIEND" == "true" ]] && echo 'MCXboxBroadcast 初期導入 (20秒自動招待)' || echo '後から bash mc-gce.sh setup-switch で1発導入可')"
echo "  サーバー構成   : ${MC_ENGINE} (${MC_VERSION}) + GeyserMC + Floodgate + 最大4並列 + 10項目自己修復 + Web管理サイト"
echo "  JVM 最適化     : Java 25 LTS + SIMD Vector API + ${MC_GC} + Transparent HugePages"
echo "  自動停止       : 無人/無操作 ${IDLE_STOP_MIN} 分 (完全クレジット保護) / 最大 ${AUTO_STOP_MIN} 分"
echo "=================================================================="

# 1. Compute Engine API 有効化
echo "[STEP 1/4] Compute Engine API を確認・有効化中..."
gcloud services enable compute.googleapis.com --project="$PROJECT_ID" --quiet

# 新規プロジェクト初回時の default VPC ネットワーク準備完了を明示待機 (ハングに見える現象を解消)
echo "[STEP 2/4] VPC ネットワーク & ファイアウォールルール (${FIREWALL_RULE}) を確認・構築中..."
NET_READY="false"
for i in $(seq 1 24); do
  if gcloud compute networks describe default --project="$PROJECT_ID" --format='value(name)' >/dev/null 2>&1; then
    NET_READY="true"
    break
  fi
  printf "  ... 初回 Compute Engine ネットワーク初期化中 (%d秒経過)\n" "$(( i * 5 ))"
  sleep 5
done
if [[ "$NET_READY" != "true" ]]; then
  echo "[WARN] default ネットワークの確認に時間がかかっていますが、ファイアウォール作成を続行します..."
fi

# 2. ファイアウォールルール作成・自動拡張 (並列4スロット分: Java 25565-25568 + 統合版 19132-19135)
if ! gcloud compute firewall-rules describe "$FIREWALL_RULE" --project="$PROJECT_ID" --format='value(name)' >/dev/null 2>&1; then
  gcloud compute firewall-rules create "$FIREWALL_RULE" \
    --project="$PROJECT_ID" \
    --direction=INGRESS \
    --priority=1000 \
    --network=default \
    --action=ALLOW \
    --rules="$FIREWALL_PORTS" \
    --source-ranges=0.0.0.0/0 \
    --target-tags=minecraft-server \
    --description="Allow Minecraft Java (TCP 25565-25568) and Bedrock/Geyser NetherNet (UDP+TCP 19132-19135)" \
    --quiet
  echo "[OK] ファイアウォール開放完了: TCP 25565-25568 (Java) / UDP+TCP 19132-19135 (統合版・Switch 4並列対応)"
else
  CUR_ALLOWED=$(gcloud compute firewall-rules describe "$FIREWALL_RULE" --project="$PROJECT_ID" --format='value(allowed)' 2>/dev/null || true)
  if [[ "$CUR_ALLOWED" != *"25568"* ]] || [[ "$CUR_ALLOWED" != *"19135"* ]]; then
    echo "[UPGRADE] 既存ファイアウォール (${FIREWALL_RULE}) を4並列ポート対応へ拡張中..."
    gcloud compute firewall-rules update "$FIREWALL_RULE" \
      --project="$PROJECT_ID" \
      --rules="$FIREWALL_PORTS" \
      --quiet
    echo "[OK] ファイアウォールを 4 並列スロット対応へ拡張しました。"
  else
    echo "[OK] ファイアウォールルール ${FIREWALL_RULE} は準備完了しています。"
  fi
fi

# 2.5 固定 IP 予約 (--static-ip 指定時)
ensure_static_ip() {
  if [[ "$USE_STATIC_IP" != "true" ]]; then
    return 0
  fi
  echo "[IP] リージョン ${TARGET_REGION} に固定外部 IP (${STATIC_IP_NAME}) を確認・予約中..."
  STATIC_IP_ADDR=$(gcloud compute addresses describe "$STATIC_IP_NAME" \
    --project="$PROJECT_ID" --region="$TARGET_REGION" \
    --format='value(address)' 2>/dev/null || true)
  if [[ -n "$STATIC_IP_ADDR" ]]; then
    echo "[OK] 既存の固定 IP を再利用します: ${STATIC_IP_ADDR} (${STATIC_IP_NAME})"
  else
    gcloud compute addresses create "$STATIC_IP_NAME" \
      --project="$PROJECT_ID" \
      --region="$TARGET_REGION" \
      --network-tier=PREMIUM \
      --quiet
    CREATED_STATIC_IP="true"
    STATIC_IP_ADDR=$(gcloud compute addresses describe "$STATIC_IP_NAME" \
      --project="$PROJECT_ID" --region="$TARGET_REGION" \
      --format='value(address)')
    echo "[OK] 固定外部 IP を予約しました: ${STATIC_IP_ADDR} (${STATIC_IP_NAME})"
  fi
}

cleanup_unused_static_ip() {
  if [[ "$CREATED_STATIC_IP" == "true" ]]; then
    echo "[CLEANUP] VM 作成失敗のため、予約した固定 IP (${STATIC_IP_NAME}) を自動解放します..." >&2
    gcloud compute addresses delete "$STATIC_IP_NAME" \
      --project="$PROJECT_ID" --region="$TARGET_REGION" --quiet >/dev/null 2>&1 || true
  fi
}

# 3. ディスクタイプ自動判定 & VM 作成ロジック
disk_type_for_machine() {
  local mt="$1"
  case "$mt" in
    c4-*|c4d-*|c4a-*|h4d-*|n4-*|n4d-*|n4a-*|m4-*|z3-*)
      echo "hyperdisk-balanced"
      ;;
    *)
      echo "pd-ssd"
      ;;
  esac
}

run_create_vm() {
  local target_zone="$1"
  local mt="$2"
  local min_cpu="$3"
  local use_boost_iops="$4"
  local dt
  dt="$(disk_type_for_machine "$mt")"

  local extra_args=()
  if [[ "$PROVISIONING" == "SPOT" ]]; then
    extra_args+=(
      "--provisioning-model=SPOT"
      "--instance-termination-action=STOP"
    )
  fi
  if [[ -n "$min_cpu" ]]; then
    extra_args+=("--min-cpu-platform=${min_cpu}")
  fi
  if [[ -n "$STATIC_IP_ADDR" ]]; then
    extra_args+=("--address=${STATIC_IP_ADDR}")
  fi
  if [[ "$dt" == "hyperdisk-balanced" ]] && [[ "$use_boost_iops" == "true" ]]; then
    extra_args+=(
      "--boot-disk-provisioned-iops=${DISK_IOPS}"
      "--boot-disk-provisioned-throughput=${DISK_THROUGHPUT}"
    )
  fi

  local meta="^@^mc-engine=${MC_ENGINE}@mc-version=${MC_VERSION}@mc-memory=${MC_MEMORY}@mc-gc=${MC_GC}@auto-stop-min=${AUTO_STOP_MIN}@idle-stop-min=${IDLE_STOP_MIN}@view-distance=${VIEW_DISTANCE}@sim-distance=${SIM_DISTANCE}@mc-difficulty=${MC_DIFFICULTY}@mc-gamemode=${MC_GAMEMODE}@mc-max-players=${MC_MAX_PLAYERS}@mc-motd=${MC_MOTD}@mc-seed=${MC_SEED}@mc-whitelist=${MC_WHITELIST}@install-extras=${INSTALL_EXTRAS}@install-mcxbox=${ENABLE_SWITCH_FRIEND}@mc-eula=true"

  local cpu_label="${min_cpu:-auto}"
  local iops_label="default"
  [[ "$dt" == "hyperdisk-balanced" && "$use_boost_iops" == "true" ]] && iops_label="${DISK_IOPS} IOPS/${DISK_THROUGHPUT}MBs"
  echo "[TRY] zone=${target_zone} | machine=${mt} (cpu=${cpu_label}) | disk=${dt} ${DISK_SIZE} (${iops_label})"

  gcloud compute instances create "$INSTANCE_NAME" \
    --project="$PROJECT_ID" \
    --zone="$target_zone" \
    --machine-type="$mt" \
    --boot-disk-type="$dt" \
    --boot-disk-size="$DISK_SIZE" \
    --image-family=ubuntu-2404-lts-amd64 \
    --image-project=ubuntu-os-cloud \
    --network-tier=PREMIUM \
    --tags=minecraft-server \
    --metadata="$meta" \
    --metadata-from-file="startup-script=${STARTUP_SCRIPT},shutdown-script=${SHUTDOWN_SCRIPT}" \
    "${extra_args[@]}" \
    --quiet
}

try_create_with_iops_fallback() {
  local target_zone="$1"
  local mt="$2"
  local min_cpu="$3"
  local dt
  dt="$(disk_type_for_machine "$mt")"

  if [[ "$dt" == "hyperdisk-balanced" ]]; then
    if run_create_vm "$target_zone" "$mt" "$min_cpu" "true"; then
      return 0
    fi
    echo "[INFO] Hyperdisk 高 IOPS 設定での作成が通らなかったため、標準 IOPS ベースラインで再試行します..."
    run_create_vm "$target_zone" "$mt" "$min_cpu" "false"
  else
    run_create_vm "$target_zone" "$mt" "$min_cpu" "false"
  fi
}

echo "[STEP 3/4] 東京リージョン最強 VM を構築中..."

EXISTING_ZONE=$(gcloud compute instances list \
  --project="$PROJECT_ID" \
  --filter="name=(${INSTANCE_NAME})" \
  --format='value(zone.basename())' 2>/dev/null | head -n 1 || true)

SELECTED_ZONE=""
SELECTED_MACHINE=""

if [[ -n "$EXISTING_ZONE" ]]; then
  echo "[INFO] 既存の VM (${INSTANCE_NAME} @ ${EXISTING_ZONE}) が見つかりました。最新 v4 スクリプト反映＆起動します..."
  SELECTED_ZONE="$EXISTING_ZONE"
  TARGET_REGION="${SELECTED_ZONE%-*}"
  gcloud compute instances add-metadata "$INSTANCE_NAME" \
    --project="$PROJECT_ID" --zone="$SELECTED_ZONE" \
    --metadata="install-mcxbox=${ENABLE_SWITCH_FRIEND},idle-stop-min=${IDLE_STOP_MIN},auto-stop-min=${AUTO_STOP_MIN}" \
    --metadata-from-file="startup-script=${STARTUP_SCRIPT},shutdown-script=${SHUTDOWN_SCRIPT}" \
    --quiet || true
  gcloud compute instances start "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$SELECTED_ZONE" --quiet
  SELECTED_MACHINE=$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$SELECTED_ZONE" --format='value(machineType.basename())')
  if [[ "$USE_STATIC_IP" == "true" ]]; then
    CUR_IP=$(gcloud compute instances describe "$INSTANCE_NAME" \
      --project="$PROJECT_ID" --zone="$SELECTED_ZONE" \
      --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)
    if ! gcloud compute addresses describe "$STATIC_IP_NAME" --project="$PROJECT_ID" --region="$TARGET_REGION" >/dev/null 2>&1; then
      if [[ -n "$CUR_IP" ]]; then
        echo "[IP] 現在の外部 IP (${CUR_IP}) を無停止で固定 IP (${STATIC_IP_NAME}) に昇格中..."
        gcloud compute addresses create "$STATIC_IP_NAME" \
          --project="$PROJECT_ID" --region="$TARGET_REGION" \
          --addresses="$CUR_IP" --network-tier=PREMIUM --quiet
      fi
    fi
  fi
else
  ensure_static_ip

  if [[ "$ZONE" == "auto" ]]; then
    ZONES=("asia-northeast1-b" "asia-northeast1-c" "asia-northeast1-a")
  else
    ZONES=("$ZONE")
  fi

  if [[ "$MACHINE_TYPE" == "auto" ]]; then
    CANDIDATES=(
      "c4d-standard-8|"
      "c4-standard-8|Intel Granite Rapids"
      "c4-standard-8|"
      "c3d-standard-8|"
      "c3-standard-8|"
      "c2-standard-8|"
      "n2-standard-8|"
      "c4d-standard-4|"
      "c4-standard-4|"
    )
    for entry in "${CANDIDATES[@]}"; do
      IFS='|' read -r cand_mt cand_cpu <<<"$entry"
      for z in "${ZONES[@]}"; do
        if try_create_with_iops_fallback "$z" "$cand_mt" "$cand_cpu"; then
          SELECTED_ZONE="$z"
          SELECTED_MACHINE="$cand_mt"
          break 2
        fi
      done
    done
    if [[ -z "$SELECTED_MACHINE" ]]; then
      cleanup_unused_static_ip
      echo "[ERROR] すべての候補マシンで VM 作成に失敗しました。プロジェクトの請求アカウント設定・クォータを確認してください。" >&2
      exit 1
    fi
  else
    for z in "${ZONES[@]}"; do
      if try_create_with_iops_fallback "$z" "$MACHINE_TYPE" "$MIN_CPU_PLATFORM"; then
        SELECTED_ZONE="$z"
        SELECTED_MACHINE="$MACHINE_TYPE"
        break
      fi
    done
    if [[ -z "$SELECTED_MACHINE" ]]; then
      cleanup_unused_static_ip
      echo "[ERROR] 指定マシン (${MACHINE_TYPE}) の作成に失敗しました。" >&2
      exit 1
    fi
  fi
fi

SELECTED_REGION="${SELECTED_ZONE%-*}"
EXT_IP=$(gcloud compute instances describe "$INSTANCE_NAME" \
  --project="$PROJECT_ID" \
  --zone="$SELECTED_ZONE" \
  --format='get(networkInterfaces[0].accessConfigs[0].natIP)')

SAVED_STATIC_NAME=""
if [[ "$USE_STATIC_IP" == "true" ]]; then
  SAVED_STATIC_NAME="$STATIC_IP_NAME"
fi

ENV_CONTENT=$(cat <<EOF
PROJECT_ID="${PROJECT_ID}"
INSTANCE_NAME="${INSTANCE_NAME}"
ZONE="${SELECTED_ZONE}"
REGION="${SELECTED_REGION}"
MACHINE_TYPE="${SELECTED_MACHINE}"
FIREWALL_RULE="${FIREWALL_RULE}"
STATIC_IP_NAME="${SAVED_STATIC_NAME}"
EOF
)
printf '%s\n' "$ENV_CONTENT" >"$CONFIG_OUT"
printf '%s\n' "$ENV_CONTENT" >"${SCRIPT_DIR}/.mc-gce.${INSTANCE_NAME}.env"

IP_TAG=$([[ -n "$SAVED_STATIC_NAME" ]] && echo "[固定IP]" || echo "[起動ごとに変化]")
echo "[OK] VM 作成完了! マシン: ${SELECTED_MACHINE} @ ${SELECTED_ZONE} / 外部IP: ${EXT_IP} ${IP_TAG}"

# 4. 起動完了待機
if [[ "$WAIT_READY" == "true" ]]; then
  echo "[STEP 4/4] 初回セットアップ＆最適化再起動の完了を待機中 (約 2〜4 分かかります)..."
  READY="false"
  STREAK=0
  for i in $(seq 1 60); do
    if python3 - "$EXT_IP" 25565 <<'PYCHK' 2>/dev/null
import socket, struct, sys
host, port = sys.argv[1], int(sys.argv[2])
def pv(v):
    o = bytearray()
    while True:
        b = v & 0x7F; v >>= 7
        o.append(b | 0x80 if v else b)
        if not v: break
    return bytes(o)
with socket.create_connection((host, port), timeout=3) as s:
    s.settimeout(3)
    hb = host.encode()
    hs = pv(0) + pv(767) + pv(len(hb)) + hb + struct.pack(">H", port) + pv(1)
    s.sendall(pv(len(hs)) + hs + b"\x01\x00")
    data = s.recv(1024)
    sys.exit(0 if b"players" in data else 1)
PYCHK
    then
      STREAK=$(( STREAK + 1 ))
      if [[ "$STREAK" -ge 2 ]]; then
        READY="true"
        break
      fi
      echo "  ... サーバー応答を確認！設定チューニング反映を最終確認中..."
    else
      STREAK=0
    fi
    printf "  ... 構築中 (%d秒経過)\n" "$(( i * 5 ))"
    sleep 5
  done

  if [[ "$READY" == "true" ]]; then
    echo "✅ 超性能 Minecraft サーバー v4 (自己修復・並列・Web管理対応) の起動が完了しました！"
  else
    echo "⚠️ 5分以内に最終応答を確認できませんでした（まだ初回構築中の可能性があります）。"
    echo "   ログ確認: bash ${SCRIPT_DIR}/mc-gce.sh logs"
  fi
fi

echo ""
echo "=================================================================="
echo " 🎮 接続情報 & v4 管理コマンド"
echo "=================================================================="
echo "  マシンタイプ         : ${SELECTED_MACHINE} (${SELECTED_ZONE})"
echo "  外部 IP ステータス   : ${EXT_IP} ${IP_TAG}"
echo "  ☕ Java版             : ${EXT_IP}:25565 (並列スロット: 25566〜25568)"
echo "  📱 統合版(スマホ/PC)  : アドレス ${EXT_IP} / ポート 19132 (並列: 19133〜19135)"
echo "  🌐 総合 Web 管理画面  : bash ${SCRIPT_DIR}/mc-gce.sh web"
echo "  🎮 Switch 1タップ参加 : bash ${SCRIPT_DIR}/mc-gce.sh setup-switch"
echo "  💤 停止中自動起動GW   : bash ${SCRIPT_DIR}/mc-gce.sh setup-wake"
echo "  🖥️ 並列サーバー追加   : bash ${SCRIPT_DIR}/mc-gce.sh servers create sub2 --memory-gb 6"
echo "  🛡️ 自己修復＆診断     : bash ${SCRIPT_DIR}/mc-gce.sh heal"
echo "  ⏱️ クレジット防衛     : ${IDLE_STOP_MIN}分無操作で自動保存＆VM電源OFF / 最大 ${AUTO_STOP_MIN} 分"
echo "=================================================================="
