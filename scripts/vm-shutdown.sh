#!/usr/bin/env bash
# ==============================================================================
# Google Cloud Compute Engine — シャットダウンスクリプト
# コンソールからの停止や Spot VM プリエンプト時にワールドを安全保存して終了します
# ==============================================================================
set -euo pipefail

logger -t mc-shutdown "GCE シャットダウンを検知しました。Minecraft サーバーを安全停止します..."
if systemctl is-active --quiet minecraft.service 2>/dev/null; then
  systemctl stop minecraft.service || /usr/local/bin/mc-graceful-stop || true
fi
sync
logger -t mc-shutdown "Minecraft サーバーの安全停止とディスク同期が完了しました。"
