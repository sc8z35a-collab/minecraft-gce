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
REGION="${REGION:-${ZONE%-*}}"
FIREWALL_RULE="${FIREWALL_RULE:-allow-minecraft-java-bedrock}"
STATIC_IP_NAME="${STATIC_IP_NAME:-}"

usage() {
  cat <<'EOF'
使い方: bash mc-gce.sh <コマンド> [引数]

コマンド:
  start                       VM を起動し、今回の接続IP (Java版 / 統合版) を表示
  stop                        ワールドを安全保存して VM を停止 (CPU/RAM 課金ストップ)
  ip                          現在の接続アドレスと固定IP状態を表示
  status                      VM 状態・実CPU・オンライン人数・Switch配信・自動停止残りを表示
  setup-switch [オプション]   Switch / Switch 2 フレンド欄1タップ参加 (MCXboxBroadcast) を自動導入＆認証
                              オプション: --status / --reauth / --disable
  static-ip [on|off|status]   GCE 固定外部 IP の有効化（無停止昇格対応）・解除・状態確認
  bench                       実CPUモデル / AVX-512 / THP / BBR / Spark TPS を即時診断
  pregen [半径|status|...]    Chunky でスポーン周辺チャンクを事前生成 (既定: 半径2000)
  op <Javaプレイヤー名>        Java版プレイヤーへ OP 権限を付与
  op-bedrock <タグ>            統合版プレイヤーへ OP 権限を付与 (先頭の . を自動補完)
  console                     Minecraft コンソールに接続 (Ctrl+B → D で抜ける)
  cmd "<コマンド>"            任意のサーバーコマンドを実行
  extend [分|off]             自動停止タイマーを延長 (既定: 60分)
  update [purpur|paper] [ver] サーバー本体 & 全プラグイン (& MCXboxBroadcast) を最新へ安全更新
  backup                      ワールドの即時バックアップを作成
  download-world              最新のワールドバックアップを手元へダウンロード
  ssh                         VM へ直接 SSH ログイン
  logs                        初回構築ログ (/var/log/mc-startup.log) を表示
  destroy                     VM・ファイアウォール・固定IP を完全削除 (以降の課金 0 円)
EOF
}

require_project() {
  if [[ -z "$PROJECT_ID" ]] || [[ "$PROJECT_ID" == "(unset)" ]]; then
    echo "[ERROR] PROJECT_ID が未設定です。先に deploy.sh を実行するか PROJECT_ID=... を指定してください。" >&2
    exit 1
  fi
}

save_env() {
  local mt="${MACHINE_TYPE:-}"
  if [[ -z "$mt" ]]; then
    mt=$(gcloud compute instances describe "$INSTANCE_NAME" \
      --project="$PROJECT_ID" --zone="$ZONE" \
      --format='value(machineType.basename())' 2>/dev/null || true)
  fi
  cat >"$CONFIG_FILE" <<EOF
PROJECT_ID="${PROJECT_ID}"
INSTANCE_NAME="${INSTANCE_NAME}"
ZONE="${ZONE}"
REGION="${REGION}"
MACHINE_TYPE="${mt}"
FIREWALL_RULE="${FIREWALL_RULE}"
STATIC_IP_NAME="${STATIC_IP_NAME}"
EOF
}

get_static_ip_addr() {
  local name="${STATIC_IP_NAME:-${INSTANCE_NAME}-ip}"
  gcloud compute addresses describe "$name" \
    --project="$PROJECT_ID" --region="$REGION" \
    --format='value(address)' 2>/dev/null || true
}

wait_for_ssh() {
  echo "[WAIT] VM の SSH 接続準備を待機中..."
  for _ in $(seq 1 24); do
    if gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="true" --quiet >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  echo "[ERROR] VM への SSH 接続がタイムアウトしました。しばらく待ってから再試行してください。" >&2
  return 1
}

ensure_vm_scripts_v3() {
  if gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
    --command="test -x /usr/local/bin/mc-setup-switch" --quiet >/dev/null 2>&1; then
    return 0
  fi
  echo "[UPGRADE] 既存 VM に v3 Switch 対応スクリプトを自動反映します（ワールドデータは保持されます）..."
  gcloud compute instances add-metadata "$INSTANCE_NAME" \
    --project="$PROJECT_ID" --zone="$ZONE" \
    --metadata-from-file="startup-script=${SCRIPT_DIR}/scripts/vm-startup.sh,shutdown-script=${SCRIPT_DIR}/scripts/vm-shutdown.sh" \
    --quiet
  gcloud compute scp "${SCRIPT_DIR}/scripts/vm-startup.sh" "${INSTANCE_NAME}:/tmp/mc-startup-v3.sh" \
    --project="$PROJECT_ID" --zone="$ZONE" --quiet
  gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
    --command="sudo bash /tmp/mc-startup-v3.sh && rm -f /tmp/mc-startup-v3.sh" --quiet
  echo "[OK] VM スクリプトの v3 アップグレードが完了しました！"
}

show_ip() {
  local ip status mt static_addr ip_note
  ip=$(gcloud compute instances describe "$INSTANCE_NAME" \
    --project="$PROJECT_ID" --zone="$ZONE" \
    --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)
  status=$(gcloud compute instances describe "$INSTANCE_NAME" \
    --project="$PROJECT_ID" --zone="$ZONE" \
    --format='get(status)' 2>/dev/null || echo "NOT_FOUND")
  mt=$(gcloud compute instances describe "$INSTANCE_NAME" \
    --project="$PROJECT_ID" --zone="$ZONE" \
    --format='value(machineType.basename())' 2>/dev/null || echo "不明")
  static_addr=$(get_static_ip_addr)
  if [[ -n "$static_addr" ]]; then
    ip_note=" [固定IP: ${static_addr}]"
  else
    ip_note=" [起動ごとに変化]"
  fi
  echo "  VM / ゾーン      : ${INSTANCE_NAME} (${mt} @ ${ZONE})"
  echo "  VM ステータス    : ${status}"
  if [[ -n "$ip" ]]; then
    echo "  ☕ Java版 接続先 : ${ip}:25565${ip_note}"
    echo "  📱 統合版 接続先 : アドレス ${ip} / ポート 19132${ip_note}"
  elif [[ -n "$static_addr" ]]; then
    echo "  外部 IP          : (停止中 / 予約済み固定IP: ${static_addr})"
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

  setup-switch)
    require_project
    STATUS=$(gcloud compute instances describe "$INSTANCE_NAME" \
      --project="$PROJECT_ID" --zone="$ZONE" --format='get(status)' 2>/dev/null || echo "NOT_FOUND")
    if [[ "$STATUS" == "NOT_FOUND" ]]; then
      echo "[ERROR] VM (${INSTANCE_NAME} @ ${ZONE}) が見つかりません。先に bash deploy.sh を実行してください。" >&2
      exit 1
    fi
    if [[ "$STATUS" != "RUNNING" ]]; then
      if [[ "${1:-}" == "--status" ]]; then
        echo "[INFO] VM は現在停止中 (${STATUS}) です。起動後に確認するには bash mc-gce.sh start を実行してください。"
        exit 0
      fi
      echo "[INFO] VM が停止中のため自動で起動します..."
      gcloud compute instances start "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet
      wait_for_ssh
    fi
    ensure_vm_scripts_v3
    REMOTE_ARGS=""
    for a in "$@"; do
      REMOTE_ARGS+=" $(printf '%q' "$a")"
    done
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      -- -t "sudo /usr/local/bin/mc-setup-switch${REMOTE_ARGS}"
    ;;

  static-ip)
    require_project
    ACTION="${1:-status}"
    ADDR_NAME="${STATIC_IP_NAME:-${INSTANCE_NAME}-ip}"
    case "$ACTION" in
      status)
        RES_JSON=$(gcloud compute addresses describe "$ADDR_NAME" \
          --project="$PROJECT_ID" --region="$REGION" \
          --format='value(address,status)' 2>/dev/null || true)
        echo "================================================================"
        echo " 🌐 GCE 固定外部 IP ステータス (${REGION})"
        echo "================================================================"
        if [[ -n "$RES_JSON" ]]; then
          read -r ADDR_VAL ADDR_ST <<<"$RES_JSON"
          echo "  固定 IP 名   : ${ADDR_NAME}"
          echo "  固定 IP      : ${ADDR_VAL}"
          echo "  割り当て状態 : ${ADDR_ST}"
        else
          echo "  固定 IP      : 未設定（可変 IP モード）"
          echo "  有効化       : bash mc-gce.sh static-ip on"
        fi
        echo "================================================================"
        ;;

      on)
        VM_STATUS=$(gcloud compute instances describe "$INSTANCE_NAME" \
          --project="$PROJECT_ID" --zone="$ZONE" --format='get(status)' 2>/dev/null || echo "NOT_FOUND")
        if [[ "$VM_STATUS" == "NOT_FOUND" ]]; then
          echo "[ERROR] VM (${INSTANCE_NAME} @ ${ZONE}) が見つかりません。" >&2
          exit 1
        fi
        CUR_IP=$(gcloud compute instances describe "$INSTANCE_NAME" \
          --project="$PROJECT_ID" --zone="$ZONE" \
          --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)
        AC_NAME=$(gcloud compute instances describe "$INSTANCE_NAME" \
          --project="$PROJECT_ID" --zone="$ZONE" \
          --format='get(networkInterfaces[0].accessConfigs[0].name)' 2>/dev/null || true)
        AC_NAME="${AC_NAME:-external-nat}"

        EXISTING_ADDR=$(gcloud compute addresses describe "$ADDR_NAME" \
          --project="$PROJECT_ID" --region="$REGION" \
          --format='value(address)' 2>/dev/null || true)

        IP_CHANGED="false"
        if [[ -n "$EXISTING_ADDR" ]]; then
          TARGET_IP="$EXISTING_ADDR"
          echo "[IP] 既存の固定 IP (${TARGET_IP}) を使用します。"
          if [[ "$CUR_IP" != "$TARGET_IP" ]]; then
            echo "[IP] VM の外部 IP を ${TARGET_IP} へ付け替えています..."
            if [[ -n "$CUR_IP" ]] || [[ -n "$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format='get(networkInterfaces[0].accessConfigs[0].name)' 2>/dev/null || true)" ]]; then
              gcloud compute instances delete-access-config "$INSTANCE_NAME" \
                --project="$PROJECT_ID" --zone="$ZONE" --access-config-name="$AC_NAME" --quiet
            fi
            gcloud compute instances add-access-config "$INSTANCE_NAME" \
              --project="$PROJECT_ID" --zone="$ZONE" \
              --access-config-name="$AC_NAME" --address="$TARGET_IP" --network-tier=PREMIUM --quiet
            IP_CHANGED="true"
          fi
        elif [[ "$VM_STATUS" == "RUNNING" ]] && [[ -n "$CUR_IP" ]]; then
          echo "[IP] 稼働中の外部 IP (${CUR_IP}) を無停止で固定 IP (${ADDR_NAME}) へ昇格中..."
          gcloud compute addresses create "$ADDR_NAME" \
            --project="$PROJECT_ID" --region="$REGION" \
            --addresses="$CUR_IP" --network-tier=PREMIUM --quiet
          TARGET_IP="$CUR_IP"
        else
          echo "[IP] リージョン ${REGION} に新しい固定 IP (${ADDR_NAME}) を予約中..."
          gcloud compute addresses create "$ADDR_NAME" \
            --project="$PROJECT_ID" --region="$REGION" \
            --network-tier=PREMIUM --quiet
          TARGET_IP=$(gcloud compute addresses describe "$ADDR_NAME" \
            --project="$PROJECT_ID" --region="$REGION" --format='value(address)')
          if [[ -n "$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format='get(networkInterfaces[0].accessConfigs[0].name)' 2>/dev/null || true)" ]]; then
            gcloud compute instances delete-access-config "$INSTANCE_NAME" \
              --project="$PROJECT_ID" --zone="$ZONE" --access-config-name="$AC_NAME" --quiet
          fi
          gcloud compute instances add-access-config "$INSTANCE_NAME" \
            --project="$PROJECT_ID" --zone="$ZONE" \
            --access-config-name="$AC_NAME" --address="$TARGET_IP" --network-tier=PREMIUM --quiet
          IP_CHANGED="true"
        fi

        STATIC_IP_NAME="$ADDR_NAME"
        save_env
        if [[ "$VM_STATUS" == "RUNNING" ]] && [[ "$IP_CHANGED" == "true" ]]; then
          echo "[IP] GeyserMC の NetherNet 通知IP を ${TARGET_IP} へ同期して再起動中..."
          gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
            --command="sudo /usr/local/bin/mc-tune-configs.py /opt/minecraft --external-ip $(printf '%q' "$TARGET_IP") || true; sudo systemctl restart minecraft" --quiet || true
        fi
        echo "✅ 固定 IP を有効化しました: ${TARGET_IP} (${ADDR_NAME})"
        echo "   以後 stop/start してもアドレス ${TARGET_IP} (ポート 19132 / 25565) は変わりません！"
        ;;

      off)
        EXISTING_ADDR=$(gcloud compute addresses describe "$ADDR_NAME" \
          --project="$PROJECT_ID" --region="$REGION" \
          --format='value(address)' 2>/dev/null || true)
        if [[ -z "$EXISTING_ADDR" ]]; then
          echo "[INFO] 固定 IP (${ADDR_NAME}) は予約されていません。"
          STATIC_IP_NAME=""
          save_env
          exit 0
        fi
        VM_STATUS=$(gcloud compute instances describe "$INSTANCE_NAME" \
          --project="$PROJECT_ID" --zone="$ZONE" --format='get(status)' 2>/dev/null || echo "NOT_FOUND")
        if [[ "$VM_STATUS" != "NOT_FOUND" ]]; then
          CUR_IP=$(gcloud compute instances describe "$INSTANCE_NAME" \
            --project="$PROJECT_ID" --zone="$ZONE" \
            --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)
          AC_NAME=$(gcloud compute instances describe "$INSTANCE_NAME" \
            --project="$PROJECT_ID" --zone="$ZONE" \
            --format='get(networkInterfaces[0].accessConfigs[0].name)' 2>/dev/null || true)
          AC_NAME="${AC_NAME:-external-nat}"
          if [[ "$CUR_IP" == "$EXISTING_ADDR" ]]; then
            echo "[IP] VM を可変 IP (エフェメラル) に戻しています..."
            gcloud compute instances delete-access-config "$INSTANCE_NAME" \
              --project="$PROJECT_ID" --zone="$ZONE" --access-config-name="$AC_NAME" --quiet
            gcloud compute instances add-access-config "$INSTANCE_NAME" \
              --project="$PROJECT_ID" --zone="$ZONE" --access-config-name="$AC_NAME" --network-tier=PREMIUM --quiet
          fi
        fi
        echo "[IP] 予約済み固定 IP (${ADDR_NAME}: ${EXISTING_ADDR}) を解放中..."
        gcloud compute addresses delete "$ADDR_NAME" \
          --project="$PROJECT_ID" --region="$REGION" --quiet
        STATIC_IP_NAME=""
        save_env
        if [[ "$VM_STATUS" == "RUNNING" ]]; then
          NEW_IP=$(gcloud compute instances describe "$INSTANCE_NAME" \
            --project="$PROJECT_ID" --zone="$ZONE" \
            --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)
          if [[ -n "$NEW_IP" ]]; then
            gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
              --command="sudo /usr/local/bin/mc-tune-configs.py /opt/minecraft --external-ip $(printf '%q' "$NEW_IP") || true; sudo systemctl restart minecraft" --quiet || true
          fi
        fi
        echo "✅ 固定 IP を解除・解放しました（今後の固定 IP 課金はありません）。"
        ;;

      *)
        echo "使い方: bash mc-gce.sh static-ip [on|off|status]" >&2
        exit 1
        ;;
    esac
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
    ADDR_NAME="${STATIC_IP_NAME:-${INSTANCE_NAME}-ip}"
    echo "⚠️  警告: VM (${INSTANCE_NAME} @ ${ZONE})・ワールドデータ・ファイアウォール・固定IP(${ADDR_NAME}) が完全に削除されます！"
    read -r -p "本当に削除しますか？ (続行するには DELETE と入力): " confirm
    if [[ "$confirm" != "DELETE" ]]; then
      echo "キャンセルしました。"
      exit 0
    fi
    gcloud compute instances delete "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet || true
    gcloud compute firewall-rules delete "$FIREWALL_RULE" --project="$PROJECT_ID" --quiet || true
    if gcloud compute addresses describe "$ADDR_NAME" --project="$PROJECT_ID" --region="$REGION" >/dev/null 2>&1; then
      echo "[CLEANUP] 予約済み固定 IP (${ADDR_NAME} @ ${REGION}) を解放中..."
      gcloud compute addresses delete "$ADDR_NAME" --project="$PROJECT_ID" --region="$REGION" --quiet || true
    fi
    rm -f "$CONFIG_FILE"
    echo "[OK] VM・ファイアウォール・固定 IP を完全に削除しました（以降の課金は 0 円です）。"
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
