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
                    print("   もう一度 'bash mc-gce.sh setup-switch' を実行してください。", flush=True)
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
