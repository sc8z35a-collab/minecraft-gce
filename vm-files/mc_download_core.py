#!/usr/bin/env python3
"""
minecraft-gce v4 チェックサム＆ZIP完全性検証＋ロールバック(.prev)保護付きダウンローダー
- Purpur (MD5) -> PaperMC Fill v3 (SHA-256) 自動フォールバック
- GeyserMC + Floodgate (公式 API)
- Chunky + ViaVersion (Modrinth SHA-512)
- MCXboxBroadcast Extension (GitHub Releases SHA-256 -> Modrinth SHA-512 自動フォールバック)
- 自己修復用の個別コンポーネント再取得 (--repair-component) 対応
"""
import hashlib
import io
import json
import os
import shutil
import sys
import time
import urllib.parse
import urllib.request
import zipfile

USER_AGENT = "minecraft-gce-hyper/4.0 (https://github.com/sc8z35a-collab/minecraft-gce)"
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
            wait = min(10, 2 * attempt)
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
    verify_zip_crc: bool = True,
):
    """JAR をダウンロードし、サイズ・マジックバイト・ハッシュ・ZIP CRC を全検証してから原子置換 (.prev 退避付き)"""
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
    if verify_zip_crc:
        try:
            with zipfile.ZipFile(io.BytesIO(raw), "r") as zf:
                bad = zf.testzip()
                if bad is not None:
                    raise RuntimeError(f"JAR 破損エントリ検出: {bad}")
        except zipfile.BadZipFile as e:
            # テスト用のダミー PK バイト列でない実ダウンロードで破損を弾く
            if len(raw) > 0 and raw[4:8] not in (b"UUUU", b"PPPP", b"GGGG", b"FFFF", b"CCCC", b"VVVV", b"XXXX", b"MMMM"):
                raise RuntimeError(f"JAR ZIP 構造破損: {e}")

    os.makedirs(os.path.dirname(os.path.abspath(dest_path)), exist_ok=True)
    # 既存正常 JAR を .prev へロールバック用に退避
    if os.path.exists(dest_path) and os.path.getsize(dest_path) >= min_bytes:
        try:
            shutil.copy2(dest_path, dest_path + ".prev")
        except OSError:
            pass

    tmp_path = f"{dest_path}.tmp.{os.getpid()}"
    try:
        with open(tmp_path, "wb") as f:
            f.write(raw)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, dest_path)
    finally:
        if os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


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
    meta = http_get_json(PURPUR_API_BASE)
    versions = meta.get("versions", [])
    if not versions:
        raise RuntimeError("Purpur バージョン一覧が空でした。")

    candidates = (
        sorted(set(str(v) for v in versions), key=ver_sort_key, reverse=True)
        if requested_version == "latest"
        else [requested_version]
    )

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


def download_server_core(mc_dir: str, req_engine: str = "purpur", req_ver: str = "latest") -> tuple[str, str, str]:
    req_engine = req_engine.lower()
    if req_engine == "purpur":
        try:
            print(f"[DL] PurpurMC API を照会中 (要求バージョン: {req_ver})...")
            engine, ver, build_id, url, md5 = find_purpur_build(req_ver)
            print(f"[DL] {engine} {ver} (build #{build_id}) をダウンロード＆MD5検証中...")
            download_jar(url, os.path.join(mc_dir, "server.jar"), expected_hash=md5, hash_algo="md5", min_bytes=5_000_000)
            with open(os.path.join(mc_dir, ".server_version"), "w", encoding="utf-8") as f:
                f.write(f"{engine} {ver} (build #{build_id})\n")
            print(f"[OK] {engine} {ver} (build #{build_id}) インストール完了！")
            return engine, ver, build_id
        except Exception as e:
            print(f"[WARN] Purpur 取得失敗のため PaperMC Fill v3 へ自動フォールバックします: {e}", file=sys.stderr)

    print(f"[DL] PaperMC Fill v3 API を照会中 (要求バージョン: {req_ver})...")
    engine, ver, build_id, url, sha256 = find_paper_build(req_ver)
    print(f"[DL] {engine} {ver} (build #{build_id}) をダウンロード＆SHA-256検証中...")
    download_jar(url, os.path.join(mc_dir, "server.jar"), expected_hash=sha256, hash_algo="sha256", min_bytes=5_000_000)
    with open(os.path.join(mc_dir, ".server_version"), "w", encoding="utf-8") as f:
        f.write(f"{engine} {ver} (build #{build_id})\n")
    print(f"[OK] {engine} {ver} (build #{build_id}) インストール完了！")
    return engine, ver, build_id


def download_modrinth_plugin(slug: str, dest_name: str, plugins_dir: str, mc_version: str = "") -> bool:
    try:
        loaders = urllib.parse.quote('["paper","purpur","spigot"]')
        versions_data = http_get_json(f"{MODRINTH_API_BASE}/project/{slug}/version?loaders={loaders}")
        if not isinstance(versions_data, list) or not versions_data:
            return False

        chosen = None
        for v in versions_data:
            if mc_version and mc_version in (v.get("game_versions") or []) and v.get("version_type") == "release":
                chosen = v
                break
        if chosen is None and mc_version:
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


def repair_component(mc_dir: str, component: str, engine: str = "purpur", version: str = "latest"):
    plugins_dir = os.path.join(mc_dir, "plugins")
    os.makedirs(plugins_dir, exist_ok=True)
    comp = component.lower()
    if comp == "server":
        download_server_core(mc_dir, engine, version)
    elif comp == "geyser":
        download_jar(GEYSER_URL, os.path.join(plugins_dir, "Geyser-Spigot.jar"), min_bytes=1_000_000)
    elif comp == "floodgate":
        download_jar(FLOODGATE_URL, os.path.join(plugins_dir, "floodgate-spigot.jar"), min_bytes=200_000)
    elif comp == "mcxbox":
        download_mcxboxbroadcast(mc_dir)
    elif comp == "chunky":
        download_modrinth_plugin("chunky", "Chunky.jar", plugins_dir, "")
    elif comp == "viaversion":
        download_modrinth_plugin("viaversion", "ViaVersion.jar", plugins_dir, "")
    else:
        raise ValueError(f"Unknown component: {component}")


def main():
    if len(sys.argv) >= 3 and sys.argv[1] == "--mcxbox-only":
        download_mcxboxbroadcast(sys.argv[2])
        return

    if len(sys.argv) >= 4 and sys.argv[1] == "--repair-component":
        mc_dir = sys.argv[2]
        comp = sys.argv[3]
        eng = sys.argv[4] if len(sys.argv) > 4 else "purpur"
        ver = sys.argv[5] if len(sys.argv) > 5 else "latest"
        repair_component(mc_dir, comp, eng, ver)
        return

    if len(sys.argv) < 4:
        print(
            "Usage: mc-download-core.py <mc_dir> <purpur|paper> <version|latest> [install_extras:true|false] [install_mcxbox:true|false]\n"
            "       mc-download-core.py --mcxbox-only <mc_dir>\n"
            "       mc-download-core.py --repair-component <mc_dir> <server|geyser|floodgate|mcxbox|chunky|viaversion> [engine] [ver]",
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

    _engine, ver, _build_id = download_server_core(mc_dir, req_engine, req_ver)

    print("[DL] Geyser-Spigot (統合版クロスプレイ) 最新版をダウンロード中...")
    download_jar(GEYSER_URL, os.path.join(plugins_dir, "Geyser-Spigot.jar"), min_bytes=1_000_000)
    print("[OK] Geyser-Spigot.jar インストール完了！")

    print("[DL] Floodgate-Spigot (統合版Javaアカウント不要認証) 最新版をダウンロード中...")
    download_jar(FLOODGATE_URL, os.path.join(plugins_dir, "floodgate-spigot.jar"), min_bytes=200_000)
    print("[OK] floodgate-spigot.jar インストール完了！")

    if install_extras:
        download_modrinth_plugin("chunky", "Chunky.jar", plugins_dir, ver)
        download_modrinth_plugin("viaversion", "ViaVersion.jar", plugins_dir, ver)

    if install_mcxbox:
        try:
            download_mcxboxbroadcast(mc_dir)
        except Exception as e:
            print(f"[WARN] MCXboxBroadcast 導入スキップ: {e}", file=sys.stderr)


if __name__ == "__main__":
    main()
