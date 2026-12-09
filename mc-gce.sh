#!/usr/bin/env bash
# ==============================================================================
# Google Cloud Hyper Minecraft Server v4 統合管理 CLI
# - 総合 Web 管理サイト (bash mc-gce.sh web -> Cloud Shell Web Preview 1クリック)
# - 10項目自律自己修復 (heal) / 最大4並列サーバー (servers) / マルチVM管理 (--vm / vms)
# - Switch フレンド自動招待 (setup-switch) / 停止中常駐＆参加自動起動 (setup-wake)
# - GCE 固定外部 IP (static-ip) / 既存 VM 無停止 v4 アップグレード (upgrade)
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_VM_OVERRIDE=""

if [[ "${1:-}" == "--vm" ]] && [[ -n "${2:-}" ]]; then
  TARGET_VM_OVERRIDE="$2"
  shift 2
fi

if [[ -n "$TARGET_VM_OVERRIDE" ]] && [[ -f "${SCRIPT_DIR}/.mc-gce.${TARGET_VM_OVERRIDE}.env" ]]; then
  CONFIG_FILE="${SCRIPT_DIR}/.mc-gce.${TARGET_VM_OVERRIDE}.env"
else
  CONFIG_FILE="${SCRIPT_DIR}/.mc-gce.env"
fi

if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
INSTANCE_NAME="${TARGET_VM_OVERRIDE:-${INSTANCE_NAME:-mc-hyper}}"
ZONE="${ZONE:-asia-northeast1-b}"
REGION="${REGION:-${ZONE%-*}}"
FIREWALL_RULE="${FIREWALL_RULE:-allow-minecraft-java-bedrock}"
STATIC_IP_NAME="${STATIC_IP_NAME:-}"

usage() {
  cat <<'EOF'
使い方: bash mc-gce.sh [--vm <VM名>] <コマンド> [引数]

★ v4.7 新機能・管理コマンド:
  setup-ultimate               ★最強おすすめ90日構成を一発構築 (v4.7 ULTRA + 15分無人停止 + disk-eco + 4vCPU + 24h Wake-on-Join + 24h永続HTTPSサイト)
  setup-portal [オプション]    ★24時間常駐・ブックマーク可能 HTTPS 管理サイトを mc-wake に構築 (Cloud Shell 不要・停止中も常時閲覧＆1タップ起動!)
                               オプション: --url / --status / --domain <独自ドメイン> / --rotate-token / --destroy
  portal                       24時間常駐 管理サイトの永続 URL とワンタップログインリンクを即座に表示 (setup-portal --url)
  web [ポート]                 総合 Web 管理サイトを安全な SSH トンネルで起動 (既定: 8080 / Cloud Shell Web Preview 対応)
  turbo [--pregen [半径]|--report]
                               6層 ULTRA 限界高速化 (カーネル/NVMe/64MB UDP/DDR5先読み/7設定/任意Chunky事前生成) を即時実行
  disk-eco                     Hyperdisk を無停止で無料ベースライン (3000 IOPS / 140 MB/s) へ変更 (90日で約 $168 節約!)
  disk-boost                   Hyperdisk を無停止で高負荷モード (10000 IOPS / 500 MB/s) へ変更
  heal [--report|--force]      10項目自律自己修復エンジンを即時実行 / 診断レポート表示
  servers <list|create|start|stop|restart|delete> [...]
                               1台の VM 内で最大 4 サーバーを並列管理 (ポート 25565-25568 / 19132-19135)
  setup-switch [オプション]    Switch / Switch 2 フレンド自動承認＆20秒自動招待 (MCXboxBroadcast) を導入＆認証
                               オプション: --status / --reauth / --disable
  setup-wake [オプション]      停止中でも Switch フレンドに「プレイ中」表示＆参加で自動起動する 24h Wake-on-Join GW を構築
                               オプション: --resize-4vcpu / --status / --reauth / --destroy
  static-ip [on|off|status]    GCE 固定外部 IP の有効化（無停止昇格対応）・解除・状態確認
  upgrade                      既存の VM をワールド保持のまま最新 v4.7 ULTRA へ自動アップグレード
  vms                          プロジェクト内の全 VM と稼働 vCPU 合計 (/ 8 vCPU 無料上限) を一覧表示

基本操作:
  start                        VM を起動し、接続先 IP (Java / 統合版) を表示
  stop                         全並列スロットを安全保存して VM を停止 (CPU/RAM 課金ストップ)
  ip                           現在の接続アドレスと固定 IP 状態を表示
  status                       VM 状態・実 CPU・オンライン人数・無人自動停止・Switch 配信・並列一覧を表示
  bench                        実 CPU モデル / AVX-512 / THP / BBR / ULTRA 6層 / Spark TPS を即時診断
  pregen [半径|status|...]     Chunky でスポーン周辺チャンクを事前生成 (既定: 半径2000)
  op <Javaプレイヤー名>        Java 版プレイヤーへ OP 権限を付与
  op-bedrock <タグ>            統合版/Switch プレイヤーへ OP 権限を付与 (先頭の . を自動補完)
  console [スロット名]         Minecraft コンソールに接続 (既定: main / Ctrl+B → D で抜ける)
  cmd "<コマンド>"             メインサーバーへ任意コマンドを送信
  extend [分|off]              最大稼働タイマーを延長 (既定: 60分 / 15分無人停止は維持)
  update [purpur|paper] [ver]  サーバー本体 & 全プラグイン (& MCXboxBroadcast) を最新へ安全更新
  backup [スロット名]          ワールドの即時バックアップを作成
  download-world [スロット名]  最新のワールドバックアップを手元へダウンロード
  ssh                          VM へ直接 SSH ログイン
  logs                         初回構築ログ (/var/log/mc-startup.log) を表示
  destroy                      VM・ファイアウォール・固定 IP を完全削除 (以降の課金 0 円)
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
  local body
  body=$(cat <<EOF
PROJECT_ID="${PROJECT_ID}"
INSTANCE_NAME="${INSTANCE_NAME}"
ZONE="${ZONE}"
REGION="${REGION}"
MACHINE_TYPE="${mt}"
FIREWALL_RULE="${FIREWALL_RULE}"
STATIC_IP_NAME="${STATIC_IP_NAME}"
EOF
)
  printf '%s\n' "$body" >"$CONFIG_FILE"
  printf '%s\n' "$body" >"${SCRIPT_DIR}/.mc-gce.${INSTANCE_NAME}.env"
}

get_static_ip_addr() {
  local name="${STATIC_IP_NAME:-${INSTANCE_NAME}-ip}"
  gcloud compute addresses describe "$name" \
    --project="$PROJECT_ID" --region="$REGION" \
    --format='value(address)' 2>/dev/null || true
}

wait_for_ssh() {
  local target="${1:-$INSTANCE_NAME}"
  local z="${2:-$ZONE}"
  echo "[WAIT] VM (${target}) の SSH 接続準備を待機中..."
  for _ in $(seq 1 24); do
    if gcloud compute ssh "$target" --project="$PROJECT_ID" --zone="$z" \
      --command="true" --quiet >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  echo "[ERROR] VM (${target}) への SSH 接続がタイムアウトしました。" >&2
  return 1
}

ensure_vm_running() {
  local status
  status=$(gcloud compute instances describe "$INSTANCE_NAME" \
    --project="$PROJECT_ID" --zone="$ZONE" --format='get(status)' 2>/dev/null || echo "NOT_FOUND")
  if [[ "$status" == "NOT_FOUND" ]]; then
    echo "[ERROR] VM (${INSTANCE_NAME} @ ${ZONE}) が見つかりません。先に bash deploy.sh を実行してください。" >&2
    exit 1
  fi
  if [[ "$status" != "RUNNING" ]]; then
    echo "[INFO] VM が停止中のため自動で起動します..."
    gcloud compute instances start "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet
    wait_for_ssh "$INSTANCE_NAME" "$ZONE"
  fi
}

sync_billing_meta() {
  # 実 GCE マシン/ディスク(IOPS・帯域)/固定IP/Wake GW 構成を VM の /etc/mc-billing-meta.json へ自動同期
  local vm_json disk_json wake_st static_ip meta_json
  vm_json=$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format=json 2>/dev/null || echo "{}")
  disk_json=$(gcloud compute disks describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format=json 2>/dev/null || echo "{}")
  static_ip=$(get_static_ip_addr)
  wake_st=$(gcloud compute instances describe "mc-wake" --project="$PROJECT_ID" --zone="us-west1-b" --format='get(status)' 2>/dev/null || echo "")
  meta_json=$(python3 - "$vm_json" "$disk_json" "$static_ip" "$wake_st" "$ZONE" <<'PYEOF'
import json, sys
vm = json.loads(sys.argv[1] or "{}")
dk = json.loads(sys.argv[2] or "{}")
mt = vm.get("machineType", "").rsplit("/", 1)[-1] or "c4d-standard-8"
sched = vm.get("scheduling", {})
is_spot = sched.get("provisioningModel") == "SPOT" or bool(sched.get("preemptible", False))
dt = dk.get("type", "").rsplit("/", 1)[-1] or ("hyperdisk-balanced" if mt.startswith(("c4-", "c4d-")) else "pd-ssd")
meta = {
    "machine_type": mt,
    "zone": sys.argv[5],
    "is_spot": is_spot,
    "disk_type": dt,
    "disk_size_gb": int(dk.get("sizeGb") or 40),
    "disk_iops": int(dk.get("provisionedIops") or (3000 if dt == "hyperdisk-balanced" else 0)),
    "disk_throughput": int(dk.get("provisionedThroughput") or (140 if dt == "hyperdisk-balanced" else 0)),
    "has_static_ip": bool(sys.argv[3].strip()),
    "has_wake_gw": sys.argv[4].strip() == "RUNNING",
}
print(json.dumps(meta))
PYEOF
)
  gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
    --command="printf '%s\n' $(printf '%q' "$meta_json") | sudo tee /etc/mc-billing-meta.json >/dev/null" \
    --quiet >/dev/null 2>&1 || true
}

upgrade_vm_to_v4() {
  echo "[UPGRADE] VM (${INSTANCE_NAME} @ ${ZONE}) を最新 v4.7 ULTRA (24h永続ポータル対応・高精度課金監視・6層限界高速化・10項目自己修復・4並列) へ更新中..."
  # ファイアウォールも 4 並列ポート対応へ自動拡張
  if gcloud compute firewall-rules describe "$FIREWALL_RULE" --project="$PROJECT_ID" >/dev/null 2>&1; then
    gcloud compute firewall-rules update "$FIREWALL_RULE" \
      --project="$PROJECT_ID" \
      --rules="tcp:25565-25568,udp:19132-19135,tcp:19132-19135" \
      --quiet >/dev/null 2>&1 || true
  fi
  gcloud compute instances add-metadata "$INSTANCE_NAME" \
    --project="$PROJECT_ID" --zone="$ZONE" \
    --metadata-from-file="startup-script=${SCRIPT_DIR}/scripts/vm-startup.sh,shutdown-script=${SCRIPT_DIR}/scripts/vm-shutdown.sh" \
    --quiet
  gcloud compute scp "${SCRIPT_DIR}/scripts/vm-startup.sh" "${INSTANCE_NAME}:/tmp/mc-startup-v4.sh" \
    --project="$PROJECT_ID" --zone="$ZONE" --quiet
  gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
    --command="sudo MC_MANUAL_UPGRADE=1 bash /tmp/mc-startup-v4.sh </dev/null && rm -f /tmp/mc-startup-v4.sh" --quiet
  sync_billing_meta
  echo "[OK] VM の v4.7 ULTRA アップグレードが完了しました！（ワールドデータは完全保持されています）"
}

ensure_vm_v4() {
  if gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
    --command="test -x /usr/local/bin/mc-panel.py && test -x /usr/local/bin/mc-healer.py && test -x /usr/local/bin/mc-turbo && test -x /usr/local/bin/mc-billing.py && grep -q 'is_allowed_client_ip' /opt/mc-tools/mc_panel.py 2>/dev/null" --quiet >/dev/null 2>&1; then
    return 0
  fi
  upgrade_vm_to_v4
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
    echo "🌐 Web 管理サイトを開くには: bash mc-gce.sh web"
    ;;

  stop)
    require_project
    echo "[STOP] 全ワールドを安全保存してから VM (${INSTANCE_NAME}) を停止中..."
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="for s in \$(systemctl list-units --type=service --state=active --no-legend 'minecraft*.service' | awk '{print \$1}'); do sudo systemctl stop \"\$s\" || true; done" \
      --quiet 2>/dev/null || true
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

  vms)
    require_project
    echo "================================================================"
    echo " 🖥️ プロジェクト (${PROJECT_ID}) の全 VM と vCPU 使用状況"
    echo "================================================================"
    gcloud compute instances list --project="$PROJECT_ID" \
      --format='table(name,zone.basename(),machineType.basename(),status,networkInterfaces[0].accessConfigs[0].natIP:label=EXTERNAL_IP)'
    echo "----------------------------------------------------------------"
    python3 - "$PROJECT_ID" <<'PYEOF'
import json, re, subprocess, sys
out = subprocess.check_output(["gcloud", "compute", "instances", "list", "--project", sys.argv[1], "--format=json"]).decode()
vms = json.loads(out or "[]")
running_vcpu = 0
for v in vms:
    if v.get("status") != "RUNNING":
        continue
    mt = v.get("machineType", "").rsplit("/", 1)[-1]
    if mt in ("e2-micro", "e2-small", "e2-medium"):
        running_vcpu += 2
    else:
        m = re.search(r"-(\d+)$", mt)
        running_vcpu += int(m.group(1)) if m else 1
print(f"  現在稼働中の合計 vCPU : {running_vcpu} / 8 vCPU (無料トライアル同時上限)")
print(f"  残り同時起動可能 vCPU : {max(0, 8 - running_vcpu)} vCPU (停止中 VM は vCPU を消費しません)")
PYEOF
    echo "================================================================"
    ;;

  upgrade)
    require_project
    ensure_vm_running
    upgrade_vm_to_v4
    ;;

  web)
    require_project
    LOCAL_PORT="${1:-8080}"
    if ! [[ "$LOCAL_PORT" =~ ^[0-9]+$ ]] || [[ "$LOCAL_PORT" -lt 1024 ]] || [[ "$LOCAL_PORT" -gt 65535 ]]; then
      echo "[ERROR] ポート番号は 1024〜65535 で指定してください: ${LOCAL_PORT}" >&2
      exit 1
    fi
    # 24時間常駐ポータルが構築済みなら URL も併記
    WAKE_DOM=$(gcloud compute ssh "mc-wake" --project="$PROJECT_ID" --zone="us-west1-b" \
      --command="cat /opt/mc-wake/portal.domain 2>/dev/null || true" --quiet 2>/dev/null | tr -d '\r\n' || true)
    if [[ -n "$WAKE_DOM" ]]; then
      echo "💡 ヒント: 24時間常駐ブックマークサイトが稼働中です → https://${WAKE_DOM}/"
      echo "   (URL・ワンタップリンク確認は: bash mc-gce.sh portal)"
    fi
    ensure_vm_running
    ensure_vm_v4
    sync_billing_meta
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo systemctl enable --now mc-panel.service" --quiet >/dev/null 2>&1 || true
    TOKEN=$(gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo cat /etc/mc-panel.token" --quiet | tr -d '\r\n')
    echo "=================================================================="
    echo " 🌐 GCE Hyper Minecraft 総合 Web 管理サイト (安全 SSH トンネル接続)"
    echo "=================================================================="
    echo "  🔑 アクセストークン : ${TOKEN}"
    if [[ -n "${WEB_HOST:-}" ]]; then
      echo "  🔗 Cloud Shell 直リンク :"
      echo "     https://${LOCAL_PORT}-${WEB_HOST}/?token=${TOKEN}"
      echo "  ※ または Cloud Shell 右上「ウェブでプレビュー」→「ポート ${LOCAL_PORT}」を開き、"
      echo "    上のトークンを貼り付けてログインしてください。"
    else
      echo "  🔗 ブラウザ URL :"
      echo "     http://localhost:${LOCAL_PORT}/?token=${TOKEN}"
    fi
    echo "  ※ 閉じるには [Ctrl + C] を押してください（ゲームサーバーは止まりません）"
    echo "=================================================================="
    exec gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" -- \
      -4 -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -L "127.0.0.1:${LOCAL_PORT}:127.0.0.1:8765"
    ;;

  portal)
    require_project
    exec bash "${SCRIPT_DIR}/mc-gce.sh" --vm "$INSTANCE_NAME" setup-portal --url
    ;;

  setup-portal)
    require_project
    WAKE_NAME="mc-wake"
    WAKE_ZONE="us-west1-b"
    WAKE_REGION="us-west1"
    WAKE_IP_NAME="mc-wake-ip"
    PORTAL_FW="allow-minecraft-wake-portal"
    INTERNAL_FW="allow-minecraft-panel-internal"
    PORTAL_MODE="install"
    CUSTOM_DOMAIN=""
    ROTATE_TOKEN="false"
    NO_TOKYO_START="false"
    PRESET_TOKEN=""

    while [[ $# -gt 0 ]]; do
      case "$1" in
        --url) PORTAL_MODE="url"; shift ;;
        --status) PORTAL_MODE="status"; shift ;;
        --destroy) PORTAL_MODE="destroy"; shift ;;
        --rotate-token) ROTATE_TOKEN="true"; shift ;;
        --no-tokyo-start) NO_TOKYO_START="true"; shift ;;
        --domain)
          CUSTOM_DOMAIN="${2:-}"
          if [[ -z "$CUSTOM_DOMAIN" ]] || ! [[ "$CUSTOM_DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]]; then
            echo "[ERROR] 不正なドメイン形式です: ${CUSTOM_DOMAIN}" >&2
            exit 1
          fi
          shift 2
          ;;
        --token)
          PRESET_TOKEN="${2:-}"
          shift 2
          ;;
        -h|--help)
          echo "使い方: bash mc-gce.sh setup-portal [--url|--status|--domain <独自ドメイン>|--rotate-token|--destroy]"
          exit 0
          ;;
        *) echo "[ERROR] 不明なオプション: $1" >&2; exit 1 ;;
      esac
    done

    if [[ "$PORTAL_MODE" == "destroy" ]]; then
      echo "[PORTAL] 24時間常駐 Web ポータル (HTTPS / Caddy) を停止・解除します..."
      gcloud compute firewall-rules delete "$PORTAL_FW" --project="$PROJECT_ID" --quiet 2>/dev/null || true
      gcloud compute firewall-rules delete "$INTERNAL_FW" --project="$PROJECT_ID" --quiet 2>/dev/null || true
      if gcloud compute instances describe "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" >/dev/null 2>&1; then
        gcloud compute ssh "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" --command="
          sudo systemctl disable --now mc-wake-portal.service caddy.service 2>/dev/null || true
          sudo rm -f /opt/mc-wake/portal.domain
        " --quiet 2>/dev/null || true
      fi
      echo "[OK] 24時間常駐 Web ポータルを無効化しました（Wake-on-Join Switch 配信は継続します）。"
      exit 0
    fi

    WAKE_ST=$(gcloud compute instances describe "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
      --format='get(status)' 2>/dev/null || echo "NOT_FOUND")
    if [[ "$WAKE_ST" == "NOT_FOUND" ]]; then
      echo "=================================================================="
      echo " ℹ️  24時間常駐ゲートウェイ (${WAKE_NAME}) がまだ構築されていません"
      echo "=================================================================="
      echo "  以下の一発コマンドで「15分無人停止 + disk-eco + 4vCPU + 24h Wake-on-Join"
      echo "  + 24時間常駐ブックマーク HTTPS サイト」をすべて自動構築できます:"
      echo "    bash mc-gce.sh setup-ultimate"
      echo "=================================================================="
      exit 1
    fi

    if [[ "$PORTAL_MODE" == "url" ]] || [[ "$PORTAL_MODE" == "status" ]]; then
      if [[ "$WAKE_ST" != "RUNNING" ]]; then
        echo "[WARN] ${WAKE_NAME} は現在停止中 (${WAKE_ST}) です。'bash mc-gce.sh setup-portal' で起動・再構成してください。"
        exit 1
      fi
      P_DOM=$(gcloud compute ssh "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
        --command="sudo cat /opt/mc-wake/portal.domain 2>/dev/null || true" --quiet | tr -d '\r\n')
      P_TOK=$(gcloud compute ssh "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
        --command="sudo cat /opt/mc-wake/portal.token 2>/dev/null || true" --quiet | tr -d '\r\n')
      if [[ -z "$P_DOM" ]] || [[ -z "$P_TOK" ]]; then
        echo "[INFO] 24時間常駐 Web ポータルは未構成です。'bash mc-gce.sh setup-portal' を実行してください。"
        exit 1
      fi
      echo "=================================================================="
      echo " 🌐 24時間常駐 永続 Web 管理ポータル (Cloud Shell 不要 / 停止中も常時OK)"
      echo "=================================================================="
      echo "  📌 永続ブックマーク URL :"
      echo "     https://${P_DOM}/"
      echo ""
      echo "  🔑 初回ワンタップログイン URL (1回開くと 30日間自動ログイン):"
      echo "     https://${P_DOM}/?token=${P_TOK}"
      echo ""
      echo "  🔐 アクセストークン : ${P_TOK}"
      echo "=================================================================="
      if [[ "$PORTAL_MODE" == "status" ]]; then
        gcloud compute ssh "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
          --command="printf '  サービス状態: '; sudo systemctl is-active mc-wake-portal caddy mc-wake-proxy mc-wake-xbox | tr '\n' ' '; echo ''" --quiet || true
      fi
      exit 0
    fi

    echo "=================================================================="
    echo " 🌐 24時間常駐・ブックマーク可能 HTTPS Web 管理サイト構築 (v4.7)"
    echo "   - Cloud Shell を閉じても / 東京サーバー停止中でも 24時間アクセス可能"
    echo "   - mc-wake (常時無料枠 e2-micro) に自動 HTTPS + 256-bit 認証を設置"
    echo "   - 東京フル8タブ管理パネルはプライベート VPC 経由で安全透過接続"
    echo "=================================================================="

    if [[ "$WAKE_ST" != "RUNNING" ]]; then
      echo "[PORTAL 1/5] ${WAKE_NAME} を起動中..."
      gcloud compute instances start "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" --quiet
      wait_for_ssh "$WAKE_NAME" "$WAKE_ZONE"
    fi

    # 1) mc-wake の外部 IP を無停止で固定 IP へ昇格 (稼働中 IPv4 は可変も固定も同額 $0.005/h -> 追加料金 $0!)
    echo "[PORTAL 1/5] ${WAKE_NAME} の URL を永久固定化 (稼働中 IP を追加料金 \$0 で固定 IP 昇格)..."
    WAKE_IP=$(gcloud compute instances describe "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
      --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)
    if [[ -n "$WAKE_IP" ]] && ! gcloud compute addresses describe "$WAKE_IP_NAME" --project="$PROJECT_ID" --region="$WAKE_REGION" >/dev/null 2>&1; then
      gcloud compute addresses create "$WAKE_IP_NAME" \
        --project="$PROJECT_ID" --region="$WAKE_REGION" \
        --addresses="$WAKE_IP" --network-tier=PREMIUM --quiet >/dev/null 2>&1 || true
    fi
    echo "  ✅ 永続 IP: ${WAKE_IP}"

    # 2) 最小権限ファイアウォール設定 (外部: mc-wake 80/443 のみ / 内部 VPC: mc-wake -> mc-hyper 8765 のみ)
    echo "[PORTAL 2/5] 最小権限ファイアウォール (HTTPS 公開 + 東京パネル VPC 内部限定) を設定中..."
    if ! gcloud compute firewall-rules describe "$PORTAL_FW" --project="$PROJECT_ID" >/dev/null 2>&1; then
      gcloud compute firewall-rules create "$PORTAL_FW" \
        --project="$PROJECT_ID" --direction=INGRESS --priority=1000 --network=default \
        --action=ALLOW --rules=tcp:80,tcp:443 --source-ranges=0.0.0.0/0 --target-tags=mc-wake-gw --quiet
    fi
    if ! gcloud compute firewall-rules describe "$INTERNAL_FW" --project="$PROJECT_ID" >/dev/null 2>&1; then
      gcloud compute firewall-rules create "$INTERNAL_FW" \
        --project="$PROJECT_ID" --direction=INGRESS --priority=1000 --network=default \
        --action=ALLOW --rules=tcp:8765 --source-tags=mc-wake-gw --target-tags=minecraft-server --quiet
    fi

    # 3) 東京メイン VM の v4.7 対応＆256-bit トークン同期
    echo "[PORTAL 3/5] 東京メイン VM (${INSTANCE_NAME}) との 256-bit 認証トークン＆プライベート VPC 接続を同期中..."
    MAIN_ST=$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format='get(status)' 2>/dev/null || echo "NOT_FOUND")
    MAIN_MT=$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format='value(machineType.basename())' 2>/dev/null || echo "")
    SYNC_TOKEN="$PRESET_TOKEN"

    if [[ "$MAIN_ST" != "RUNNING" ]] && [[ "$MAIN_ST" != "NOT_FOUND" ]] && [[ "$NO_TOKYO_START" != "true" ]] && [[ "$MAIN_MT" != *-8 ]]; then
      echo "  [INFO] 東京 VM (${MAIN_MT}) を一時起動して最新 v4.7 パネル＆トークンを同期します..."
      ensure_vm_running
      MAIN_ST="RUNNING"
    fi

    if [[ "$MAIN_ST" == "RUNNING" ]]; then
      ensure_vm_v4
      sync_billing_meta
      if [[ "$ROTATE_TOKEN" == "true" ]]; then
        SYNC_TOKEN=$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')
        printf '%s\n' "$SYNC_TOKEN" | gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
          --command="sudo bash -c 'umask 077 && cat >/etc/mc-panel.token && chmod 600 /etc/mc-panel.token && systemctl restart mc-panel.service'" --quiet
      else
        gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
          --command="sudo systemctl enable --now mc-panel.service" --quiet >/dev/null 2>&1 || true
        SYNC_TOKEN=$(gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
          --command="for _ in \$(seq 1 10); do sudo test -s /etc/mc-panel.token && break; sleep 1; done; sudo cat /etc/mc-panel.token 2>/dev/null || true" --quiet | tr -d '\r\n')
      fi
    fi

    if [[ -z "$SYNC_TOKEN" ]]; then
      if [[ "$ROTATE_TOKEN" != "true" ]]; then
        SYNC_TOKEN=$(gcloud compute ssh "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
          --command="sudo cat /opt/mc-wake/portal.token 2>/dev/null || true" --quiet | tr -d '\r\n')
      fi
      [[ -z "$SYNC_TOKEN" ]] && SYNC_TOKEN=$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')
    fi

    # 4) mc-wake へ 24h ポータル + Caddy 2 を配備 (既存 Xbox 認証キャッシュは完全保持!)
    echo "[PORTAL 4/5] ${WAKE_NAME} へ 24時間ポータル＆自動 HTTPS (Caddy 2) を配備中..."
    gcloud compute instances add-metadata "$WAKE_NAME" \
      --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
      --metadata="target-project=${PROJECT_ID},target-zone=${ZONE},target-instance=${INSTANCE_NAME}" \
      --metadata-from-file="startup-script=${SCRIPT_DIR}/scripts/wake-gateway-startup.sh" \
      --quiet >/dev/null 2>&1 || true
    gcloud compute scp \
      "${SCRIPT_DIR}/scripts/wake-gateway-startup.sh" \
      "${SCRIPT_DIR}/vm-files/mc_wake_portal.py" \
      "${SCRIPT_DIR}/vm-files/mc-wake-portal-ui.html" \
      "${SCRIPT_DIR}/vm-files/mc_wake_proxy.py" \
      "${WAKE_NAME}:/tmp/" \
      --project="$PROJECT_ID" --zone="$WAKE_ZONE" --quiet

    printf '%s\n' "$SYNC_TOKEN" | gcloud compute ssh "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
      --command="sudo mkdir -p /opt/mc-wake && sudo bash -c 'umask 077 && cat >/opt/mc-wake/portal.token && chmod 600 /opt/mc-wake/portal.token'" --quiet
    gcloud compute ssh "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" --command="
      sudo mv /tmp/mc_wake_portal.py /opt/mc-wake/mc-wake-portal.py
      sudo mv /tmp/mc-wake-portal-ui.html /opt/mc-wake/mc-wake-portal-ui.html
      sudo mv /tmp/mc_wake_proxy.py /opt/mc-wake/mc-wake-proxy.py
      sudo chmod +x /opt/mc-wake/mc-wake-portal.py /opt/mc-wake/mc-wake-proxy.py
      sudo MC_WAKE_MANUAL=1 bash /tmp/wake-gateway-startup.sh </dev/null
      sudo rm -f /tmp/wake-gateway-startup.sh
      sudo systemctl restart mc-wake-portal.service
      if ! sudo systemctl is-active --quiet mc-wake-portal.service; then
        sudo journalctl -u mc-wake-portal.service -n 20 --no-pager >&2 || true
      fi
    " --quiet

    # 5) 自動 HTTPS 証明書発行 (sslip.io -> nip.io -> 自己署名TLS)
    echo "[PORTAL 5/5] 自動 HTTPS 証明書を発行＆疎通検証中 (最大 30 秒)..."
    TLS_RES=$(gcloud compute ssh "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
      --command="sudo /opt/mc-wake/configure-caddy.sh $(printf '%q' "$CUSTOM_DOMAIN") </dev/null" --quiet \
      | grep -E '^HTTPS_(TRUSTED|INTERNAL)\|' | tail -n 1 | tr -d '\r\n' || true)
    TLS_KIND="${TLS_RES%%|*}"
    TLS_HOST="${TLS_RES#*|}"
    [[ -z "$TLS_HOST" || "$TLS_HOST" == "$TLS_RES" ]] && TLS_HOST="${WAKE_IP//./-}.sslip.io"

    echo ""
    echo "=================================================================="
    echo " 🎉 24時間常駐・ブックマーク可能 Web 管理サイトが完成しました！"
    echo "=================================================================="
    echo "  📌 永続ブックマーク URL (スマホ・PC共通 / サーバー停止中も24時間OK):"
    echo "     https://${TLS_HOST}/"
    echo ""
    echo "  🔑 初回ワンタップログイン URL (最初に1回開けば30日間自動ログイン):"
    echo "     https://${TLS_HOST}/?token=${SYNC_TOKEN}"
    echo ""
    echo "  🔐 アクセストークン : ${SYNC_TOKEN}"
    if [[ "$TLS_KIND" == "HTTPS_TRUSTED" ]]; then
      echo "  🔒 SSL 証明書       : ✅ 公式ブラウザ信頼 HTTPS 証明書 (警告なし)"
    else
      echo "  🔒 SSL 証明書       : ⚠️ 自己署名 HTTPS (初回のみブラウザで「詳細→アクセス」を選択)"
    fi
    echo "  💡 URL を忘れたらいつでも: bash mc-gce.sh portal"
    echo "=================================================================="
    ;;

  setup-ultimate)
    require_project
    echo "=================================================================="
    echo " 🏆 最強90日運用モード 一発セットアップ (setup-ultimate v4.7)"
    echo "   1) v4.7 ULTRA 6層限界高速化 & 高精度課金監視 + 動的RAMクランプ"
    echo "   2) 15分無人・無操作 自動停止 (IDLE_STOP_MIN=15) を確実有効化"
    echo "   3) Hyperdisk 無料ベースライン化 (3000 IOPS / 140 MB/s -> 90日で約 \$168 節約)"
    echo "   4) 東京メイン機を 4 vCPU (同じ Zen 5 4.1GHz) へ安全調整"
    echo "   5) 24時間常駐 Wake-on-Join GW (e2-micro @ us-west1-b) を構築"
    echo "   6) 24時間常駐 ブックマーク可能 HTTPS 管理サイトを自動構築！"
    echo "      ※ 合計 6 / 8 vCPU で \$300 無料トライアル完全対応・毎日約12時間×90日余裕！"
    echo "=================================================================="

    echo "[STEP 1/5] 東京メイン VM (${INSTANCE_NAME}) を最新 v4.7 ULTRA へアップグレード＆15分無人自動停止を確定中..."
    ensure_vm_running
    upgrade_vm_to_v4
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --command="
      if [[ -f /etc/mc-watchdog.env ]]; then
        if grep -q '^IDLE_STOP_MIN=' /etc/mc-watchdog.env; then
          sudo sed -i 's/^IDLE_STOP_MIN=.*/IDLE_STOP_MIN=\"15\"/' /etc/mc-watchdog.env
        else
          echo 'IDLE_STOP_MIN=\"15\"' | sudo tee -a /etc/mc-watchdog.env >/dev/null
        fi
      else
        printf 'AUTO_STOP_MIN=\"65\"\nIDLE_STOP_MIN=\"15\"\nSTARTUP_GRACE_MIN=\"5\"\n' | sudo tee /etc/mc-watchdog.env >/dev/null
      fi
      sudo systemctl enable --now mc-watchdog.timer mc-healer.timer mc-panel.service
    " --quiet
    ULT_TOKEN=$(gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="for _ in \$(seq 1 10); do sudo test -s /etc/mc-panel.token && break; sleep 1; done; sudo cat /etc/mc-panel.token 2>/dev/null || true" --quiet | tr -d '\r\n')
    echo "[OK] 15分無人・無操作自動停止 (IDLE_STOP_MIN=15) を確実有効化しました！"

    echo "[STEP 2/5] Hyperdisk を無停止で無料ベースライン (3000 IOPS / 140 MB/s) へ最適化中..."
    DISK_TYPE_CUR=$(gcloud compute disks describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --format='value(type.basename())' 2>/dev/null || echo "")
    if [[ "$DISK_TYPE_CUR" == hyperdisk-* ]]; then
      gcloud compute disks update "$INSTANCE_NAME" \
        --project="$PROJECT_ID" --zone="$ZONE" \
        --provisioned-iops=3000 --provisioned-throughput=140 --quiet
      echo "[OK] Hyperdisk 無料ベースライン化完了 (停止中ディスク費 約 \$60/月 -> 約 \$4/月)！"
    else
      echo "[INFO] 現在のディスク種別 (${DISK_TYPE_CUR:-不明}) は超過 IOPS 課金がないためスキップします。"
    fi

    echo "[STEP 3/5] 課金台帳メタデータを最新構成 (4vCPU + disk-eco + 24h Wake GW) へ事前同期中..."
    MAIN_MT_PRE=$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --format='value(machineType.basename())' 2>/dev/null || echo "c4d-standard-4")
    TARGET_MT_PRE="$MAIN_MT_PRE"
    [[ "$MAIN_MT_PRE" == *-8 ]] && TARGET_MT_PRE="${MAIN_MT_PRE%-8}-4"
    sync_billing_meta
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --command="sudo python3 -c 'import json,os,sys; p=\"/etc/mc-billing-meta.json\"; d=json.load(open(p)) if os.path.exists(p) else {}; d[\"machine_type\"]=sys.argv[1]; d[\"disk_iops\"]=3000 if str(d.get(\"disk_type\",\"\")).startswith(\"hyperdisk\") else int(d.get(\"disk_iops\") or 0); d[\"disk_throughput\"]=140 if str(d.get(\"disk_type\",\"\")).startswith(\"hyperdisk\") else int(d.get(\"disk_throughput\") or 0); d[\"has_wake_gw\"]=True; json.dump(d,open(p,\"w\"))' $(printf '%q' "$TARGET_MT_PRE")" --quiet >/dev/null 2>&1 || true

    echo "[STEP 4/5] 東京機 4 vCPU 調整 & 24時間 Wake-on-Join ゲートウェイを構築中..."
    bash "${SCRIPT_DIR}/mc-gce.sh" --vm "$INSTANCE_NAME" setup-wake --resize-4vcpu --no-tail

    echo "[STEP 5/5] 24時間常駐 ブックマーク可能 HTTPS 管理サイトを構築中..."
    bash "${SCRIPT_DIR}/mc-gce.sh" --vm "$INSTANCE_NAME" setup-portal --no-tokyo-start --token "$ULT_TOKEN"

    # Xbox 認証が未完了の場合のみ認証ログを表示（認証済みならそのまま即完了！）
    if ! gcloud compute ssh "mc-wake" --project="$PROJECT_ID" --zone="us-west1-b" \
      --command="sudo grep -q 'Creation of Xbox LIVE session was successful!' /var/log/mc-wake-xbox.log 2>/dev/null" --quiet >/dev/null 2>&1; then
      echo ""
      echo "=================================================================="
      echo " 🔐 初回 Xbox Live 認証ログを表示します（上の 24h 管理サイト内からも確認可能！）"
      echo "    https://www.microsoft.com/link とコードが出たら専用サブ垢でログイン！"
      echo "    認証成功を確認したら Ctrl+C で戻れます。"
      echo "=================================================================="
      gcloud compute ssh "mc-wake" --project="$PROJECT_ID" --zone="us-west1-b" \
        -- -t "sudo tail -n 30 -f /var/log/mc-wake-xbox.log"
    else
      echo "✅ Switch 24h Xbox Live 認証もすでに完了しています！上のブックマーク URL から今すぐ管理できます！"
    fi
    ;;

  disk-eco)
    require_project
    DISK_TYPE_CUR=$(gcloud compute disks describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --format='value(type.basename())' 2>/dev/null || echo "")
    if [[ "$DISK_TYPE_CUR" != hyperdisk-* ]]; then
      echo "[INFO] 現在のディスク種別は ${DISK_TYPE_CUR:-不明} です（Hyperdisk 超過 IOPS 課金はありません）。"
      exit 0
    fi
    echo "[DISK] Hyperdisk (${INSTANCE_NAME} @ ${ZONE}) を無停止で無料ベースライン (3000 IOPS / 140 MB/s) へ変更中..."
    gcloud compute disks update "$INSTANCE_NAME" \
      --project="$PROJECT_ID" --zone="$ZONE" \
      --provisioned-iops=3000 --provisioned-throughput=140 --quiet
    sync_billing_meta
    echo "✅ 無料ベースライン (3000 IOPS / 140 MB/s) へ変更完了！（停止中のディスク維持費が約 \$60/月 → 約 \$4/月へ激減、90日で約 \$168 節約！）"
    ;;

  disk-boost)
    require_project
    DISK_TYPE_CUR=$(gcloud compute disks describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --format='value(type.basename())' 2>/dev/null || echo "")
    if [[ "$DISK_TYPE_CUR" != hyperdisk-* ]]; then
      echo "[INFO] 現在のディスク種別 (${DISK_TYPE_CUR:-不明}) は Hyperdisk ではないためスキップしました。"
      exit 0
    fi
    echo "[DISK] Hyperdisk (${INSTANCE_NAME} @ ${ZONE}) を無停止で高負荷モード (10000 IOPS / 500 MB/s) へ変更中..."
    gcloud compute disks update "$INSTANCE_NAME" \
      --project="$PROJECT_ID" --zone="$ZONE" \
      --provisioned-iops=10000 --provisioned-throughput=500 --quiet
    sync_billing_meta
    echo "✅ 高負荷モード (10000 IOPS / 500 MB/s) へ変更完了！（※停止中も超過 IOPS/帯域の課金が発生します）"
    ;;

  turbo)
    require_project
    ensure_vm_running
    ensure_vm_v4
    TURBO_MODE="apply"
    PREGEN_RAD=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --report) TURBO_MODE="report"; shift ;;
        --pregen)
          if [[ -n "${2:-}" ]] && [[ "$2" =~ ^[0-9]+$ ]]; then
            PREGEN_RAD="$2"; shift 2
          else
            PREGEN_RAD="1500"; shift
          fi
          ;;
        -h|--help)
          echo "使い方: bash mc-gce.sh turbo [--pregen [半径ブロック数]|--report]"
          exit 0
          ;;
        *) echo "[ERROR] 不明なオプション: $1" >&2; exit 1 ;;
      esac
    done
    if [[ "$TURBO_MODE" == "report" ]]; then
      gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
        --command="sudo /usr/local/bin/mc-turbo --report /opt/minecraft"
    else
      gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
        --command="sudo /usr/local/bin/mc-turbo --apply /opt/minecraft"
      if [[ -n "$PREGEN_RAD" ]]; then
        echo "[ULTRA] Chunky でスポーン周辺 半径 ${PREGEN_RAD} ブロックの事前生成を開始します..."
        gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
          --command="sudo /usr/local/bin/mc-pregen $(printf '%q' "$PREGEN_RAD")"
      fi
    fi
    ;;

  heal)
    require_project
    ensure_vm_running
    ensure_vm_v4
    REMOTE_ARGS=""
    for a in "$@"; do
      REMOTE_ARGS+=" $(printf '%q' "$a")"
    done
    if [[ -z "$REMOTE_ARGS" ]]; then
      REMOTE_ARGS=" --force"
    fi
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-healer.py${REMOTE_ARGS}"
    ;;

  servers)
    require_project
    ensure_vm_running
    ensure_vm_v4
    if [[ $# -eq 0 ]]; then
      set -- list
    fi
    REMOTE_ARGS=""
    for a in "$@"; do
      REMOTE_ARGS+=" $(printf '%q' "$a")"
    done
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-multi.py${REMOTE_ARGS}"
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
        echo "[INFO] VM は現在停止中 (${STATUS}) です。"
        exit 0
      fi
      ensure_vm_running
    fi
    ensure_vm_v4
    REMOTE_ARGS=""
    for a in "$@"; do
      REMOTE_ARGS+=" $(printf '%q' "$a")"
    done
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      -- -t "sudo /usr/local/bin/mc-setup-switch${REMOTE_ARGS}"
    ;;

  setup-wake)
    require_project
    WAKE_NAME="mc-wake"
    WAKE_ZONE="us-west1-b"
    WAKE_REGION="us-west1"
    WAKE_IP_NAME="mc-wake-ip"
    WAKE_FW="allow-minecraft-wake-java"
    WAKE_MODE="install"
    RESIZE_4="false"
    NO_TAIL="false"
    for arg in "$@"; do
      case "$arg" in
        --resize-4vcpu) RESIZE_4="true" ;;
        --no-tail) NO_TAIL="true" ;;
        --status) WAKE_MODE="status" ;;
        --reauth) WAKE_MODE="reauth" ;;
        --destroy) WAKE_MODE="destroy" ;;
        -h|--help)
          echo "使い方: bash mc-gce.sh setup-wake [--resize-4vcpu|--status|--reauth|--destroy]"
          exit 0
          ;;
        *) echo "[ERROR] 不明なオプション: $arg" >&2; exit 1 ;;
      esac
    done

    if [[ "$WAKE_MODE" == "destroy" ]]; then
      echo "[WAKE] 24時間 Wake-on-Join ゲートウェイ (${WAKE_NAME}) と関連ファイアウォール・固定IP を削除します..."
      gcloud compute instances delete "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" --quiet || true
      gcloud compute firewall-rules delete "$WAKE_FW" --project="$PROJECT_ID" --quiet 2>/dev/null || true
      gcloud compute firewall-rules delete "allow-minecraft-wake-portal" --project="$PROJECT_ID" --quiet 2>/dev/null || true
      gcloud compute firewall-rules delete "allow-minecraft-panel-internal" --project="$PROJECT_ID" --quiet 2>/dev/null || true
      if gcloud compute addresses describe "$WAKE_IP_NAME" --project="$PROJECT_ID" --region="$WAKE_REGION" >/dev/null 2>&1; then
        echo "[CLEANUP] Wake 固定 IP (${WAKE_IP_NAME} @ ${WAKE_REGION}) を解放中..."
        gcloud compute addresses delete "$WAKE_IP_NAME" --project="$PROJECT_ID" --region="$WAKE_REGION" --quiet || true
      fi
      # 東京メイン側で退避していた MCXboxBroadcast 拡張があれば復元
      MAIN_ST=$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format='get(status)' 2>/dev/null || echo "")
      if [[ "$MAIN_ST" == "RUNNING" ]]; then
        gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --command="
          EXT_DIR=/opt/minecraft/plugins/Geyser-Spigot/extensions
          if [[ -f \"\${EXT_DIR}/MCXboxBroadcastExtension.jar.disabled-by-wake\" ]]; then
            sudo mv \"\${EXT_DIR}/MCXboxBroadcastExtension.jar.disabled-by-wake\" \"\${EXT_DIR}/MCXboxBroadcastExtension.jar\"
            sudo systemctl restart minecraft || true
          fi
        " --quiet 2>/dev/null || true
      fi
      echo "[OK] Wake ゲートウェイおよび 24h ポータルリソースを完全削除しました。"
      exit 0
    fi

    if [[ "$WAKE_MODE" == "status" ]]; then
      gcloud compute instances describe "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
        --format='table(name,zone.basename(),machineType.basename(),status,networkInterfaces[0].accessConfigs[0].natIP:label=WAKE_IP)' 2>/dev/null \
        || { echo "[INFO] Wake ゲートウェイ (${WAKE_NAME}) は未構築です。"; exit 0; }
      gcloud compute ssh "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
        --command="sudo systemctl is-active mc-wake-proxy mc-wake-xbox; sudo tail -n 15 /var/log/mc-wake-xbox.log" --quiet || true
      exit 0
    fi

    # 8 vCPU 無料トライアル枠チェック
    MAIN_MT=$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --format='value(machineType.basename())' 2>/dev/null || echo "")
    if [[ "$MAIN_MT" == *-8 ]] && [[ "$RESIZE_4" != "true" ]]; then
      echo "=================================================================="
      echo " ⚠️  無料トライアル 8 vCPU 同時上限の事前チェック"
      echo "=================================================================="
      echo "  現在の東京メイン機は ${MAIN_MT} (8 vCPU) です。"
      echo "  常時無料枠の Wake ゲートウェイ (e2-micro = 2 vCPU) と同時稼働すると"
      echo "  合計 10 vCPU となり、無料トライアルの 8 vCPU 上限を超過します。"
      echo ""
      echo "  ✅ 解決策 (同じ AMD Zen 5 4.1 GHz 最速クロック＆ワールド保持のまま):"
      echo "     bash mc-gce.sh setup-wake --resize-4vcpu"
      echo "     → 東京機を c4d-standard-4 (4 vCPU / 15GB RAM) に変更し、"
      echo "       合計 6 vCPU (<= 8 vCPU) で 24h Wake-on-Join と完全両立させます！"
      echo "  ※ すでに有料アカウントへアップグレード済みの場合は、そのまま続行可能です。"
      echo "=================================================================="
      read -r -p "  東京機を 4 vCPU へ自動調整して Wake ゲートウェイを構築しますか？ [Y/n]: " ans
      if [[ ! "$ans" =~ ^[Nn]$ ]]; then
        RESIZE_4="true"
      fi
    fi

    # 東京メイン機が稼働中で MCXboxBroadcast 拡張が有効な場合、同一サブ垢のセッション競合を防ぐため自動退避
    MAIN_ST=$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format='get(status)' 2>/dev/null || echo "")
    if [[ "$MAIN_ST" == "RUNNING" ]]; then
      gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --command="
        EXT_DIR=/opt/minecraft/plugins/Geyser-Spigot/extensions
        if [[ -f \"\${EXT_DIR}/MCXboxBroadcastExtension.jar\" ]]; then
          echo '[WAKE] 東京メイン側の重複 MCXboxBroadcast 拡張を一時退避します（Wake GW 側で一元配信）...'
          sudo mv \"\${EXT_DIR}/MCXboxBroadcastExtension.jar\" \"\${EXT_DIR}/MCXboxBroadcastExtension.jar.disabled-by-wake\"
          sudo systemctl restart minecraft || true
        fi
      " --quiet 2>/dev/null || true
    fi

    if [[ "$RESIZE_4" == "true" ]] && [[ "$MAIN_MT" == *-8 ]]; then
      NEW_MT="${MAIN_MT%-8}-4"
      echo "[WAKE] 東京メイン機 (${INSTANCE_NAME}) を ${MAIN_MT} -> ${NEW_MT} (4 vCPU / 同じ最速クロック) へ安全変更中..."
      gcloud compute instances stop "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet || true
      gcloud compute instances set-machine-type "$INSTANCE_NAME" \
        --project="$PROJECT_ID" --zone="$ZONE" --machine-type="$NEW_MT" --quiet
      MACHINE_TYPE="$NEW_MT"
      save_env
      echo "[OK] ${NEW_MT} へ変更完了（4 vCPU + e2-micro 2 vCPU = 合計 6 vCPU で無料トライアル完全対応！）"
    fi

    if ! gcloud compute firewall-rules describe "$WAKE_FW" --project="$PROJECT_ID" >/dev/null 2>&1; then
      gcloud compute firewall-rules create "$WAKE_FW" \
        --project="$PROJECT_ID" --direction=INGRESS --priority=1000 --network=default \
        --action=ALLOW --rules=tcp:25565 --source-ranges=0.0.0.0/0 --target-tags=mc-wake-gw --quiet
    fi

    if ! gcloud compute instances describe "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" >/dev/null 2>&1; then
      echo "[WAKE] 24時間常駐 Wake ゲートウェイ (${WAKE_NAME} / e2-micro @ ${WAKE_ZONE} 常時無料枠) を作成中..."
      gcloud compute instances create "$WAKE_NAME" \
        --project="$PROJECT_ID" \
        --zone="$WAKE_ZONE" \
        --machine-type=e2-micro \
        --boot-disk-type=pd-standard \
        --boot-disk-size=20GB \
        --image-family=ubuntu-2404-lts-amd64 \
        --image-project=ubuntu-os-cloud \
        --tags=mc-wake-gw \
        --scopes=https://www.googleapis.com/auth/compute \
        --metadata="target-project=${PROJECT_ID},target-zone=${ZONE},target-instance=${INSTANCE_NAME}" \
        --metadata-from-file="startup-script=${SCRIPT_DIR}/scripts/wake-gateway-startup.sh" \
        --quiet
    else
      gcloud compute instances start "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" --quiet
    fi

    wait_for_ssh "$WAKE_NAME" "$WAKE_ZONE"
    echo "[WAKE] 初回セットアップ (Java 21 + MCXboxBroadcastStandalone) の完了を待機中..."
    for i in $(seq 1 36); do
      if gcloud compute ssh "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
        --command="test -f /opt/mc-wake/.ready" --quiet >/dev/null 2>&1; then
        break
      fi
      [[ $((i % 3)) -eq 0 ]] && echo "  ... Wake GW 初期化中 ($((i * 5))秒経過) ..."
      sleep 5
    done
    echo "[WAKE] Wake-on-Join プロキシ (mc_wake_proxy.py) を配置・起動中..."
    gcloud compute scp "${SCRIPT_DIR}/vm-files/mc_wake_proxy.py" "${WAKE_NAME}:/tmp/mc_wake_proxy.py" \
      --project="$PROJECT_ID" --zone="$WAKE_ZONE" --quiet
    REAUTH_CMD=""
    [[ "$WAKE_MODE" == "reauth" ]] && REAUTH_CMD="sudo rm -rf /opt/mc-wake/cache;"
    gcloud compute ssh "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" --command="
      sudo mkdir -p /opt/mc-wake
      sudo mv /tmp/mc_wake_proxy.py /opt/mc-wake/mc-wake-proxy.py
      sudo chmod +x /opt/mc-wake/mc-wake-proxy.py
      ${REAUTH_CMD}
      sudo systemctl daemon-reload
      sudo systemctl enable --now mc-wake-proxy.service
      sudo systemctl restart mc-wake-xbox.service
    " --quiet

    if [[ "$NO_TAIL" == "true" ]]; then
      echo "[OK] Wake ゲートウェイの配備・起動を完了しました。"
    else
      echo "=================================================================="
      echo " 🔐 Wake ゲートウェイの Xbox Live 認証ログを表示します"
      echo "    https://www.microsoft.com/link とコードが出たら専用サブ垢でログイン！"
      echo "    認証成功 (Creation of Xbox LIVE session was successful!) を確認したら Ctrl+C で戻れます。"
      echo "=================================================================="
      gcloud compute ssh "$WAKE_NAME" --project="$PROJECT_ID" --zone="$WAKE_ZONE" \
        -- -t "sudo tail -n 40 -f /var/log/mc-wake-xbox.log"
    fi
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
            if [[ -n "$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format='get(networkInterfaces[0].accessConfigs[0].name)' 2>/dev/null || true)" ]]; then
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
        echo "✅ 固定 IP を解除・解放しました。"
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
    SLOT="${1:-main}"
    exec gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      -- -t "sudo /usr/local/bin/mc-console $(printf '%q' "$SLOT")"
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
    SLOT="${1:-main}"
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-backup $(printf '%q' "$SLOT")"
    ;;

  download-world)
    require_project
    SLOT="${1:-main}"
    BDIR="/opt/minecraft/backups"
    [[ "$SLOT" != "main" ]] && BDIR="/opt/minecraft-instances/${SLOT}/backups"
    echo "[BACKUP] 最新バックアップを作成してダウンロードします (slot=${SLOT})..."
    gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="sudo /usr/local/bin/mc-backup $(printf '%q' "$SLOT")"
    LATEST=$(gcloud compute ssh "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --command="ls -1t ${BDIR}/worlds_*.tar.gz | head -n 1" | tr -d '\r\n')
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
    rm -f "$CONFIG_FILE" "${SCRIPT_DIR}/.mc-gce.${INSTANCE_NAME}.env"
    echo "[OK] 東京メイン VM・ファイアウォール・固定 IP を完全に削除しました。"
    if gcloud compute instances describe "mc-wake" --project="$PROJECT_ID" --zone="us-west1-b" >/dev/null 2>&1; then
      echo "ℹ️  24時間常駐ゲートウェイ (mc-wake) も削除したい場合は次を実行してください:"
      echo "    bash mc-gce.sh setup-wake --destroy"
    fi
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
