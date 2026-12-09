#!/usr/bin/env bash
# ==============================================================================
# Google Cloud Hyper Minecraft Server 日常管理スクリプト
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/.mc-gce.env"

if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
INSTANCE_NAME="${INSTANCE_NAME:-mc-hyper}"
ZONE="${ZONE:-asia-northeast1-b}"
FIREWALL_RULE="${FIREWALL_RULE:-allow-minecraft-java-bedrock}"

usage() {
  cat <<'EOF'
使い方: bash mc-gce.sh <コマンド> [引数]

コマンド:
  start                    VM を起動し、今回の接続IP (Java版 / 統合版) を表示
  stop                     ワールドを安全保存して VM を停止 (CPU/RAM 課金ストップ)
  ip                       現在の接続アドレスを表示
  status                   VM 状態・実CPU・オンライン人数・自動停止残り時間を表示
  bench                    実CPUモデル / AVX-512 / THP / BBR / Spark TPS を即時診断
  pregen [半径|status|...] Chunky でスポーン周辺チャンクを事前生成 (既定: 半径2000)
  op <Javaプレイヤー名>     Java版プレイヤーへ OP 権限を付与
  op-bedrock <タグ>         統合版プレイヤーへ OP 権限を付与 (先頭の . を自動補完)
  console                  Minecraft コンソールに接続 (Ctrl+B → D で抜ける)
  cmd "<コマンド>"         任意のサーバーコマンドを実行
  extend [分|off]          自動停止タイマーを延長 (既定: 60分)
  update [purpur|paper] [ver] サーバー本体 & 全プラグインを最新ビルドへ安全更新
  backup                   ワールドの即時バックアップを作成
  download-world           最新のワールドバックアップを手元へダウンロード
  ssh                      VM へ直接 SSH ログイン
  logs                     初回構築ログ (/var/log/mc-startup.log) を表示
  destroy                  VM とファイアウォールを完全削除 (以降の課金 0 円)
EOF
}

require_project() {
  if [[ -z "$PROJECT_ID" ]] || [[ "$PROJECT_ID" == "(unset)" ]]; then
    echo "[ERROR] PROJECT_ID が未設定です。先に deploy.sh を実行するか PROJECT_ID=... を指定してください。" >&2
    exit 1
  fi
}

show_ip() {
  local ip status mt
  ip=$(gcloud compute instances describe "$INSTANCE_NAME" \
    --project="$PROJECT_ID" --zone="$ZONE" \
    --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)
  status=$(gcloud compute instances describe "$INSTANCE_NAME" \
    --project="$PROJECT_ID" --zone="$ZONE" \
    --format='get(status)' 2>/dev/null || echo "NOT_FOUND")
  mt=$(gcloud compute instances describe "$INSTANCE_NAME" \
    --project="$PROJECT_ID" --zone="$ZONE" \
    --format='value(machineType.basename())' 2>/dev/null || echo "不明")
  echo "  VM / ゾーン      : ${INSTANCE_NAME} (${mt} @ ${ZONE})"
  echo "  VM ステータス    : ${status}"
  if [[ -n "$ip" ]]; then
    echo "  ☕ Java版 接続先 : ${ip}:25565"
    echo "  📱 統合版 接続先 : アドレス ${ip} / ポート 19132"
  else
    echo "  外部 IP          : (停止中のため未割り当て)"
  fi
}

CMD="${1:-}"
shift || true

case "$CMD" in
  start)
    require_project
    echo "[START] VM (${INSTANCE_NAME} @ ${ZONE}) を起動中..."
    gcloud compute instances start "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet
    echo "[START] 外部 IP を取得しました:"
    show_ip
    echo "💡 2回目以降の起動は通常 20〜40 秒ほどでサーバーへ接続可能になります。"
    ;;

  stop)
    require_project
    echo "[STOP] ワールドを保存してから VM (${INSTANCE_NAME}) を停止中..."
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo systemctl stop minecraft || true" --quiet 2>/dev/null || true
    gcloud compute instances stop "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet
    echo "[OK] VM を停止しました（CPU/RAM 課金は停止しています）。"
    ;;

  ip)
    require_project
    show_ip
    ;;

  status)
    require_project
    show_ip
    STATUS=$(gcloud compute instances describe "$INSTANCE_NAME" \
      --project="$PROJECT_ID" --zone="$ZONE" --format='get(status)' 2>/dev/null || echo "NOT_FOUND")
    if [[ "$STATUS" == "RUNNING" ]]; then
      echo ""
      gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
        --command="sudo /usr/local/bin/mc-status" || true
    fi
    ;;

  bench)
    require_project
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-bench"
    ;;

  pregen)
    require_project
    ARG="${1:-2000}"
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-pregen $(printf '%q' "$ARG")"
    ;;

  op)
    require_project
    PLAYER="${1:?使い方: bash mc-gce.sh op <Javaプレイヤー名>}"
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-cmd $(printf '%q' "op ${PLAYER}")"
    echo "[OK] Java版プレイヤー ${PLAYER} に OP 権限を付与しました。"
    ;;

  op-bedrock)
    require_project
    TAG="${1:?使い方: bash mc-gce.sh op-bedrock <統合版ゲーマータグ>}"
    [[ "$TAG" != .* ]] && TAG=".${TAG}"
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-cmd $(printf '%q' "op ${TAG}")"
    echo "[OK] 統合版プレイヤー ${TAG} に OP 権限を付与しました。"
    ;;

  console)
    require_project
    exec gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      -- -t "sudo /usr/local/bin/mc-console"
    ;;

  cmd)
    require_project
    if [[ $# -lt 1 ]]; then
      echo "使い方: bash mc-gce.sh cmd \"<コマンド>\"" >&2
      exit 1
    fi
    MC_ARG="$*"
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-cmd $(printf '%q' "$MC_ARG")"
    ;;

  extend)
    require_project
    MINS="${1:-60}"
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-extend $(printf '%q' "$MINS")"
    ;;

  update)
    require_project
    ENG="${1:-purpur}"
    VER="${2:-latest}"
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-update $(printf '%q' "$ENG") $(printf '%q' "$VER")"
    ;;

  backup)
    require_project
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-backup"
    ;;

  download-world)
    require_project
    echo "[BACKUP] 最新バックアップを作成してダウンロードします..."
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-backup"
    LATEST=$(gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="ls -1t /opt/minecraft/backups/worlds_*.tar.gz | head -n 1" | tr -d '\r\n')
    OUT_LOCAL="${SCRIPT_DIR}/$(basename "$LATEST")"
    gcloud compute scp "${INSTANCE_NAME}:${LATEST}" "$OUT_LOCAL" \
      --project="$PROJECT_ID" --zone="$ZONE"
    echo "[OK] ワールドをダウンロードしました: ${OUT_LOCAL}"
    ;;

  ssh)
    require_project
    exec gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE"
    ;;

  logs)
    require_project
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo tail -n 100 /var/log/mc-startup.log"
    ;;

  destroy)
    require_project
    echo "⚠️  警告: VM (${INSTANCE_NAME} @ ${ZONE}) とディスク内のワールドデータが完全に削除されます！"
    read -r -p "本当に削除しますか？ (続行するには DELETE と入力): " confirm
    if [[ "$confirm" != "DELETE" ]]; then
      echo "キャンセルしました。"
      exit 0
    fi
    gcloud compute instances delete "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet || true
    gcloud compute firewall-rules delete "$FIREWALL_RULE" --project="$PROJECT_ID" --quiet || true
    rm -f "$CONFIG_FILE"
    echo "[OK] VM とファイアウォールルールを完全に削除しました（以降の課金は 0 円です）。"
    ;;

  -h|--help|"")
    usage
    ;;

  *)
    echo "[ERROR] 不明なコマンド: ${CMD}" >&2
    usage
    exit 1
    ;;
esac
