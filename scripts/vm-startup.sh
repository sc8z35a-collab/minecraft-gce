#!/usr/bin/env bash
# ==============================================================================
# Google Cloud Compute Engine — 2026年12月 最強構成 Minecraft サーバー
# AMD EPYC Turin (Zen 5 / C4D) / Intel Xeon 6 (Granite Rapids / C4) フル最適化
# Java版基盤 (Purpur / Paper) + 統合版クロスプレイ (GeyserMC + Floodgate)
# Java 25 LTS + SIMD Vector API + Generational ZGC + THP + Hyperdisk最適化
# ==============================================================================
set -euo pipefail

LOG_FILE="/var/log/mc-startup.log"
exec > >(tee -a "$LOG_FILE") 2>&1

echo "=================================================================="
echo "[$(date -Iseconds)] Hyper Minecraft GCE Startup Script v3 開始"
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
VIEW_DISTANCE="$(get_meta "view-distance" "20")"
SIM_DISTANCE="$(get_meta "sim-distance" "10")"
MC_DIFFICULTY="$(get_meta "mc-difficulty" "normal")"
MC_GAMEMODE="$(get_meta "mc-gamemode" "survival")"
MC_MAX_PLAYERS="$(get_meta "mc-max-players" "20")"
MC_MOTD="$(get_meta "mc-motd" "GCE Hyper Minecraft [Java + Bedrock]")"
MC_SEED="$(get_meta "mc-seed" "")"
MC_WHITELIST="$(get_meta "mc-whitelist" "false")"
MC_EULA="$(get_meta "mc-eula" "true")"
INSTALL_EXTRAS="$(get_meta "install-extras" "true")"
INSTALL_MCXBOX="$(get_meta "install-mcxbox" "false")"

MC_DIR="/opt/minecraft"
MC_USER="minecraft"
STATE_DIR="/run/minecraft"
mkdir -p "$STATE_DIR"

echo "[INFO] エンジン=${MC_ENGINE}, バージョン=${MC_VERSION}, メモリ=${MC_MEMORY}, GC=${MC_GC}"
echo "[INFO] 描画距離=${VIEW_DISTANCE}, シミュレーション距離=${SIM_DISTANCE}, 自動停止=最大${AUTO_STOP_MIN}分/無人${IDLE_STOP_MIN}分, Switchフレンド配信=${INSTALL_MCXBOX}"

# ------------------------------------------------------------------------------
# 2. OS / カーネル / ストレージ / ネットワーク極限チューニング
# ------------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive

if ! command -v tmux >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
  echo "[STEP] 基本パッケージをインストール中..."
  apt-get update -qq
  apt-get install -y -qq curl wget jq tmux ca-certificates gnupg apt-transport-https python3
fi

# Transparent HugePages を madvise に設定（ZGC の 2MB 大容量ページで TLB ミス激減＋断片化スパイク防止）
if [[ -f /sys/kernel/mm/transparent_hugepage/enabled ]]; then
  echo madvise >/sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
fi
if [[ -f /sys/kernel/mm/transparent_hugepage/defrag ]]; then
  echo defer+madvise >/sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null || true
fi

# NVMe / Hyperdisk の I/O スケジューラを none にして仮想ストレージの二重キュー遅延を排除
for sched in /sys/block/nvme*/queue/scheduler /sys/block/sd*/queue/scheduler; do
  if [[ -f "$sched" ]] && grep -qw "none" "$sched" 2>/dev/null; then
    echo none >"$sched" 2>/dev/null || true
  fi
done

# ルートディスクの noatime 適用（チャンク読込ごとの不要なメタデータ書込を排除）
mount -o remount,noatime / 2>/dev/null || true

if [[ ! -f /etc/sysctl.d/99-minecraft-hyper.conf ]]; then
  echo "[STEP] ネットワーク低遅延 (TCP BBR + 統合版 32MB UDP バッファ) チューニング適用中..."
  cat >/etc/sysctl.d/99-minecraft-hyper.conf <<'EOF'
# Java版 (TCP 25565) 低遅延・高速チャンク転送
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1

# 統合版 GeyserMC (UDP 19132) 大容量バースト受信バッファ (パケットロス最小化)
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.core.rmem_default = 4194304
net.core.wmem_default = 4194304
net.core.optmem_max = 4194304
net.core.netdev_max_backlog = 16384
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384

# メモリ・ページキャッシュ最適化（ワールドデータを極力 RAM キャッシュに保持）
vm.swappiness = 1
vm.dirty_background_ratio = 5
vm.dirty_ratio = 15
vm.vfs_cache_pressure = 50
EOF
  sysctl --system >/dev/null 2>&1 || true
fi

# UFW が有効な環境なら必要ポートを許可（通常 GCE イメージでは無効）
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow 25565/tcp >/dev/null 2>&1 || true
  ufw allow 19132/udp >/dev/null 2>&1 || true
  ufw allow 19132/tcp >/dev/null 2>&1 || true
fi

# ------------------------------------------------------------------------------
# 3. Java 25 LTS 自動インストール (Minecraft 26.x 系必須 / 1.21.x 系も対応)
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
# 4. 専用ユーザー & ディレクトリ作成
# ------------------------------------------------------------------------------
if ! id -u "$MC_USER" >/dev/null 2>&1; then
  useradd -r -m -U -d "$MC_DIR" -s /bin/bash "$MC_USER"
fi
mkdir -p "${MC_DIR}/plugins" "${MC_DIR}/backups" "${MC_DIR}/logs" "${MC_DIR}/config"

# ------------------------------------------------------------------------------
# 5. Purpur / Paper (Fill v3) + Geyser + Floodgate + Chunky + ViaVersion + MCXboxBroadcast ダウンローダー
# ------------------------------------------------------------------------------
cat >/usr/local/bin/mc-download-core.py <<'PYEOF'
#!/usr/bin/env python3
"""
Purpur / PaperMC (Fill v3 API) + GeyserMC + Floodgate + Chunky + ViaVersion + MCXboxBroadcast
チェックサム＆JAR形式検証付き安全ダウンローダー
"""
import hashlib
import json
import os
import sys
import time
import urllib.parse
import urllib.request

USER_AGENT = "minecraft-gce-hyper/3.0 (https://github.com/sc8z35a-collab/minecraft-gce)"
PAPER_API_BASE = "https://fill.papermc.io/v3/projects/paper"
PURPUR_API_BASE = "https://api.purpurmc.org/v2/purpur"
MODRINTH_API_BASE = "https://api.modrinth.com/v2"
GEYSER_URL = "https://download.geysermc.org/v2/projects/geyser/versions/latest/builds/latest/downloads/spigot"
FLOODGATE_URL = "https://download.geysermc.org/v2/projects/floodgate/versions/latest/builds/latest/downloads/spigot"
MCXBOX_GITHUB_API = "https://api.github.com/repos/MCXboxBroadcast/Broadcaster/releases/latest"
MCXBOX_MODRINTH_SLUG = "mcxboxbroadcast"


def http_get(url: str, retries: int = 4, timeout: int = 45, extra_headers: dict | None = None) -> bytes:
    last_err = None
    headers = {"User-Agent": USER_AGENT}
    if extra_headers:
        headers.update(extra_headers)
    for attempt in range(1, retries + 1):
        req = urllib.request.Request(url, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.read()
        except Exception as e:
            last_err = e
            wait = 2 * attempt
            print(f"[WARN] GET失敗 ({attempt}/{retries}): {url} -> {e} ({wait}秒後に再試行)", file=sys.stderr)
            time.sleep(wait)
    raise RuntimeError(f"ダウンロード失敗: {url} ({last_err})")


def http_get_json(url: str, extra_headers: dict | None = None):
    return json.loads(http_get(url, extra_headers=extra_headers).decode("utf-8"))


def ver_sort_key(v: str):
    parts = []
    for token in v.replace("-", ".").split("."):
        parts.append((1, int(token)) if token.isdigit() else (0, token))
    return parts


def download_jar(
    url: str,
    dest_path: str,
    expected_hash: str = "",
    hash_algo: str = "sha256",
    min_bytes: int = 50_000,
):
    tmp_path = dest_path + ".tmp"
    raw = http_get(url, retries=4, timeout=120)
    if len(raw) < min_bytes:
        raise RuntimeError(f"ファイルサイズが小さすぎます ({len(raw)} bytes): {url}")
    if raw[:4] != b"PK\x03\x04":
        raise RuntimeError(f"JAR/ZIP 形式ではありません (先頭バイト不正): {url}")
    if expected_hash:
        h = hashlib.new(hash_algo)
        h.update(raw)
        actual = h.hexdigest()
        if actual.lower() != expected_hash.lower():
            raise RuntimeError(f"{hash_algo.upper()} 不一致: expected={expected_hash}, actual={actual}")
    os.makedirs(os.path.dirname(dest_path), exist_ok=True)
    with open(tmp_path, "wb") as f:
        f.write(raw)
    os.replace(tmp_path, dest_path)


def list_paper_versions() -> list[str]:
    try:
        data = http_get_json(f"{PAPER_API_BASE}/versions")
        versions = data.get("versions", [])
        if isinstance(versions, list) and versions:
            out = []
            for item in versions:
                if isinstance(item, dict):
                    vid = item.get("version", {}).get("id") or item.get("id")
                    if vid:
                        out.append(str(vid))
                elif isinstance(item, str):
                    out.append(item)
            if out:
                return out
    except Exception as e:
        print(f"[WARN] Paper /versions フォールバック: {e}", file=sys.stderr)

    data = http_get_json(PAPER_API_BASE)
    versions_obj = data.get("versions", {})
    out = []
    if isinstance(versions_obj, dict):
        for group_versions in versions_obj.values():
            if isinstance(group_versions, list):
                out.extend(str(v) for v in group_versions)
    elif isinstance(versions_obj, list):
        out = [str(v) for v in versions_obj]
    return sorted(set(out), key=ver_sort_key, reverse=True)


def find_paper_build(requested_version: str) -> tuple[str, str, str, str, str]:
    """(engine, mc_version, build_id, url, sha256)"""
    candidates = [requested_version] if requested_version != "latest" else list_paper_versions()
    if not candidates:
        raise RuntimeError("PaperMC バージョン一覧が空でした。")

    fallback_any = None
    for ver in candidates[:12]:
        try:
            builds = http_get_json(f"{PAPER_API_BASE}/versions/{ver}/builds")
        except Exception:
            continue
        if not isinstance(builds, list) or not builds:
            continue
        for b in builds:
            dl = (b.get("downloads") or {}).get("server:default") or (b.get("downloads") or {}).get("application")
            if not dl or not dl.get("url"):
                continue
            sha = (dl.get("checksums") or {}).get("sha256") or dl.get("sha256") or ""
            channel = str(b.get("channel", "")).upper()
            entry = ("Paper", ver, str(b.get("id", "latest")), dl["url"], sha)
            if fallback_any is None:
                fallback_any = entry
            if channel in ("STABLE", "RECOMMENDED"):
                return entry

    if fallback_any is not None:
        return fallback_any
    raise RuntimeError(f"PaperMC のビルドが見つかりません (requested={requested_version})")


def find_purpur_build(requested_version: str) -> tuple[str, str, str, str, str]:
    """(engine, mc_version, build_id, url, md5)"""
    meta = http_get_json(PURPUR_API_BASE)
    versions = meta.get("versions", [])
    if not versions:
        raise RuntimeError("Purpur バージョン一覧が空でした。")

    if requested_version == "latest":
        candidates = sorted(set(str(v) for v in versions), key=ver_sort_key, reverse=True)
    else:
        candidates = [requested_version]

    for ver in candidates[:6]:
        try:
            vinfo = http_get_json(f"{PURPUR_API_BASE}/{ver}")
            latest_build = str((vinfo.get("builds") or {}).get("latest", ""))
            if not latest_build:
                continue
            binfo = http_get_json(f"{PURPUR_API_BASE}/{ver}/{latest_build}")
            result = str(binfo.get("result", "SUCCESS")).upper()
            if result != "SUCCESS":
                continue
            md5 = str(binfo.get("md5", ""))
            dl_url = f"{PURPUR_API_BASE}/{ver}/{latest_build}/download"
            return ("Purpur", ver, latest_build, dl_url, md5)
        except Exception as e:
            print(f"[WARN] Purpur {ver} 照会スキップ: {e}", file=sys.stderr)
            continue

    raise RuntimeError(f"Purpur の安定ビルドが見つかりません (requested={requested_version})")


def download_modrinth_plugin(slug: str, dest_name: str, plugins_dir: str, mc_version: str) -> bool:
    """Modrinth API v2 から Paper/Purpur 対応プラグインを SHA-512 検証付きで導入 (best-effort)"""
    try:
        loaders = urllib.parse.quote('["paper","purpur","spigot"]')
        versions_data = http_get_json(f"{MODRINTH_API_BASE}/project/{slug}/version?loaders={loaders}")
        if not isinstance(versions_data, list) or not versions_data:
            return False

        # MCバージョン一致を最優先、なければ最新リリース
        chosen = None
        for v in versions_data:
            if mc_version in (v.get("game_versions") or []) and v.get("version_type") == "release":
                chosen = v
                break
        if chosen is None:
            for v in versions_data:
                if mc_version in (v.get("game_versions") or []):
                    chosen = v
                    break
        if chosen is None:
            for v in versions_data:
                if v.get("version_type") == "release":
                    chosen = v
                    break
        if chosen is None:
            chosen = versions_data[0]

        files = chosen.get("files") or []
        jar_file = next((f for f in files if f.get("primary") and str(f.get("filename", "")).endswith(".jar")), None)
        if jar_file is None:
            jar_file = next((f for f in files if str(f.get("filename", "")).endswith(".jar")), None)
        if jar_file is None or not jar_file.get("url"):
            return False

        sha512 = (jar_file.get("hashes") or {}).get("sha512", "")
        dest_path = os.path.join(plugins_dir, dest_name)
        print(f"[DL] {slug} ({chosen.get('version_number', 'latest')}) を Modrinth から導入中...")
        download_jar(jar_file["url"], dest_path, expected_hash=sha512, hash_algo="sha512", min_bytes=20_000)
        print(f"[OK] {dest_name} インストール完了！")
        return True
    except Exception as e:
        print(f"[WARN] オプションプラグイン {slug} の導入をスキップしました: {e}", file=sys.stderr)
        return False


def download_mcxboxbroadcast(mc_dir: str) -> str:
    """
    MCXboxBroadcastExtension.jar (Switch/Switch 2 フレンド欄参加用 Geyser 拡張) を導入。
    1) GitHub Releases API (SHA-256 検証)
    2) 失敗時は Modrinth API v2 (SHA-512 検証) へ自動フォールバック
    """
    ext_dir = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions")
    os.makedirs(ext_dir, exist_ok=True)
    dest_path = os.path.join(ext_dir, "MCXboxBroadcastExtension.jar")
    ver_file = os.path.join(ext_dir, ".mcxbox_version")

    gh_err = None
    try:
        print("[DL] MCXboxBroadcast (GitHub Releases 最新版) を照会中...")
        rel = http_get_json(MCXBOX_GITHUB_API, extra_headers={"Accept": "application/vnd.github+json"})
        tag = str(rel.get("tag_name") or "latest")
        assets = rel.get("assets") or []
        asset = next((a for a in assets if a.get("name") == "MCXboxBroadcastExtension.jar"), None)
        if asset is None:
            asset = next(
                (a for a in assets if str(a.get("name", "")).endswith(".jar") and "extension" in str(a.get("name", "")).lower()),
                None,
            )
        if asset is None or not asset.get("browser_download_url"):
            raise RuntimeError("MCXboxBroadcastExtension.jar アセットが見つかりません。")

        digest = str(asset.get("digest") or "")
        expected_sha256 = digest.split(":", 1)[1] if digest.startswith("sha256:") else ""
        print(f"[DL] MCXboxBroadcast Extension build #{tag} をダウンロード＆SHA-256検証中...")
        download_jar(
            asset["browser_download_url"],
            dest_path,
            expected_hash=expected_sha256,
            hash_algo="sha256",
            min_bytes=1_000_000,
        )
        ver_str = f"MCXboxBroadcast build #{tag} (GitHub)"
        with open(ver_file, "w", encoding="utf-8") as f:
            f.write(ver_str + "\n")
        print(f"[OK] {ver_str} インストール完了！")
        return ver_str
    except Exception as e:
        gh_err = e
        print(f"[WARN] GitHub からの MCXboxBroadcast 取得失敗のため Modrinth へフォールバックします: {e}", file=sys.stderr)

    try:
        versions_data = http_get_json(f"{MODRINTH_API_BASE}/project/{MCXBOX_MODRINTH_SLUG}/version")
        if not isinstance(versions_data, list) or not versions_data:
            raise RuntimeError("Modrinth バージョン一覧が空でした。")

        chosen = None
        jar_file = None
        for prefer_release in (True, False):
            for v in versions_data:
                if prefer_release and v.get("version_type") != "release":
                    continue
                files = v.get("files") or []
                cand = next(
                    (f for f in files if str(f.get("filename", "")).endswith(".jar") and "extension" in str(f.get("filename", "")).lower()),
                    None,
                )
                if cand is None:
                    cand = next((f for f in files if f.get("primary") and str(f.get("filename", "")).endswith(".jar")), None)
                if cand and cand.get("url"):
                    chosen = v
                    jar_file = cand
                    break
            if jar_file is not None:
                break

        if jar_file is None or chosen is None:
            raise RuntimeError("Modrinth に Extension JAR が見つかりません。")

        ver_num = str(chosen.get("version_number") or "latest")
        sha512 = (jar_file.get("hashes") or {}).get("sha512", "")
        print(f"[DL] MCXboxBroadcast Extension ({ver_num}) を Modrinth からダウンロード＆SHA-512検証中...")
        download_jar(
            jar_file["url"],
            dest_path,
            expected_hash=sha512,
            hash_algo="sha512",
            min_bytes=1_000_000,
        )
        ver_str = f"MCXboxBroadcast {ver_num} (Modrinth)"
        with open(ver_file, "w", encoding="utf-8") as f:
            f.write(ver_str + "\n")
        print(f"[OK] {ver_str} インストール完了！")
        return ver_str
    except Exception as mr_err:
        raise RuntimeError(f"MCXboxBroadcast のダウンロードに失敗しました (GitHub: {gh_err} / Modrinth: {mr_err})")


def main():
    if len(sys.argv) >= 3 and sys.argv[1] == "--mcxbox-only":
        download_mcxboxbroadcast(sys.argv[2])
        return

    if len(sys.argv) < 4:
        print(
            "Usage: mc-download-core.py <mc_dir> <purpur|paper> <version|latest> [install_extras:true|false] [install_mcxbox:true|false]\n"
            "       mc-download-core.py --mcxbox-only <mc_dir>",
            file=sys.stderr,
        )
        sys.exit(1)

    mc_dir = sys.argv[1]
    req_engine = sys.argv[2].lower()
    req_ver = sys.argv[3]
    install_extras = (sys.argv[4].lower() == "true") if len(sys.argv) > 4 else True
    install_mcxbox = (sys.argv[5].lower() == "true") if len(sys.argv) > 5 else False
    plugins_dir = os.path.join(mc_dir, "plugins")
    os.makedirs(plugins_dir, exist_ok=True)

    engine = ""
    ver = ""
    build_id = ""

    if req_engine == "purpur":
        try:
            print(f"[DL] PurpurMC API を照会中 (要求バージョン: {req_ver})...")
            engine, ver, build_id, url, md5 = find_purpur_build(req_ver)
            print(f"[DL] {engine} {ver} (build #{build_id}) をダウンロード＆MD5検証中...")
            download_jar(url, os.path.join(mc_dir, "server.jar"), expected_hash=md5, hash_algo="md5", min_bytes=5_000_000)
        except Exception as e:
            print(f"[WARN] Purpur 取得失敗のため PaperMC Fill v3 へ自動フォールバックします: {e}", file=sys.stderr)
            req_engine = "paper"

    if req_engine != "purpur":
        print(f"[DL] PaperMC Fill v3 API を照会中 (要求バージョン: {req_ver})...")
        engine, ver, build_id, url, sha256 = find_paper_build(req_ver)
        print(f"[DL] {engine} {ver} (build #{build_id}) をダウンロード＆SHA-256検証中...")
        download_jar(url, os.path.join(mc_dir, "server.jar"), expected_hash=sha256, hash_algo="sha256", min_bytes=5_000_000)

    with open(os.path.join(mc_dir, ".server_version"), "w", encoding="utf-8") as f:
        f.write(f"{engine} {ver} (build #{build_id})\n")
    print(f"[OK] {engine} {ver} (build #{build_id}) インストール完了！")

    # 必須: GeyserMC + Floodgate (統合版クロスプレイ＆Javaアカウント不要認証)
    print("[DL] Geyser-Spigot (統合版クロスプレイ) 最新版をダウンロード中...")
    download_jar(GEYSER_URL, os.path.join(plugins_dir, "Geyser-Spigot.jar"), min_bytes=1_000_000)
    print("[OK] Geyser-Spigot.jar インストール完了！")

    print("[DL] Floodgate-Spigot (統合版Javaアカウント不要認証) 最新版をダウンロード中...")
    download_jar(FLOODGATE_URL, os.path.join(plugins_dir, "floodgate-spigot.jar"), min_bytes=200_000)
    print("[OK] floodgate-spigot.jar インストール完了！")

    # 推奨パフォーマンス＆互換プラグイン (best-effort)
    if install_extras:
        download_modrinth_plugin("chunky", "Chunky.jar", plugins_dir, ver)
        download_modrinth_plugin("viaversion", "ViaVersion.jar", plugins_dir, ver)

    # オプション: Switch / Switch 2 フレンド欄1タップ参加拡張 (MCXboxBroadcast)
    if install_mcxbox:
        try:
            download_mcxboxbroadcast(mc_dir)
        except Exception as e:
            print(f"[WARN] MCXboxBroadcast 導入スキップ: {e}", file=sys.stderr)


if __name__ == "__main__":
    main()
PYEOF
chmod +x /usr/local/bin/mc-download-core.py

# ------------------------------------------------------------------------------
# 6. バニラ挙動を壊さない本気の YAML 安全自動チューナー設置
# ------------------------------------------------------------------------------
cat >/usr/local/bin/mc-tune-configs.py <<'PYEOF'
#!/usr/bin/env python3
"""
Paper / Purpur / GeyserMC (NetherNet 2.12.x) / MCXboxBroadcast 設定ファイルの
安全インデント・コメント保持チューナー
"""
import ipaddress
import os
import re
import sys


def patch_key(path: str, key: str, new_value: str) -> bool:
    """YAML の既存キーの値だけをインデントを保って安全に置換"""
    if not os.path.exists(path):
        return False
    with open(path, encoding="utf-8") as f:
        lines = f.readlines()

    pattern = re.compile(rf"^(\s*{re.escape(key)}:\s*)([^#\n]*?)(\s*(?:#.*)?\n?)$")
    changed = False
    out = []
    for line in lines:
        m = pattern.match(line)
        if m:
            cur = m.group(2).strip()
            if cur != new_value:
                ending = m.group(3)
                if not ending.endswith("\n"):
                    ending += "\n"
                out.append(f"{m.group(1)}{new_value}{ending}")
                changed = True
                continue
        out.append(line)

    if changed:
        with open(path, "w", encoding="utf-8") as f:
            f.writelines(out)
    return changed


def patch_nested_key(path: str, section_path: tuple[str, ...], key: str, new_value: str) -> bool:
    """階層パス (例: ('friend-sync', 'expiry')) に一致する YAML キーのみを安全に置換"""
    if not os.path.exists(path):
        return False
    with open(path, encoding="utf-8") as f:
        lines = f.readlines()

    key_re = re.compile(r"^(\s*)([A-Za-z0-9_-]+):(\s*)([^#\n]*?)(\s*(?:#.*)?\n?)$")
    stack: list[tuple[int, str]] = []
    target_path = list(section_path)
    changed = False
    out = []

    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or stripped.startswith("- "):
            out.append(line)
            continue

        m = key_re.match(line)
        if not m:
            out.append(line)
            continue

        indent = len(m.group(1))
        k = m.group(2)
        val = m.group(4).strip()

        while stack and stack[-1][0] >= indent:
            stack.pop()

        cur_path = [name for _, name in stack]
        if cur_path == target_path and k == key:
            if val != new_value:
                sep = m.group(3) if m.group(3) else " "
                ending = m.group(5)
                if not ending.endswith("\n"):
                    ending += "\n"
                out.append(f"{m.group(1)}{k}:{sep}{new_value}{ending}")
                changed = True
                continue
        if val == "":
            stack.append((indent, k))
        out.append(line)

    if changed:
        with open(path, "w", encoding="utf-8") as f:
            f.writelines(out)
    return changed


def patch_yaml_list(path: str, key: str, values: list[str]) -> bool:
    """YAML のリストキー (空 [] / インライン配列 / 複数行 - item 形式すべて対応) を安全置換"""
    if not os.path.exists(path):
        return False
    with open(path, encoding="utf-8") as f:
        lines = f.readlines()

    pat = re.compile(rf"^(\s*){re.escape(key)}:\s*([^#\n]*?)(\s*(?:#.*)?\n?)$")
    desired_inline = "[" + ", ".join(f'"{v}"' for v in values) + "]"
    changed = False
    out = []
    i = 0
    n = len(lines)

    while i < n:
        line = lines[i]
        m = pat.match(line)
        if m:
            indent = m.group(1)
            cur_inline = m.group(2).strip()
            ending = m.group(3)
            if not ending.endswith("\n"):
                ending += "\n"

            # 複数行ブロックリスト (- item) の後続要素を回収
            consumed_end = i + 1
            if cur_inline == "":
                while consumed_end < n:
                    nxt = lines[consumed_end]
                    nxt_strip = nxt.lstrip(" ")
                    nxt_indent = len(nxt) - len(nxt_strip)
                    if nxt_strip.startswith("- ") and nxt_indent >= len(indent):
                        consumed_end += 1
                    else:
                        break

            new_line = f"{indent}{key}: {desired_inline}{ending}"
            orig_chunk = lines[i:consumed_end]
            if orig_chunk != [new_line]:
                out.append(new_line)
                changed = True
            else:
                out.extend(orig_chunk)
            i = consumed_end
            continue

        out.append(line)
        i += 1

    if changed:
        with open(path, "w", encoding="utf-8") as f:
            f.writelines(out)
    return changed


def is_valid_ip(addr: str) -> bool:
    if not addr:
        return False
    try:
        ipaddress.ip_address(addr.strip())
        return True
    except ValueError:
        return False


def tune_all(mc_dir: str, external_ip: str = "") -> bool:
    any_changed = False

    # 1) Paper ワールド設定（バニラ挙動・レッドストーン回路を壊さず高速化）
    paper_world = os.path.join(mc_dir, "config", "paper-world-defaults.yml")
    for k, v in (
        ("redstone-implementation", "ALTERNATE_CURRENT"),
        ("max-auto-save-chunks-per-tick", "8"),
        ("optimize-explosions", "true"),
        ("prevent-moving-into-unloaded-chunks", "true"),
        ("delay-chunk-unloads-by", "10s"),
    ):
        if patch_key(paper_world, k, v):
            print(f"[TUNE] paper-world-defaults.yml: {k} -> {v}")
            any_changed = True

    # 2) Purpur 設定（回線揺らぎでの誤切断防止）
    purpur_yml = os.path.join(mc_dir, "purpur.yml")
    if patch_key(purpur_yml, "use-alternate-keepalive", "true"):
        print("[TUNE] purpur.yml: use-alternate-keepalive -> true")
        any_changed = True

    # 3) GeyserMC 設定（Floodgate 認証保証 + クールダウン表示 + 低遅延圧縮 + GCE 外部IP NetherNet 通知）
    geyser_cfg = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "config.yml")
    for k, v in (
        ("auth-type", "floodgate"),
        ("cooldown-type", "crosshair"),
        ("show-cooldown", "title"),
        ("emote-offhand-workaround", "emotes-and-offhand"),
        ("passthrough-motd", "true"),
        ("compression-level", "4"),
    ):
        if patch_key(geyser_cfg, k, v):
            print(f"[TUNE] Geyser config.yml: {k} -> {v}")
            any_changed = True

    # GCE 1:1 NAT 環境で WebRTC/NetherNet (Switch & 統合版26.60+) の接続タイムアウトを防ぐため外部IPを直接通知
    if is_valid_ip(external_ip):
        if patch_yaml_list(geyser_cfg, "advertise-addresses", [external_ip.strip()]):
            print(f'[TUNE] Geyser config.yml: advertise-addresses -> ["{external_ip.strip()}"]')
            any_changed = True

    # 4) MCXboxBroadcast 設定（Switch フレンド欄1タップ参加: フレンド自動承認維持 & 15日自動削除を無効化）
    mcxbox_cfg = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions", "mcxboxbroadcast", "config.yml")
    for sec, k, v in (
        (("session",), "remote-address", "auto"),
        (("session",), "remote-port", "auto"),
        (("friend-sync",), "auto-friend", "true"),
        (("friend-sync",), "initial-invite", "true"),
        (("friend-sync", "expiry"), "enabled", "false"),
    ):
        if patch_nested_key(mcxbox_cfg, sec, k, v):
            print(f"[TUNE] mcxboxbroadcast/config.yml: {'.'.join(sec)}.{k} -> {v}")
            any_changed = True

    return any_changed


def main():
    mc_dir = "/opt/minecraft"
    external_ip = ""
    args = sys.argv[1:]
    i = 0
    while i < len(args):
        if args[i] == "--external-ip" and i + 1 < len(args):
            external_ip = args[i + 1]
            i += 2
        else:
            mc_dir = args[i]
            i += 1
    changed = tune_all(mc_dir, external_ip=external_ip)
    sys.exit(0 if changed else 2)


if __name__ == "__main__":
    main()
PYEOF
chmod +x /usr/local/bin/mc-tune-configs.py

# 初回のみサーバー本体 & プラグイン一式をダウンロード
if [[ ! -f "${MC_DIR}/server.jar" ]] || [[ ! -f "${MC_DIR}/plugins/Geyser-Spigot.jar" ]] || [[ ! -f "${MC_DIR}/plugins/floodgate-spigot.jar" ]]; then
  /usr/local/bin/mc-download-core.py "$MC_DIR" "$MC_ENGINE" "$MC_VERSION" "$INSTALL_EXTRAS" "$INSTALL_MCXBOX"
else
  echo "[OK] サーバーコア・Geyser・Floodgate は既に配置済みです（更新は mc-update）。"
  if [[ "$INSTALL_MCXBOX" == "true" ]] && [[ ! -f "${MC_DIR}/plugins/Geyser-Spigot/extensions/MCXboxBroadcastExtension.jar" ]]; then
    /usr/local/bin/mc-download-core.py --mcxbox-only "$MC_DIR" || true
  fi
fi

# ------------------------------------------------------------------------------
# 7. EULA & 超性能 server.properties 生成 (初回のみ生成、ユーザー編集を尊重)
# ------------------------------------------------------------------------------
echo "eula=${MC_EULA}" >"${MC_DIR}/eula.txt"

if [[ ! -f "${MC_DIR}/server.properties" ]]; then
  echo "[STEP] 超性能チューニング済み server.properties を生成中..."
  cat >"${MC_DIR}/server.properties" <<EOF
# Google Cloud Compute Engine Hyper Minecraft (Java + Bedrock)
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
EOF
fi

# ------------------------------------------------------------------------------
# 8. JVM 起動スクリプト生成 (搭載 RAM 最適ヒープ + Java 25 SIMD + Generational ZGC + THP)
# ------------------------------------------------------------------------------
TOTAL_MEM_MIB=$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)
NCPU=$(nproc)
if [[ "$MC_MEMORY" == "auto" ]]; then
  if [[ "$TOTAL_MEM_MIB" -ge 28000 ]]; then
    # 30〜32 GiB RAM 機: 18G ヒープ + 12〜14G を OS ページキャッシュ (ワールド丸ごと高速キャッシュ) ＆ ZGC 用に確保
    HEAP_SIZE="18G"
  elif [[ "$TOTAL_MEM_MIB" -ge 14000 ]]; then
    HEAP_SIZE="10G"
  elif [[ "$TOTAL_MEM_MIB" -ge 7000 ]]; then
    HEAP_SIZE="5G"
  else
    HEAP_SIZE="$(( TOTAL_MEM_MIB * 65 / 100 ))M"
  fi
else
  HEAP_SIZE="$MC_MEMORY"
fi

# メイン Tick スレッドを圧迫しない最適 GC 並列スレッド数
if [[ "$NCPU" -ge 8 ]]; then
  CONC_GC_THREADS=2
else
  CONC_GC_THREADS=1
fi

echo "[INFO] CPU: ${NCPU} vCPU | 搭載RAM: ${TOTAL_MEM_MIB} MiB -> JVM ヒープ: ${HEAP_SIZE} (GC: ${MC_GC}, ConcGCThreads: ${CONC_GC_THREADS})"

cat >"${MC_DIR}/start-server.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
cd "${MC_DIR}"

HEAP="${HEAP_SIZE}"
GC_MODE="${MC_GC}"
CONC_GC="${CONC_GC_THREADS}"

if [[ "\$GC_MODE" == "g1gc" ]]; then
  # Aikar's G1GC Flags + SIMD Vector API + Large Pages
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
  # Java 25 LTS Generational ZGC + AVX-512/AVX2 SIMD Vector API + Transparent HugePages
  # GC 停止時間 < 1ms でエリトラ高速移動・TNT爆破でも完全ノンスパイク
  JVM_FLAGS=(
    -Xms"\$HEAP" -Xmx"\$HEAP"
    --add-modules=jdk.incubator.vector
    -XX:+UseZGC
    -XX:+AlwaysPreTouch
    -XX:+UseTransparentHugePages
    -XX:+DisableExplicitGC
    -XX:+PerfDisableSharedMem
    -XX:+UseStringDeduplication
    -XX:ConcGCThreads="\$CONC_GC"
    -XX:ZUncommitDelay=300
  )
fi

exec java "\${JVM_FLAGS[@]}" -jar "${MC_DIR}/server.jar" --nogui
EOF
chmod +x "${MC_DIR}/start-server.sh"

# ------------------------------------------------------------------------------
# 9. 管理コマンド群を設置 (優雅停止・コンソール・OP・チャンク事前生成・ベンチマーク・更新)
# ------------------------------------------------------------------------------
cat >/usr/local/bin/mc-cmd <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$(id -un)" == "minecraft" ]]; then
  TMUX_CMD=(tmux -L mc-srv)
elif [[ $EUID -eq 0 ]]; then
  TMUX_CMD=(sudo -u minecraft tmux -L mc-srv)
else
  exec sudo "$0" "$@"
fi
if [[ $# -lt 1 ]]; then
  echo "使い方: mc-cmd \"<サーバーコマンド>\"  (例: mc-cmd \"op Steve\" / mc-cmd \"spark tps\")"
  exit 1
fi
CMD="$*"
if "${TMUX_CMD[@]}" has-session -t mc 2>/dev/null; then
  "${TMUX_CMD[@]}" send-keys -t mc "$CMD" C-m
else
  echo "[ERROR] Minecraft サーバー (tmux: mc) が起動していません。" >&2
  exit 1
fi
EOF
chmod +x /usr/local/bin/mc-cmd

cat >/usr/local/bin/mc-console <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -ne 0 ]] && exec sudo "$0" "$@"
echo "💡 抜けるときは [Ctrl+B] のあとに [D] を押してください（サーバーは止まりません）"
sleep 1
exec sudo -u minecraft tmux -L mc-srv attach -t mc
EOF
chmod +x /usr/local/bin/mc-console

cat >/usr/local/bin/mc-graceful-stop <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$(id -un)" == "minecraft" ]]; then
  TMUX_CMD=(tmux -L mc-srv)
elif [[ $EUID -eq 0 ]]; then
  TMUX_CMD=(sudo -u minecraft tmux -L mc-srv)
else
  exec sudo "$0" "$@"
fi

if ! "${TMUX_CMD[@]}" has-session -t mc 2>/dev/null; then
  exit 0
fi

echo "[STOP] Minecraft サーバーへ保存＆安全停止コマンドを送信中..."
"${TMUX_CMD[@]}" send-keys -t mc "say [Server] ワールドを保存して安全停止します..." C-m || true
"${TMUX_CMD[@]}" send-keys -t mc "save-all flush" C-m || true
sleep 2
"${TMUX_CMD[@]}" send-keys -t mc "stop" C-m || true

for _ in $(seq 1 45); do
  if ! "${TMUX_CMD[@]}" has-session -t mc 2>/dev/null; then
    echo "[STOP] Minecraft サーバーが安全に停止しました。"
    sync
    exit 0
  fi
  sleep 1
done

echo "[WARN] 45秒以内に終了しなかったため強制終了します。"
"${TMUX_CMD[@]}" kill-session -t mc 2>/dev/null || true
sync
EOF
chmod +x /usr/local/bin/mc-graceful-stop

cat >/usr/local/bin/mc-backup <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -ne 0 ]] && exec sudo "$0" "$@"
MC_DIR="/opt/minecraft"
BACKUP_DIR="${MC_DIR}/backups"
mkdir -p "$BACKUP_DIR"

WORLDS=()
for d in world world_nether world_the_end; do
  [[ -d "${MC_DIR}/${d}" ]] && WORLDS+=("$d")
done

if [[ ${#WORLDS[@]} -eq 0 ]]; then
  echo "[BACKUP] バックアップ対象のワールドがまだ存在しません。"
  exit 0
fi

TS=$(date +"%Y%m%d_%H%M%S")
OUT="${BACKUP_DIR}/worlds_${TS}.tar.gz"

if sudo -u minecraft tmux -L mc-srv has-session -t mc 2>/dev/null; then
  sudo -u minecraft tmux -L mc-srv send-keys -t mc "save-off" C-m || true
  sudo -u minecraft tmux -L mc-srv send-keys -t mc "save-all flush" C-m || true
  sleep 2
fi

tar -czf "$OUT" -C "$MC_DIR" "${WORLDS[@]}"
chown minecraft:minecraft "$OUT"

if sudo -u minecraft tmux -L mc-srv has-session -t mc 2>/dev/null; then
  sudo -u minecraft tmux -L mc-srv send-keys -t mc "save-on" C-m || true
fi

ls -1t "${BACKUP_DIR}"/worlds_*.tar.gz 2>/dev/null | tail -n +6 | xargs -r rm -f
echo "[BACKUP] 完了: ${OUT} ($(du -h "$OUT" | cut -f1))"
EOF
chmod +x /usr/local/bin/mc-backup

cat >/usr/local/bin/mc-update <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -ne 0 ]] && exec sudo "$0" "$@"
ENGINE="${1:-purpur}"
VER="${2:-latest}"
WITH_MCXBOX="false"
if [[ -f /opt/minecraft/plugins/Geyser-Spigot/extensions/MCXboxBroadcastExtension.jar ]]; then
  WITH_MCXBOX="true"
fi
echo "[UPDATE] ワールドバックアップ作成中..."
/usr/local/bin/mc-backup || true
echo "[UPDATE] サーバーを安全停止中..."
systemctl stop minecraft || true
echo "[UPDATE] ${ENGINE} + GeyserMC + Floodgate + Chunky + ViaVersion (MCXboxBroadcast=${WITH_MCXBOX}) を更新中 (version=${VER})..."
/usr/local/bin/mc-download-core.py /opt/minecraft "$ENGINE" "$VER" "true" "$WITH_MCXBOX"
EXT_IP=$(curl -fsS --max-time 3 -H "Metadata-Flavor: Google" \
  "http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip" 2>/dev/null || true)
/usr/local/bin/mc-tune-configs.py /opt/minecraft --external-ip "$EXT_IP" || true
chown -R minecraft:minecraft /opt/minecraft
echo "[UPDATE] サーバーを再起動中..."
systemctl start minecraft
echo "[UPDATE] 完了！"
EOF
chmod +x /usr/local/bin/mc-update

cat >/usr/local/bin/mc-extend <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -ne 0 ]] && exec sudo "$0" "$@"
ARG="${1:-60}"
DEADLINE_FILE="/run/minecraft/deadline_epoch"
mkdir -p /run/minecraft
if [[ "$ARG" == "off" ]] || [[ "$ARG" == "0" ]]; then
  echo "0" >"$DEADLINE_FILE"
  echo "[OK] 最大稼働時間による自動停止を無効化しました（無人自動停止は設定どおり動作します）。"
  exit 0
fi
if ! [[ "$ARG" =~ ^[0-9]+$ ]]; then
  echo "使い方: mc-extend <延長する分数|off>  (例: mc-extend 60)" >&2
  exit 1
fi
NOW=$(date +%s)
CUR=0
[[ -f "$DEADLINE_FILE" ]] && CUR=$(cat "$DEADLINE_FILE" 2>/dev/null || echo 0)
BASE=$(( CUR > NOW ? CUR : NOW ))
NEW_DEADLINE=$(( BASE + ARG * 60 ))
echo "$NEW_DEADLINE" >"$DEADLINE_FILE"
REM=$(( (NEW_DEADLINE - NOW) / 60 ))
echo "[OK] 自動停止タイマーを延長しました（現在から約 ${REM} 分後に自動停止）。"
/usr/local/bin/mc-cmd "say [Server] 自動停止タイマーが延長されました（残り約 ${REM} 分）" 2>/dev/null || true
EOF
chmod +x /usr/local/bin/mc-extend

cat >/usr/local/bin/mc-pregen <<'EOF'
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
      echo "使い方: mc-pregen <半径ブロック数|status|pause|continue|cancel>  (例: mc-pregen 2000)" >&2
      exit 1
    fi
    /usr/local/bin/mc-cmd "chunky world world"
    /usr/local/bin/mc-cmd "chunky center 0 0"
    /usr/local/bin/mc-cmd "chunky radius ${ARG}"
    /usr/local/bin/mc-cmd "chunky start"
    echo "[OK] スポーン周辺 半径 ${ARG} ブロックの超高速チャンク事前生成を開始しました！"
    echo "💡 進捗確認: mc-pregen status"
    ;;
esac
EOF
chmod +x /usr/local/bin/mc-pregen

cat >/usr/local/bin/mc-bench <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -ne 0 ]] && exec sudo "$0" "$@"
echo "================================================================"
echo " ⚡ Hyper Minecraft サーバー 実機ハードウェア＆性能診断"
echo "================================================================"
CPU_MODEL=$(awk -F': ' '/model name/{print $2; exit}' /proc/cpuinfo || echo "不明")
AVX512=$(grep -qw avx512f /proc/cpuinfo && echo "対応 (AVX-512 SIMD フル活用)" || echo "非対応 (AVX2)")
THP=$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || echo "不明")
echo "  CPU モデル     : ${CPU_MODEL}"
echo "  論理コア数     : $(nproc) vCPU"
echo "  SIMD 拡張命令  : ${AVX512}"
echo "  メモリ使用量   : $(free -h | awk '/^Mem:/{print $3 " / " $2}')"
echo "  THP (大ページ) : ${THP}"
echo "  TCP 輻輳制御   : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '不明')"
echo "  Java バージョン: $(java -version 2>&1 | head -n 1)"
echo "----------------------------------------------------------------"
if sudo -u minecraft tmux -L mc-srv has-session -t mc 2>/dev/null; then
  /usr/local/bin/mc-cmd "spark tps"
  sleep 1
  echo "  [Spark TPS / MSPT 最新ログ]"
  tail -n 20 /opt/minecraft/logs/latest.log | grep -E "TPS|Tick|CPU|MSPT|spark" || tail -n 10 /opt/minecraft/logs/latest.log
fi
echo "================================================================"
EOF
chmod +x /usr/local/bin/mc-bench

# ------------------------------------------------------------------------------
# 10. 軽量 SLP オンライン人数チェッカー＆自動停止ウォッチャー設置
# ------------------------------------------------------------------------------
cat >/usr/local/bin/mc-watchdog.py <<'PYEOF'
#!/usr/bin/env python3
"""Minecraft サーバー自動停止ウォッチャー (最大稼働時間 & 無人時間監視)"""
import json
import os
import socket
import struct
import subprocess
import sys
import time

STATE_DIR = "/run/minecraft"
DEADLINE_FILE = os.path.join(STATE_DIR, "deadline_epoch")
BOOT_FILE = os.path.join(STATE_DIR, "boot_epoch")
IDLE_FILE = os.path.join(STATE_DIR, "idle_minutes")
WARN5_FILE = os.path.join(STATE_DIR, "warned_5m")
WARN1_FILE = os.path.join(STATE_DIR, "warned_1m")
CFG_FILE = "/etc/mc-watchdog.env"


def load_env(path: str) -> dict[str, str]:
    env = {}
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    k, v = line.split("=", 1)
                    env[k.strip()] = v.strip().strip('"')
    return env


def pack_varint(val: int) -> bytes:
    out = bytearray()
    while True:
        b = val & 0x7F
        val >>= 7
        if val:
            out.append(b | 0x80)
        else:
            out.append(b)
            break
    return bytes(out)


def read_varint(sock: socket.socket) -> int:
    num = 0
    for i in range(5):
        b = sock.recv(1)
        if not b:
            raise EOFError("unexpected EOF")
        byte = b[0]
        num |= (byte & 0x7F) << (7 * i)
        if not (byte & 0x80):
            return num
    raise ValueError("VarInt too big")


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("unexpected EOF")
        buf.extend(chunk)
    return bytes(buf)


def query_online_players(host: str = "127.0.0.1", port: int = 25565, timeout: float = 3.0):
    """Minecraft Server List Ping (SLP) で現在のオンライン人数を取得。未起動時は None"""
    try:
        with socket.create_connection((host, port), timeout=timeout) as s:
            s.settimeout(timeout)
            host_b = host.encode("utf-8")
            handshake_data = (
                pack_varint(0x00)
                + pack_varint(767)
                + pack_varint(len(host_b))
                + host_b
                + struct.pack(">H", port)
                + pack_varint(1)
            )
            s.sendall(pack_varint(len(handshake_data)) + handshake_data)
            s.sendall(b"\x01\x00")
            _pkt_len = read_varint(s)
            pkt_id = read_varint(s)
            if pkt_id != 0x00:
                return None
            str_len = read_varint(s)
            payload = recv_exact(s, str_len).decode("utf-8")
            data = json.loads(payload)
            return int(data.get("players", {}).get("online", 0))
    except Exception:
        return None


def mc_say(msg: str):
    subprocess.run(["/usr/local/bin/mc-cmd", f"say {msg}"], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def shutdown_vm(reason: str):
    print(f"[WATCHDOG] 自動停止を実行します: {reason}", flush=True)
    mc_say(f"[Server] {reason} 10秒後にワールドを保存してVMを自動停止します。")
    time.sleep(10)
    subprocess.run(["systemctl", "stop", "minecraft"], check=False)
    subprocess.run(["sync"], check=False)
    subprocess.run(["systemctl", "poweroff"], check=False)
    sys.exit(0)


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--query-only":
        n = query_online_players()
        print("offline" if n is None else str(n))
        return

    os.makedirs(STATE_DIR, exist_ok=True)
    cfg = load_env(CFG_FILE)
    idle_limit = int(cfg.get("IDLE_STOP_MIN", "15"))
    grace_min = int(cfg.get("STARTUP_GRACE_MIN", "20"))
    now = int(time.time())

    # 1) 最大稼働時間チェック
    deadline = 0
    if os.path.exists(DEADLINE_FILE):
        try:
            deadline = int(open(DEADLINE_FILE, encoding="utf-8").read().strip())
        except Exception:
            deadline = 0

    if deadline > 0:
        rem_sec = deadline - now
        if rem_sec <= 0:
            shutdown_vm("最大稼働時間に達しました。")
        elif rem_sec <= 65 and not os.path.exists(WARN1_FILE):
            mc_say("[Server] 残り約1分で自動停止します（延長は Cloud Shell で bash mc-gce.sh extend 60）。")
            open(WARN1_FILE, "w").close()
        elif rem_sec <= 305 and not os.path.exists(WARN5_FILE):
            mc_say("[Server] 残り約5分で自動停止します（延長は Cloud Shell で bash mc-gce.sh extend 60）。")
            open(WARN5_FILE, "w").close()

    # 2) 無人自動停止チェック
    if idle_limit <= 0:
        return

    boot_ts = now
    if os.path.exists(BOOT_FILE):
        try:
            boot_ts = int(open(BOOT_FILE, encoding="utf-8").read().strip())
        except Exception:
            boot_ts = now

    if (now - boot_ts) < grace_min * 60:
        return

    online = query_online_players()
    if online is None:
        return

    if online > 0:
        with open(IDLE_FILE, "w", encoding="utf-8") as f:
            f.write("0\n")
        return

    idle_min = 0
    if os.path.exists(IDLE_FILE):
        try:
            idle_min = int(open(IDLE_FILE, encoding="utf-8").read().strip())
        except Exception:
            idle_min = 0
    idle_min += 1
    with open(IDLE_FILE, "w", encoding="utf-8") as f:
        f.write(f"{idle_min}\n")

    if idle_min >= idle_limit:
        shutdown_vm(f"プレイヤー0人が{idle_limit}分継続しました。")


if __name__ == "__main__":
    main()
PYEOF
chmod +x /usr/local/bin/mc-watchdog.py

cat >/usr/local/bin/mc-watch-xbox-auth.py <<'PYEOF'
#!/usr/bin/env python3
"""
MCXboxBroadcast (Switch / Switch 2 フレンド欄参加) の Xbox Live デバイスコード認証と
セッション確立を /opt/minecraft/logs/latest.log からリアルタイム監視するヘルパー
（Paper/Purpur 再起動時のログローテーション・inode 変更にも対応）
"""
import os
import re
import sys
import time

RE_DEVICE_CODE = re.compile(
    r"open the page\s+(https?://\S+)\s+and enter the code\s+([A-Z0-9-]+)",
    re.IGNORECASE,
)
RE_AUTH_OK = re.compile(r"Successfully authenticated as\s+(.+?)\s+\((\d+)\)")
RE_SESSION_OK = re.compile(r"Creation of Xbox LIVE session was successful!")
RE_NETHERNET_OK = re.compile(r"NetherNet signaling started on ID:\s*(\S+)")
RE_PRIVACY_WARN = re.compile(r"SharePresence|Others can see if you're online|Only Me", re.IGNORECASE)
RE_AGE_CHECK = re.compile(r"requiring age verification", re.IGNORECASE)
RE_INVALID_GRANT = re.compile(r"invalid_grant", re.IGNORECASE)


def watch_log(
    log_path: str,
    prev_inode: int = 0,
    prev_size: int = 0,
    timeout_sec: int = 300,
    gamertag_out: str = "",
    poll_interval: float = 0.5,
) -> int:
    deadline = time.time() + timeout_sec
    cur_inode = prev_inode
    offset = prev_size
    rotated = False
    code_shown = False
    last_code = ""
    gamertag = ""
    privacy_warned = False
    last_heartbeat = time.time()

    while time.time() < deadline:
        if not os.path.exists(log_path):
            time.sleep(poll_interval)
            continue

        try:
            st = os.stat(log_path)
        except OSError:
            time.sleep(poll_interval)
            continue

        # Paper/Purpur 再起動によるログローテーション (inode 変更またはファイル縮小) を検知
        if prev_inode > 0 and not rotated:
            if st.st_ino != prev_inode or st.st_size < prev_size:
                rotated = True
                cur_inode = st.st_ino
                offset = 0
        elif cur_inode != st.st_ino or st.st_size < offset:
            cur_inode = st.st_ino
            offset = 0

        if st.st_size > offset:
            try:
                with open(log_path, "r", encoding="utf-8", errors="replace") as f:
                    f.seek(offset)
                    chunk = f.read()
                    offset = f.tell()
            except OSError:
                time.sleep(poll_interval)
                continue

            for line in chunk.splitlines():
                m_code = RE_DEVICE_CODE.search(line)
                if m_code:
                    url, code = m_code.group(1), m_code.group(2)
                    if code != last_code:
                        last_code = code
                        code_shown = True
                        print("", flush=True)
                        print("================================================================", flush=True)
                        print(" 🔐 Xbox Live サブアカウント認証が必要です (Switch フレンド配信用)", flush=True)
                        print("================================================================", flush=True)
                        print(f"  1. スマホや PC のブラウザで開く : {url}", flush=True)
                        print(f"  2. 表示されたコードを入力       : {code}", flush=True)
                        print("  3. 【重要】Switch 配信専用の無料サブ Microsoft / Xbox アカウントで", flush=True)
                        print("     ログインしてください（※メインアカウントは使用しないでください）", flush=True)
                        print("     ※「パスワードレス」で失敗する場合はパスワードでログインしてください", flush=True)
                        print("================================================================", flush=True)
                        print("  ... ブラウザでのログイン完了を自動待機しています ...", flush=True)

                m_auth = RE_AUTH_OK.search(line)
                if m_auth:
                    gamertag = m_auth.group(1).strip()
                    if gamertag_out:
                        try:
                            os.makedirs(os.path.dirname(gamertag_out), exist_ok=True)
                            with open(gamertag_out, "w", encoding="utf-8") as gf:
                                gf.write(gamertag + "\n")
                        except OSError:
                            pass
                    print(f"✅ Xbox Live 認証成功！ Bot ゲーマータグ: {gamertag}", flush=True)

                if RE_PRIVACY_WARN.search(line) and not privacy_warned:
                    privacy_warned = True
                    print("⚠️  [注意] サブアカウントのオンライン公開設定が「自分のみ」になっています！", flush=True)
                    print("   https://www.xbox.com/user/settings/privacy-and-safety を開き、", flush=True)
                    print("   「他のユーザーがオンライン状態を確認できる」を「フレンド」または「全員」に変更してください。", flush=True)

                if RE_AGE_CHECK.search(line):
                    print("❌ Xbox アカウントの年齢確認が必要です。", flush=True)
                    print("   ブラウザで https://www.xbox.com にサブアカウントでログインし、年齢確認を完了してから", flush=True)
                    print("   もう一度 `bash mc-gce.sh setup-switch` を実行してください。", flush=True)
                    return 2

                if RE_INVALID_GRANT.search(line):
                    print("⚠️  認証トークンエラー (invalid_grant) を検知しました。", flush=True)
                    print("   パスキー/パスワードレスではなく、メールアドレス＋パスワードでサインインしてください。", flush=True)

                if RE_NETHERNET_OK.search(line):
                    m_nn = RE_NETHERNET_OK.search(line)
                    print(f"✅ NetherNet リレー待機開始 (ID: {m_nn.group(1)})", flush=True)

                if RE_SESSION_OK.search(line):
                    print("", flush=True)
                    print("================================================================", flush=True)
                    print(" 🎉 Switch / Switch 2 フレンド欄 1タップ参加の準備が完了しました！", flush=True)
                    print("================================================================", flush=True)
                    if gamertag:
                        print(f"  🤖 Bot ゲーマータグ : {gamertag}", flush=True)
                    print("  [Switch / Switch 2 での参加手順 (初回のみフレンド追加)]", flush=True)
                    print("    1. マイクラを起動 →「遊ぶ」→「ソーシャル（フレンド）」", flush=True)
                    if gamertag:
                        print(f"    2.「フレンドを追加」で 「{gamertag}」 を検索して追加", flush=True)
                    else:
                        print("    2.「フレンドを追加」で認証したサブアカウントのゲーマータグを検索して追加", flush=True)
                    print("    3. 数十秒以内に自動でフレンド承認＆招待が届きます", flush=True)
                    print("    4.「遊ぶ」→「ワールド / フレンド」欄に出るサーバーを 1タップで参加！", flush=True)
                    print("  ※ 次回以降は起動するたびに自動でフレンド欄に表示されます（IP入力・DNS変更不要）", flush=True)
                    print("================================================================", flush=True)
                    return 0

        if time.time() - last_heartbeat >= 10:
            last_heartbeat = time.time()
            if code_shown:
                print("  ... ブラウザでの Xbox ログイン完了を待機中 ...", flush=True)
            else:
                print("  ... サーバー＆MCXboxBroadcast の起動を待機中 ...", flush=True)

        time.sleep(poll_interval)

    print("⏱️  タイムアウトしました（認証コード入力待ち、またはサーバー起動中の可能性があります）。", flush=True)
    print("   状態確認: bash mc-gce.sh setup-switch --status  /  ログ: bash mc-gce.sh console", flush=True)
    return 1


def main():
    if len(sys.argv) < 2:
        print("Usage: mc-watch-xbox-auth.py <log_path> [prev_inode] [prev_size] [timeout_sec] [gamertag_out]", file=sys.stderr)
        sys.exit(1)
    log_path = sys.argv[1]
    prev_inode = int(sys.argv[2]) if len(sys.argv) > 2 else 0
    prev_size = int(sys.argv[3]) if len(sys.argv) > 3 else 0
    timeout_sec = int(sys.argv[4]) if len(sys.argv) > 4 else 300
    gamertag_out = sys.argv[5] if len(sys.argv) > 5 else ""
    sys.exit(watch_log(log_path, prev_inode, prev_size, timeout_sec, gamertag_out))


if __name__ == "__main__":
    main()
PYEOF
chmod +x /usr/local/bin/mc-watch-xbox-auth.py

cat >/usr/local/bin/mc-setup-switch <<'EOF'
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
  echo " 🎮 Switch / Switch 2 フレンド配信 (MCXboxBroadcast) ステータス"
  echo "================================================================"
  if [[ -f "$EXT_JAR" ]]; then
    local ver tag sess
    ver=$(cat "$VER_FILE" 2>/dev/null || echo "導入済み")
    tag=$(cat "$GAMERTAG_FILE" 2>/dev/null || echo "(未記録)")
    echo "  拡張機能        : 有効 (${ver})"
    echo "  認証キャッシュ  : $([[ -f "$CACHE_JSON" ]] && echo '保存済み (再起動後も自動ログイン)' || echo '未認証')"
    echo "  Bot ゲーマータグ: ${tag}"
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
echo " 🎮 Nintendo Switch / Switch 2 フレンド欄 1タップ参加セットアップ"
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

echo "[STEP 2/3] GeyserMC (NetherNet 外部IP) & MCXboxBroadcast 設定を最適化中..."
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
  echo "[OK] 再起動しました。認証状態は 'bash mc-gce.sh setup-switch --status' で確認できます。"
  exit 0
fi

RC=0
/usr/local/bin/mc-watch-xbox-auth.py "$LOG_PATH" "$PREV_INODE" "$PREV_SIZE" 300 "$GAMERTAG_FILE" || RC=$?

# 初回起動で生成された mcxboxbroadcast/config.yml にフレンド自動削除無効化パッチを適用
if [[ -f "${DATA_DIR}/config.yml" ]]; then
  /usr/local/bin/mc-tune-configs.py "$MC_DIR" --external-ip "$CUR_EXT_IP" || true
  chown -R minecraft:minecraft "$DATA_DIR" || true
fi

exit "$RC"
EOF
chmod +x /usr/local/bin/mc-setup-switch

cat >/usr/local/bin/mc-status <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
EXT_IP=$(curl -fsS --max-time 2 -H "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip 2>/dev/null || echo "(取得不可)")
MACHINE_TYPE=$(curl -fsS --max-time 2 -H "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/instance/machine-type 2>/dev/null | awk -F/ '{print $NF}' || echo "不明")
CPU_MODEL=$(awk -F': ' '/model name/{print $2; exit}' /proc/cpuinfo || echo "不明")
SRV_VER=$(cat /opt/minecraft/.server_version 2>/dev/null || echo "未確認")
SVC_STATE=$(systemctl is-active minecraft 2>/dev/null || echo "inactive")
ONLINE=$(/usr/local/bin/mc-watchdog.py --query-only 2>/dev/null || echo "offline")
NOW=$(date +%s)
DEADLINE=$(cat /run/minecraft/deadline_epoch 2>/dev/null || echo 0)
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
echo " 🎮 Google Cloud Hyper Minecraft Server ステータス"
echo "================================================================"
echo "  マシンタイプ    : ${MACHINE_TYPE}"
echo "  実CPU           : ${CPU_MODEL} ($(nproc) vCPU)"
echo "  メモリ使用      : $(free -h | awk '/^Mem:/{print $3 " / " $2}')"
echo "  サーバー基盤    : ${SRV_VER}"
echo "  サービス状態    : ${SVC_STATE}"
echo "  オンライン人数  : ${ONLINE} (Java + 統合版 合計)"
echo "  自動停止残り    : ${REM_STR}"
echo "  Switch フレンド : ${SWITCH_STR}"
echo "----------------------------------------------------------------"
echo "  ☕ Java版 接続先 : ${EXT_IP}:25565"
echo "  📱 統合版 接続先 : アドレス ${EXT_IP}  /  ポート 19132"
echo "================================================================"
EOF
chmod +x /usr/local/bin/mc-status

# ------------------------------------------------------------------------------
# 11. systemd サービス (最優先 Nice=-10 / 大容量FD) & 自動停止タイマー登録
# ------------------------------------------------------------------------------
cat >/etc/systemd/system/minecraft.service <<EOF
[Unit]
Description=Hyper Minecraft Server (Purpur/Paper + GeyserMC + Floodgate)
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
ExecStart=/usr/bin/tmux -L mc-srv new-session -d -s mc "${MC_DIR}/start-server.sh"
ExecStop=/usr/local/bin/mc-graceful-stop
Restart=on-failure
RestartSec=10
TimeoutStopSec=60

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/mc-watchdog.env <<EOF
AUTO_STOP_MIN=${AUTO_STOP_MIN}
IDLE_STOP_MIN=${IDLE_STOP_MIN}
STARTUP_GRACE_MIN=20
EOF

cat >/etc/systemd/system/mc-watchdog.service <<'EOF'
[Unit]
Description=Minecraft Auto-Stop Watchdog
After=minecraft.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/mc-watchdog.py
EOF

cat >/etc/systemd/system/mc-watchdog.timer <<'EOF'
[Unit]
Description=Run Minecraft Auto-Stop Watchdog every minute

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min
Unit=mc-watchdog.service

[Install]
WantedBy=timers.target
EOF

NOW_EPOCH=$(date +%s)
echo "$NOW_EPOCH" >"${STATE_DIR}/boot_epoch"
echo "0" >"${STATE_DIR}/idle_minutes"
rm -f "${STATE_DIR}/warned_5m" "${STATE_DIR}/warned_1m"
if [[ "$AUTO_STOP_MIN" =~ ^[0-9]+$ ]] && [[ "$AUTO_STOP_MIN" -gt 0 ]]; then
  echo "$(( NOW_EPOCH + AUTO_STOP_MIN * 60 ))" >"${STATE_DIR}/deadline_epoch"
else
  echo "0" >"${STATE_DIR}/deadline_epoch"
fi

# 2回目以降の起動時は、毎回起動前に最新の GCE 外部IP を Geyser NetherNet advertise-addresses に同期
CUR_EXT_IP="$(get_external_ip)"
if [[ -f "${MC_DIR}/plugins/Geyser-Spigot/config.yml" ]]; then
  /usr/local/bin/mc-tune-configs.py "$MC_DIR" --external-ip "$CUR_EXT_IP" || true
fi

chown -R "${MC_USER}:${MC_USER}" "$MC_DIR"

# 既存ワールドがあれば起動前に自動バックアップ
if [[ -d "${MC_DIR}/world" ]]; then
  /usr/local/bin/mc-backup || true
fi

systemctl daemon-reload
systemctl enable minecraft.service mc-watchdog.timer
systemctl restart minecraft.service
systemctl restart mc-watchdog.timer

# ------------------------------------------------------------------------------
# 12. 初回生成後の Paper/Purpur/GeyserMC/MCXboxBroadcast 本気チューニング適用
# ------------------------------------------------------------------------------
if [[ ! -f "${MC_DIR}/.hyper_tuned_v3" ]]; then
  echo "[STEP] 初期設定ファイル生成を待機中 (Paper/Purpur & GeyserMC)..."
  GEYSER_CFG="${MC_DIR}/plugins/Geyser-Spigot/config.yml"
  PAPER_WORLD_CFG="${MC_DIR}/config/paper-world-defaults.yml"
  for _ in $(seq 1 90); do
    if [[ -f "$GEYSER_CFG" ]] && [[ -f "$PAPER_WORLD_CFG" ]]; then
      break
    fi
    sleep 2
  done

  CUR_EXT_IP="$(get_external_ip)"
  if /usr/local/bin/mc-tune-configs.py "$MC_DIR" --external-ip "$CUR_EXT_IP"; then
    chown -R "${MC_USER}:${MC_USER}" "$MC_DIR"
    echo "[STEP] 最適チューニングを反映するため Minecraft を優雅再起動中..."
    systemctl restart minecraft.service
  fi
  touch "${MC_DIR}/.hyper_tuned_v3"
  chown "${MC_USER}:${MC_USER}" "${MC_DIR}/.hyper_tuned_v3"
fi

/usr/local/bin/mc-status || true
echo "[$(date -Iseconds)] Hyper Minecraft GCE Startup Script v3 完了！"
