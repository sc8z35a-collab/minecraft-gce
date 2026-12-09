#!/usr/bin/env bash
# ==============================================================================
# Cloud Shell 単体アップロード用バンドル (cloudshell-bundle.sh) を生成します
# ==============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${ROOT_DIR}/cloudshell-bundle.sh"

bash "${ROOT_DIR}/scripts/build-vm-startup.sh"

PAYLOAD_B64=$(tar -czf - -C "$ROOT_DIR" \
  deploy.sh mc-gce.sh README.md \
  scripts/vm-startup.sh scripts/vm-shutdown.sh scripts/wake-gateway-startup.sh \
  vm-files/mc_wake_proxy.py vm-files/mc_wake_portal.py vm-files/mc-wake-portal-ui.html vm-files/mc_turbo.py | base64 -w 76)

cat >"$OUT" <<EOF
#!/usr/bin/env bash
# ==============================================================================
# Google Cloud Shell ワンファイル展開＆デプロイスクリプト (v4)
# 使い方:
#   1. Cloud Shell 右上「アップロード」でこのファイルをアップロード
#   2. bash cloudshell-bundle.sh [deploy.sh のオプション...]
#      (展開だけしたい場合は --extract-only を指定)
# ==============================================================================
set -euo pipefail

TARGET_DIR="\${HOME}/minecraft-gce"
mkdir -p "\$TARGET_DIR"

EXTRACT_ONLY="false"
PASS_ARGS=()
for arg in "\$@"; do
  if [[ "\$arg" == "--extract-only" ]]; then
    EXTRACT_ONLY="true"
  else
    PASS_ARGS+=("\$arg")
  fi
done

echo "[BUNDLE] \${TARGET_DIR} へファイルを展開中..."
base64 -d <<'__ARCHIVE_END__' | tar -xzf - -C "\$TARGET_DIR"
${PAYLOAD_B64}
__ARCHIVE_END__

chmod +x "\${TARGET_DIR}/deploy.sh" "\${TARGET_DIR}/mc-gce.sh" "\${TARGET_DIR}/scripts/vm-startup.sh" "\${TARGET_DIR}/scripts/vm-shutdown.sh" "\${TARGET_DIR}/scripts/wake-gateway-startup.sh"
echo "[OK] 展開完了: \${TARGET_DIR}"

if [[ "\$EXTRACT_ONLY" == "true" ]]; then
  echo "次のコマンドで構築を開始できます: cd \${TARGET_DIR} && bash deploy.sh"
  exit 0
fi

cd "\$TARGET_DIR"
exec bash ./deploy.sh "\${PASS_ARGS[@]}"
EOF

chmod +x "$OUT"
echo "[OK] 生成完了: ${OUT} ($(du -h "$OUT" | cut -f1))"
