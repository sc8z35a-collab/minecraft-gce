#!/usr/bin/env bash
# ==============================================================================
# Google Cloud Compute Engine — v4 シャットダウンスクリプト
# 全並列スロット (main + minecraft@*.service) のワールドを安全保存して終了します
# ==============================================================================
set -euo pipefail

logger -t mc-shutdown "GCE シャットダウンを検知しました。全 Minecraft サーバーを安全停止します..."
for svc in $(systemctl list-units --type=service --state=active --no-legend 'minecraft*.service' 2>/dev/null | awk '{print $1}'); do
  logger -t mc-shutdown "Stopping ${svc}..."
  systemctl stop "$svc" || true
done
if sudo -u minecraft tmux -L mc-srv has-session -t mc 2>/dev/null; then
  /usr/local/bin/mc-graceful-stop main || true
fi
/usr/local/bin/mc-billing.py >/dev/null 2>&1 || true
sync
logger -t mc-shutdown "全 Minecraft サーバーの安全停止と課金台帳・ディスク同期が完了しました。"
