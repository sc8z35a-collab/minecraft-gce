#!/usr/bin/env python3
"""
minecraft-gce v4 鉄壁アイドル自動停止ウォッチャー (クレジット浪費ゼロ保証)
- 全並列スロット (main + srv2..4) を横断監視
- 15分以上「全サーバー 0人」または「全サーバー停止/無操作」が継続したら自動保存＆VM電源OFF
- プレイヤー参加 / Chunky 事前生成 / Web 管理画面操作は稼働中としてカウント
- 原子ファイル書き込み＋flock で状態破損を完全防止
"""
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mc_lib as lib  # noqa: E402

WARN5_FILE = os.path.join(lib.STATE_DIR, "warned_5m")
WARN1_FILE = os.path.join(lib.STATE_DIR, "warned_1m")
IDLE_WARN5_FILE = os.path.join(lib.STATE_DIR, "idle_warned_5m")
IDLE_WARN1_FILE = os.path.join(lib.STATE_DIR, "idle_warned_1m")
PREGEN_MARKER = os.path.join(lib.STATE_DIR, "pregen_active")


def broadcast_all(msg: str):
    for slot in lib.load_slots():
        if lib.slot_tmux_alive(slot):
            lib.send_console_cmd(slot, f"say {msg}")


def is_chunky_running() -> bool:
    """直近のログで Chunky 事前生成がアクティブ進行中か判定"""
    for slot in lib.load_slots():
        log_path = os.path.join(slot["dir"], "logs", "latest.log")
        if not os.path.exists(log_path):
            continue
        try:
            st = os.stat(log_path)
            if time.time() - st.st_mtime > 90:
                continue
            with open(log_path, "rb") as f:
                f.seek(max(0, st.st_size - 4096))
                tail = f.read().decode("utf-8", errors="replace")
            lines = [ln for ln in tail.splitlines() if "[Chunky]" in ln]
            if lines:
                last = lines[-1]
                if "Task running for" in last or "processed:" in last:
                    return True
        except OSError:
            continue
    return False


def shutdown_vm(reason: str, dry_run: bool = False):
    print(f"[WATCHDOG] 自動停止を実行します: {reason}", flush=True)
    lib.log_event("watchdog", "warn", f"自動停止を実行: {reason}")
    if dry_run:
        return
    broadcast_all(f"[Server] {reason} 10秒後に全ワールドを保存してVMを自動停止します。")
    time.sleep(10)
    for slot in lib.load_slots():
        subprocess.run(["systemctl", "stop", slot["service"]], check=False)
    subprocess.run(["sync"], check=False)
    subprocess.run(["systemctl", "poweroff"], check=False)
    sys.exit(0)


def check_once(dry_run: bool = False) -> str:
    """1分ごとのチェックを実行し、判定結果文字列を返す (テスト容易化)"""
    lib.ensure_dirs()
    now = int(time.time())
    cfg = lib.load_env_file(lib.WATCHDOG_ENV)
    idle_limit = int(cfg.get("IDLE_STOP_MIN", "15") or 15)
    grace_min = int(cfg.get("STARTUP_GRACE_MIN", "5") or 5)

    def read_int(name: str, default: int = 0) -> int:
        p = os.path.join(lib.STATE_DIR, name)
        try:
            return int(open(p, encoding="utf-8").read().strip())
        except Exception:
            return default

    # 1) 最大稼働時間チェック
    deadline = read_int("deadline_epoch", 0)
    if deadline > 0:
        rem_sec = deadline - now
        if rem_sec <= 0:
            shutdown_vm("最大稼働時間に達しました。", dry_run=dry_run)
            return "shutdown:deadline"
        elif rem_sec <= 65 and not os.path.exists(WARN1_FILE):
            broadcast_all("[Server] 残り約1分で自動停止します（延長は管理サイトまたは bash mc-gce.sh extend 60）。")
            lib.atomic_write(WARN1_FILE, f"{now}\n")
        elif rem_sec <= 305 and not os.path.exists(WARN5_FILE):
            broadcast_all("[Server] 残り約5分で自動停止します（延長は管理サイトまたは bash mc-gce.sh extend 60）。")
            lib.atomic_write(WARN5_FILE, f"{now}\n")

    # 2) 無人・無操作自動停止チェック (既定: 15分)
    if idle_limit <= 0:
        return "idle_disabled"

    boot_ts = read_int("boot_epoch", now)
    slots = lib.load_slots()
    total_online = 0
    any_slp_online = False
    for slot in slots:
        slp = lib.query_slp("127.0.0.1", int(slot["java_port"]), timeout=2.0)
        if slp is not None:
            any_slp_online = True
            total_online += int(slp["online"])

    # 初回起動直後のグレース期間中かつサーバー未起動なら待機 (起動完了したら即カウント開始可)
    if (now - boot_ts) < grace_min * 60 and not any_slp_online:
        return "in_startup_grace"

    # アクティブ判定: プレイヤー > 0 OR Chunky 事前生成中 OR 直近 60 秒以内の管理者操作
    last_act = read_int("last_activity_epoch", 0)
    recent_admin_activity = (now - last_act) < 60
    if total_online > 0 or is_chunky_running() or recent_admin_activity:
        with lib.file_lock("watchdog_state", timeout=3.0):
            lib.atomic_write(os.path.join(lib.STATE_DIR, "idle_minutes"), "0\n")
            for wf in (IDLE_WARN5_FILE, IDLE_WARN1_FILE):
                if os.path.exists(wf):
                    try:
                        os.unlink(wf)
                    except OSError:
                        pass
        return f"active:players={total_online}"

    # v4 重要修正: サーバーが停止中・クラッシュ中でも確実にアイドル時間を加算しクレジット浪費を防止！
    with lib.file_lock("watchdog_state", timeout=3.0):
        idle_min = read_int("idle_minutes", 0) + 1
        lib.atomic_write(os.path.join(lib.STATE_DIR, "idle_minutes"), f"{idle_min}\n")

    rem_idle = idle_limit - idle_min
    if rem_idle == 5 and not os.path.exists(IDLE_WARN5_FILE):
        broadcast_all(f"[Server] 無人状態が続いています。あと5分で自動保存＆VM停止します。")
        lib.atomic_write(IDLE_WARN5_FILE, f"{now}\n")
    elif rem_idle == 1 and not os.path.exists(IDLE_WARN1_FILE):
        broadcast_all(f"[Server] 無人状態が続いています。あと1分で自動保存＆VM停止します。")
        lib.atomic_write(IDLE_WARN1_FILE, f"{now}\n")

    if idle_min >= idle_limit:
        reason = (
            f"プレイヤー0人・無操作状態が{idle_limit}分継続しました。"
            if any_slp_online
            else f"サーバー停止・無操作状態が{idle_limit}分継続しました（クレジット節約のため自動停止）。"
        )
        shutdown_vm(reason, dry_run=dry_run)
        return "shutdown:idle"

    return f"idle:{idle_min}/{idle_limit}"


def main():
    if len(sys.argv) > 1 and sys.argv[1] == "--query-only":
        total = 0
        any_up = False
        for slot in lib.load_slots():
            slp = lib.query_slp("127.0.0.1", int(slot["java_port"]), timeout=2.0)
            if slp is not None:
                any_up = True
                total += int(slp["online"])
        print(str(total) if any_up else "offline")
        return

    dry_run = "--dry-run" in sys.argv
    if not dry_run:
        try:
            import mc_billing as _billing
            _billing.tick_ledger()
        except Exception:
            pass
    res = check_once(dry_run=dry_run)
    if dry_run:
        print(res)


if __name__ == "__main__":
    main()
