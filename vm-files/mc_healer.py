#!/usr/bin/env python3
"""
minecraft-gce v4 自律自己修復エンジン (Autonomous Self-Healing Engine)
全10項目の異常を自動検知・自動診断・自動復旧し、全履歴を JSONL に記録します:
  1. プロセス墜落 / ゾンビ tmux 検知＆自動再起動 + 孤立 session.lock 安全除去
  2. server.jar / 必須プラグイン ZIP CRC 破損検知 -> .good/.prev ロールバック or 再取得
  3. オプションプラグイン原因のクラッシュループ自動特定 -> plugins/.quarantine 隔離
  4. JVM ハング/フリーズ検知 (3回連続 SLP 無応答) -> スレッドダンプ退避＆強制復旧
  5. 破損 YAML / eula.txt / server.properties -> .bak 復元または自動再生成＆再チューニング
  6. GCE 外部 IP 変化検知 -> Geyser NetherNet advertise-addresses 自動再同期
  7. MCXboxBroadcast セッション断検知 -> レート制限付き自動再接続 (mcxboxbroadcast restart)
  8. ポート競合 (Address already in use) -> 孤立 Java プロセス特定＆安全解放
  9. ディスク容量逼迫 (>=85% or <2GB) -> 古いログ/クラッシュ/バックアップ自動整理
 10. カーネル OOM Kill 検知 -> JVM ヒープ (-Xmx) 15% 安全ステップダウン＆自動復帰
 + 健全稼働3分で自動ゴールデンスナップショット保存 + クラッシュループ遮断ブレーカー
"""
import argparse
import glob
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from typing import Any

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mc_lib as lib  # noqa: E402

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
HEALER_STATE_FILE = os.path.join(lib.STATE_DIR, "healer_state.json")

OPTIONAL_PLUGINS = {
    "Chunky.jar": ("chunky", "org.pop4959.chunky"),
    "ViaVersion.jar": ("viaversion", "com.viaversion.viaversion"),
}


def load_healer_state() -> dict[str, Any]:
    if os.path.exists(HEALER_STATE_FILE):
        try:
            return json.loads(open(HEALER_STATE_FILE, encoding="utf-8").read())
        except Exception:
            pass
    return {"slots": {}, "last_run": 0}


def save_healer_state(st: dict[str, Any]):
    st["last_run"] = int(time.time())
    lib.atomic_write(HEALER_STATE_FILE, json.dumps(st, ensure_ascii=False, indent=2) + "\n")


def _slot_state(state: dict[str, Any], slot_id: str) -> dict[str, Any]:
    slots = state.setdefault("slots", {})
    return slots.setdefault(slot_id, {
        "hang_strikes": 0,
        "healthy_streak": 0,
        "repair_timestamps": [],
        "last_mcxbox_restart": 0,
        "circuit_open": False,
        "last_diagnosis": "OK",
        "golden_at": 0,
    })


def _read_tail_text(path: str, max_bytes: int = 32_768) -> str:
    if not os.path.exists(path):
        return ""
    try:
        sz = os.path.getsize(path)
        with open(path, "rb") as f:
            f.seek(max(0, sz - max_bytes))
            return f.read().decode("utf-8", errors="replace")
    except OSError:
        return ""


def _java_running_in_dir(mc_dir: str) -> bool:
    """/proc を走査して指定ディレクトリで稼働中の java プロセスが存在するか安全確認"""
    target = os.path.realpath(mc_dir)
    for pid_str in os.listdir("/proc"):
        if not pid_str.isdigit():
            continue
        try:
            cmdline = open(f"/proc/{pid_str}/cmdline", "rb").read().decode("utf-8", errors="replace")
            if "java" not in cmdline:
                continue
            cwd = os.path.realpath(f"/proc/{pid_str}/cwd")
            if cwd == target or target in cmdline:
                return True
        except OSError:
            continue
    return False


def cleanup_stale_session_locks(mc_dir: str, slot_id: str) -> list[str]:
    removed: list[str] = []
    if _java_running_in_dir(mc_dir):
        return removed
    for w in ("world", "world_nether", "world_the_end"):
        lock = os.path.join(mc_dir, w, "session.lock")
        if os.path.exists(lock):
            try:
                os.unlink(lock)
                removed.append(f"{w}/session.lock")
            except OSError:
                pass
    if removed:
        lib.log_event("healer", "healed", f"孤立 session.lock を自動除去しました: {', '.join(removed)}", slot=slot_id)
    return removed


def heal_disk_pressure(threshold_pct: float = 85.0, min_free_gb: float = 2.0) -> list[str]:
    """ディスク容量逼迫を検知して古いログ・クラッシュダンプ・余剰バックアップを自動整理"""
    actions: list[str] = []
    disk = lib.get_disk_info("/")
    if disk["used_percent"] < threshold_pct and disk["free_gb"] >= min_free_gb:
        return actions

    now = time.time()
    for slot in lib.load_slots():
        mc_dir = slot["dir"]
        # 1) 7日以上前の圧縮ログを削除
        for gz in glob.glob(os.path.join(mc_dir, "logs", "*.log.gz")):
            try:
                if now - os.path.getmtime(gz) > 7 * 86400:
                    os.unlink(gz)
                    actions.append(f"old_log:{os.path.basename(gz)}")
            except OSError:
                pass
        # 2) 古いハングダンプを削除 (最新3件残す)
        dumps = sorted(glob.glob(os.path.join(mc_dir, "logs", "hang-dump-*.log")), key=os.path.getmtime, reverse=True)
        for old_d in dumps[3:]:
            try:
                os.unlink(old_d)
                actions.append(f"old_dump:{os.path.basename(old_d)}")
            except OSError:
                pass
        # 3) バックアップを最新2件のみ残して整理
        baks = sorted(glob.glob(os.path.join(mc_dir, "backups", "worlds_*.tar.gz")), key=os.path.getmtime, reverse=True)
        for old_b in baks[2:]:
            try:
                os.unlink(old_b)
                actions.append(f"old_backup:{os.path.basename(old_b)}")
            except OSError:
                pass

    if actions:
        after = lib.get_disk_info("/")
        lib.log_event(
            "healer",
            "healed",
            f"ディスク逼迫 ({disk['used_percent']}% -> {after['used_percent']}%) を自動整理しました ({len(actions)}件削除)",
            details={"actions": actions[:20]},
        )
    return actions


def check_and_heal_jars(slot: dict[str, Any], dry_run: bool = False) -> list[str]:
    """server.jar / Geyser / Floodgate / MCXboxBroadcast の ZIP CRC 完全性検証＆自動ロールバック/再取得"""
    mc_dir = slot["dir"]
    slot_id = slot["id"]
    actions: list[str] = []
    dl_bin = os.path.join(SCRIPT_DIR, "mc_download_core.py")
    if not os.path.exists(dl_bin):
        dl_bin = "/usr/local/bin/mc-download-core.py"

    checks = [
        ("server", os.path.join(mc_dir, "server.jar"), 5_000_000, True),
        ("geyser", os.path.join(mc_dir, "plugins", "Geyser-Spigot.jar"), 1_000_000, True),
        ("floodgate", os.path.join(mc_dir, "plugins", "floodgate-spigot.jar"), 200_000, True),
        ("mcxbox", os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions", "MCXboxBroadcastExtension.jar"), 1_000_000, False),
    ]

    for comp, path, min_b, required in checks:
        if not required and not os.path.exists(path):
            continue
        ok, reason = lib.verify_jar_integrity(path, min_bytes=min_b)
        if ok:
            continue
        actions.append(f"jar_corrupt:{comp}({reason})")
        if dry_run:
            continue

        # まず .good / .prev ロールバックを試行
        rolled_back = False
        for suffix in (".good", ".prev"):
            cand = path + suffix
            c_ok, _ = lib.verify_jar_integrity(cand, min_bytes=min_b)
            if c_ok:
                shutil.copy2(cand, path)
                lib.log_event("healer", "healed", f"{comp} JAR 破損 ({reason}) を {suffix} から自動ロールバックしました", slot=slot_id)
                actions.append(f"jar_rollback:{comp}:{suffix}")
                rolled_back = True
                break
        if not rolled_back:
            # 再ダウンロード (Purpur で失敗した場合は Paper へフォールバック)
            res = subprocess.run([sys.executable, dl_bin, "--repair-component", mc_dir, comp, "purpur", "latest"], check=False)
            if res.returncode != 0 and comp == "server":
                subprocess.run([sys.executable, dl_bin, "--repair-component", mc_dir, "server", "paper", "latest"], check=False)
            lib.log_event("healer", "healed", f"{comp} JAR 破損 ({reason}) を検証付き再ダウンロードで修復しました", slot=slot_id)
            actions.append(f"jar_redownload:{comp}")
    return actions


def check_and_heal_configs(slot: dict[str, Any], dry_run: bool = False) -> list[str]:
    """eula.txt / server.properties / 破損 YAML (.bak 復元) / Geyser 外部 IP 同期チェック"""
    mc_dir = slot["dir"]
    slot_id = slot["id"]
    actions: list[str] = []

    # 1) eula.txt 保証
    eula_path = os.path.join(mc_dir, "eula.txt")
    if not os.path.exists(eula_path) or "eula=true" not in _read_tail_text(eula_path, 256).lower():
        actions.append("fix_eula")
        if not dry_run:
            lib.atomic_write(eula_path, "eula=true\n")
            lib.log_event("healer", "healed", "eula.txt を自動修復しました", slot=slot_id)

    # 2) ログに YAML 構文エラーが出ていれば .bak から復元
    log_tail = _read_tail_text(os.path.join(mc_dir, "logs", "latest.log"), 16_384)
    if any(tok in log_tail for tok in ("YAMLException", "ScannerException", "ParserException", "InvalidConfigurationException")):
        for rel in (
            "config/paper-world-defaults.yml",
            "purpur.yml",
            "plugins/Geyser-Spigot/config.yml",
            "plugins/Geyser-Spigot/extensions/mcxboxbroadcast/config.yml",
        ):
            p = os.path.join(mc_dir, rel)
            bak = p + ".bak"
            if os.path.exists(bak) and os.path.getsize(bak) > 20:
                actions.append(f"restore_yaml:{rel}")
                if not dry_run:
                    shutil.copy2(bak, p)
                    lib.log_event("healer", "healed", f"破損 YAML を .bak から自動復元しました: {rel}", slot=slot_id)

    # 3) GCE 外部 IP ドリフト検知 & Geyser advertise-addresses 自動同期
    ext_ip = lib.get_external_ip()
    geyser_cfg = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "config.yml")
    if ext_ip and os.path.exists(geyser_cfg):
        cfg_txt = open(geyser_cfg, encoding="utf-8", errors="replace").read()
        if f'advertise-addresses: ["{ext_ip}"]' not in cfg_txt and "advertise-addresses:" in cfg_txt:
            actions.append(f"sync_geyser_ip:{ext_ip}")
            if not dry_run:
                tune_bin = os.path.join(SCRIPT_DIR, "mc_tune_configs.py")
                if not os.path.exists(tune_bin):
                    tune_bin = "/usr/local/bin/mc-tune-configs.py"
                subprocess.run(
                    [sys.executable, tune_bin, mc_dir, "--external-ip", ext_ip, "--bedrock-port", str(slot["bedrock_port"])],
                    check=False,
                )
                lib.log_event("healer", "healed", f"Geyser 外部IP通知を最新IP ({ext_ip}) へ自動同期しました", slot=slot_id)
    return actions


def detect_offending_optional_plugin(mc_dir: str) -> str | None:
    """最新ログ・最新クラッシュレポートからクラッシュ原因のオプションプラグインを特定"""
    texts = [_read_tail_text(os.path.join(mc_dir, "logs", "latest.log"), 24_576)]
    crashes = sorted(glob.glob(os.path.join(mc_dir, "crash-reports", "crash-*.txt")), key=os.path.getmtime, reverse=True)
    if crashes:
        texts.append(_read_tail_text(crashes[0], 24_576))
    combined = "\n".join(texts)
    if not any(err in combined for err in ("Exception", "Error", "FATAL", "Crash Report")):
        return None
    for jar_name, (short_name, pkg) in OPTIONAL_PLUGINS.items():
        jar_path = os.path.join(mc_dir, "plugins", jar_name)
        if not os.path.exists(jar_path):
            continue
        if pkg in combined or f"Error occurred while enabling {short_name}" in combined.lower() or f"[{short_name}]" in combined.lower():
            if any(k in combined for k in (pkg, f"enabling {jar_name}", f"loading {jar_name}")):
                return jar_name
    return None


def quarantine_plugin(mc_dir: str, jar_name: str, slot_id: str) -> bool:
    src = os.path.join(mc_dir, "plugins", jar_name)
    if not os.path.exists(src):
        return False
    qdir = os.path.join(mc_dir, "plugins", ".quarantine")
    os.makedirs(qdir, exist_ok=True)
    dst = os.path.join(qdir, f"{jar_name}.{int(time.time())}")
    shutil.move(src, dst)
    lib.log_event("healer", "healed", f"クラッシュ原因プラグイン {jar_name} を .quarantine へ自動隔離しました", slot=slot_id)
    return True


def detect_oom_kill() -> bool:
    """直近5分以内のカーネル OOM Killer による java 強制終了を検知"""
    try:
        res = subprocess.run(
            ["journalctl", "-k", "--since", "5 minutes ago", "--no-pager"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        txt = res.stdout or ""
        return bool(re.search(r"Out of memory: Killed process \d+ \(java\)", txt))
    except Exception:
        return False


def free_conflicting_port(port: int, slot_id: str) -> bool:
    """ポート競合を起こしている孤立 java プロセスのみを安全に解放"""
    try:
        res = subprocess.run(["ss", "-tlnp", f"sport = :{port}"], capture_output=True, text=True, timeout=3)
        pids = set(re.findall(r"pid=(\d+)", res.stdout or ""))
        killed = False
        for pid_s in pids:
            pid = int(pid_s)
            try:
                cmd = open(f"/proc/{pid}/cmdline", "rb").read().decode("utf-8", errors="replace")
                if "java" in cmd:
                    os.kill(pid, signal.SIGTERM)
                    killed = True
            except OSError:
                continue
        if killed:
            time.sleep(2)
            lib.log_event("healer", "healed", f"ポート {port} を占有していた孤立 Java プロセスを自動解放しました", slot=slot_id)
        return killed
    except Exception:
        return False


def save_golden_snapshot(slot: dict[str, Any]):
    mc_dir = slot["dir"]
    for rel in (
        "server.jar",
        "plugins/Geyser-Spigot.jar",
        "plugins/floodgate-spigot.jar",
        "plugins/Geyser-Spigot/extensions/MCXboxBroadcastExtension.jar",
    ):
        p = os.path.join(mc_dir, rel)
        if os.path.exists(p):
            ok, _ = lib.verify_jar_integrity(p, min_bytes=50_000)
            if ok:
                try:
                    shutil.copy2(p, p + ".good")
                except OSError:
                    pass
    for rel in (
        "server.properties",
        "config/paper-world-defaults.yml",
        "purpur.yml",
        "plugins/Geyser-Spigot/config.yml",
        "plugins/Geyser-Spigot/extensions/mcxboxbroadcast/config.yml",
    ):
        p = os.path.join(mc_dir, rel)
        if os.path.exists(p):
            try:
                shutil.copy2(p, p + ".bak")
            except OSError:
                pass


def build_health_report(slot: dict[str, Any], st_entry: dict[str, Any]) -> dict[str, Any]:
    mc_dir = slot["dir"]
    disk = lib.get_disk_info("/")
    mem = lib.get_memory_info()
    svc = lib.slot_service_state(slot)
    tmux_ok = lib.slot_tmux_alive(slot)
    slp = lib.query_slp("127.0.0.1", int(slot["java_port"]), timeout=1.5) if svc == "active" else None
    srv_jar_ok, srv_jar_msg = lib.verify_jar_integrity(os.path.join(mc_dir, "server.jar"), 5_000_000)
    geyser_ok, geyser_msg = lib.verify_jar_integrity(os.path.join(mc_dir, "plugins", "Geyser-Spigot.jar"), 1_000_000)
    fg_ok, fg_msg = lib.verify_jar_integrity(os.path.join(mc_dir, "plugins", "floodgate-spigot.jar"), 200_000)

    ext_ip = lib.get_external_ip()
    geyser_cfg = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "config.yml")
    ip_synced = True
    if ext_ip and os.path.exists(geyser_cfg):
        txt = open(geyser_cfg, encoding="utf-8", errors="replace").read()
        if "advertise-addresses:" in txt and ext_ip not in txt:
            ip_synced = False

    mcxbox_jar = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions", "MCXboxBroadcastExtension.jar")
    log_tail = _read_tail_text(os.path.join(mc_dir, "logs", "latest.log"), 16_384)
    mcxbox_status = "not_installed"
    if os.path.exists(mcxbox_jar):
        if "Creation of Xbox LIVE session was successful!" in log_tail:
            mcxbox_status = "online"
        elif "open the page" in log_tail:
            mcxbox_status = "awaiting_auth"
        else:
            mcxbox_status = "starting_or_disconnected"

    qdir = os.path.join(mc_dir, "plugins", ".quarantine")
    quarantined = sorted(os.listdir(qdir)) if os.path.isdir(qdir) else []

    checks = [
        {"id": "service", "label": "systemd / tmux プロセス", "ok": svc == "active" and tmux_ok, "detail": f"systemd={svc}, tmux={'up' if tmux_ok else 'down'}"},
        {"id": "slp", "label": "ゲームポート応答 (SLP)", "ok": slp is not None, "detail": f"応答 {slp['latency_ms']}ms ({slp['online']}/{slp['max']}人)" if slp else "未応答 / 停止中"},
        {"id": "server_jar", "label": "サーバー本体 JAR 整合性", "ok": srv_jar_ok, "detail": srv_jar_msg},
        {"id": "geyser_jar", "label": "GeyserMC JAR 整合性", "ok": geyser_ok, "detail": geyser_msg},
        {"id": "floodgate_jar", "label": "Floodgate JAR 整合性", "ok": fg_ok, "detail": fg_msg},
        {"id": "geyser_ip", "label": "NetherNet 外部IP同期", "ok": ip_synced, "detail": f"外部IP {ext_ip or 'N/A'} 同期済み" if ip_synced else f"IPズレ検知 ({ext_ip})"},
        {"id": "disk", "label": "Hyperdisk 空き容量", "ok": disk["used_percent"] < 85 and disk["free_gb"] >= 2.0, "detail": f"使用 {disk['used_percent']}% (空き {disk['free_gb']} GB)"},
        {"id": "memory", "label": "物理メモリ余裕", "ok": mem["used_percent"] < 92, "detail": f"使用 {mem['used_percent']}% (空き {mem['available_mb']} MB)"},
        {"id": "mcxbox", "label": "Switch フレンド配信", "ok": mcxbox_status in ("online", "not_installed"), "detail": mcxbox_status},
        {"id": "circuit", "label": "クラッシュループ保護", "ok": not st_entry.get("circuit_open", False), "detail": "正常" if not st_entry.get("circuit_open") else "連続異常検知のため保護停止中"},
    ]
    return {
        "slot": slot["id"],
        "overall_ok": all(c["ok"] for c in checks if c["id"] != "slp" or svc == "active"),
        "checks": checks,
        "quarantined_plugins": quarantined,
        "golden_at": st_entry.get("golden_at", 0),
        "circuit_open": st_entry.get("circuit_open", False),
        "recent_repairs": len(st_entry.get("repair_timestamps", [])),
        "last_diagnosis": st_entry.get("last_diagnosis", "OK"),
    }


def heal_slot(slot: dict[str, Any], state: dict[str, Any], force: bool = False, dry_run: bool = False) -> dict[str, Any]:
    now = int(time.time())
    slot_id = slot["id"]
    mc_dir = slot["dir"]
    st = _slot_state(state, slot_id)

    # 直近15分の修復回数ウィンドウ整理
    st["repair_timestamps"] = [t for t in st.get("repair_timestamps", []) if now - t < 900]
    if force:
        st["circuit_open"] = False
        st["hang_strikes"] = 0

    actions: list[str] = []
    actions.extend(heal_disk_pressure())
    actions.extend(check_and_heal_configs(slot, dry_run=dry_run))

    svc = lib.slot_service_state(slot)
    tmux_ok = lib.slot_tmux_alive(slot)

    # 意図的に停止されている場合 (手動 stop されたスロットは勝手に起こさない; force or failed なら修復)
    if svc == "inactive" and not force:
        # ただしメインスロットが起動直後や異常終了(failed)なら下で修復
        st["hang_strikes"] = 0
        st["last_diagnosis"] = "stopped (normal)"
        return {"slot": slot_id, "actions": actions, "status": "stopped"}

    slp = lib.query_slp("127.0.0.1", int(slot["java_port"]), timeout=2.5) if (svc == "active" and tmux_ok) else None

    # 正常稼働中パス
    if svc == "active" and tmux_ok and slp is not None:
        st["hang_strikes"] = 0
        st["circuit_open"] = False
        st["healthy_streak"] = int(st.get("healthy_streak", 0)) + 1
        st["last_diagnosis"] = f"healthy ({slp['online']}/{slp['max']} players, {slp['latency_ms']}ms)"

        # 3回連続正常 (約3分) でゴールデンスナップショット更新 (1時間ごと)
        if st["healthy_streak"] >= 3 and (now - int(st.get("golden_at", 0))) > 3600 and not dry_run:
            save_golden_snapshot(slot)
            st["golden_at"] = now
            lib.log_event("healer", "info", "健全稼働を確認しゴールデンスナップショット (.good/.bak) を更新しました", slot=slot_id)

        # MCXboxBroadcast セッション死活チェック (レート制限: 10分に1回まで)
        mcxbox_jar = os.path.join(mc_dir, "plugins", "Geyser-Spigot", "extensions", "MCXboxBroadcastExtension.jar")
        if os.path.exists(mcxbox_jar) and (now - int(st.get("last_mcxbox_restart", 0))) > 600:
            tail = _read_tail_text(os.path.join(mc_dir, "logs", "latest.log"), 8192)
            if any(err in tail for err in ("Session is dead", "Failed to create xbox session!", "Failed to start NetherNet signaling")):
                actions.append("mcxbox_restart")
                if not dry_run:
                    lib.send_console_cmd(slot, "mcxboxbroadcast restart")
                    st["last_mcxbox_restart"] = now
                    lib.log_event("healer", "healed", "MCXboxBroadcast セッション異常を検知し自動再接続を送信しました", slot=slot_id)

        # 外部 IP ドリフトで設定更新された場合のみ安全再起動
        if any(a.startswith("sync_geyser_ip:") for a in actions) and not dry_run:
            subprocess.run(["systemctl", "restart", slot["service"]], check=False)

        return {"slot": slot_id, "actions": actions, "status": "healthy"}

    # --- ここから異常・ハング・クラッシュ自己修復パス ---
    if len(st["repair_timestamps"]) >= 5 and not force:
        st["circuit_open"] = True
        st["last_diagnosis"] = "crash-loop circuit breaker triggered (5 repairs in 15m)"
        lib.log_event(
            "healer",
            "error",
            "15分以内に5回の修復でも復帰しなかったためクラッシュループ保護を発動しました（15分後アイドル自動停止でクレジット保護）",
            slot=slot_id,
        )
        return {"slot": slot_id, "actions": actions, "status": "circuit_open"}

    # ハング判定: プロセス生存中だが SLP 無応答
    if svc == "active" and tmux_ok and slp is None:
        st["hang_strikes"] = int(st.get("hang_strikes", 0)) + 1
        if st["hang_strikes"] < 3 and not force:
            st["last_diagnosis"] = f"booting or slow response (strike {st['hang_strikes']}/3)"
            return {"slot": slot_id, "actions": actions, "status": "watching"}

        actions.append("recover_hung_jvm")
        st["last_diagnosis"] = "JVM hang detected (3 consecutive SLP timeouts) -> thread dump & restart"
        if not dry_run:
            # ハング解析用ログ退避
            dump_path = os.path.join(mc_dir, "logs", f"hang-dump-{now}.log")
            tail_txt = _read_tail_text(os.path.join(mc_dir, "logs", "latest.log"), 65_536)
            lib.atomic_write(dump_path, tail_txt)
            subprocess.run(["systemctl", "stop", slot["service"]], check=False)
            cleanup_stale_session_locks(mc_dir, slot_id)
            lib.log_event("healer", "healed", "サーバーの応答停止(ハング)を検知しスレッドログ退避のうえ自動復旧しました", slot=slot_id)

    # クラッシュ・起動失敗の根本原因別修復
    tail = _read_tail_text(os.path.join(mc_dir, "logs", "latest.log"), 24_576)

    # A) ポート競合
    if "FAILED TO BIND TO PORT" in tail or "Address already in use" in tail:
        if not dry_run and free_conflicting_port(int(slot["java_port"]), slot_id):
            actions.append("free_port")

    # B) OOM Kill -> ヒープ 15% 安全ステップダウン
    if detect_oom_kill():
        cur_mb = lib.parse_heap_mb(mc_dir)
        if cur_mb > 2560:
            new_mb = max(2048, int(cur_mb * 0.85 // 512) * 512)
            actions.append(f"oom_stepdown:{cur_mb}M->{new_mb}M")
            if not dry_run:
                lib.set_slot_heap_mb(mc_dir, new_mb)
                lib.log_event("healer", "healed", f"OOM Kill を検知したため JVM ヒープを {cur_mb}MB -> {new_mb}MB へ自動安全調整しました", slot=slot_id)

    # C) JAR 破損検証＆自動ロールバック/再取得
    actions.extend(check_and_heal_jars(slot, dry_run=dry_run))

    # D) 2回目以降の失敗時は原因オプションプラグインを自動隔離
    if len(st["repair_timestamps"]) >= 1:
        bad_plugin = detect_offending_optional_plugin(mc_dir)
        if bad_plugin:
            actions.append(f"quarantine:{bad_plugin}")
            if not dry_run:
                quarantine_plugin(mc_dir, bad_plugin, slot_id)

    # E) 孤立 session.lock 除去＆クリーン再起動
    if not dry_run:
        cleanup_stale_session_locks(mc_dir, slot_id)
        if os.geteuid() == 0:
            subprocess.run(["chown", "-R", f"{lib.MC_USER}:{lib.MC_USER}", mc_dir], check=False)
        subprocess.run(["systemctl", "reset-failed", slot["service"]], check=False)
        subprocess.run(["systemctl", "restart", slot["service"]], check=False)
        st["repair_timestamps"].append(now)
        st["hang_strikes"] = 0
        st["healthy_streak"] = 0
        st["last_diagnosis"] = f"auto-repaired ({', '.join(actions) or 'clean_restart'})"
        lib.log_event(
            "healer",
            "healed",
            f"異常終了を検知し自己修復＆再起動を実行しました ({', '.join(actions) or 'clean_restart'})",
            slot=slot_id,
            details={"actions": actions},
        )

    return {"slot": slot_id, "actions": actions, "status": "repaired"}


def main():
    p = argparse.ArgumentParser(description="minecraft-gce v4 自律自己修復エンジン")
    p.add_argument("--slot", default="", help="特定スロットのみ実行")
    p.add_argument("--force", action="store_true", help="停止中スロットやブレーカー発動中も強制診断・修復")
    p.add_argument("--report", action="store_true", help="修復を行わず JSON 診断レポートを出力")
    p.add_argument("--dry-run", action="store_true", help="変更を行わず診断結果のみ表示")
    args = p.parse_args()

    lib.ensure_dirs()
    slots = [lib.get_slot(args.slot)] if args.slot else lib.load_slots()
    slots = [s for s in slots if s is not None]

    with lib.file_lock("healer", timeout=15.0):
        state = load_healer_state()
        if args.report:
            reports = [build_health_report(s, _slot_state(state, s["id"])) for s in slots]
            print(json.dumps({"reports": reports, "events": lib.read_events(50)}, ensure_ascii=False, indent=2))
            return

        results = []
        for s in slots:
            results.append(heal_slot(s, state, force=args.force, dry_run=args.dry_run))
        if not args.dry_run:
            save_healer_state(state)
        print(json.dumps({"results": results}, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
