# ⚡ Google Cloud v4 超堅牢・自己修復・並列対応 Minecraft サーバー（Java ＋ 統合版 ＋ Switch 24h 自動起動）

Google Cloud の **\$300 無料クレジット（90日間・自動請求なし・同時上限 8 vCPU）** の枠内で、**2026年12月時点で最高性能のハードウェア（AMD EPYC Turin Zen 5 / `c4d-standard-8`）** に加えて、**10 項目自律自己修復・15 分無操作自動停止・最大 4 サーバー並列稼働・総合 Web 管理サイト・Switch フレンド 20 秒自動招待＆停止中 Wake-on-Join** まで全部入りで構築するプロジェクトです。

---

## 🔥 v4 超アップグレードの全機能

1. **🛡️ 10 項目自律自己修復エンジン（`mc-healer.timer` 毎分監視）**
   - プロセス墜落・ゾンビ tmux 検知＆孤立 `session.lock` 自動除去＋再起動
   - `server.jar` / Geyser / Floodgate / MCXboxBroadcast の **ZIP CRC 完全性検証** → 破損時は `.good` / `.prev` から自動ロールバック、なければチェックサム検証付き再取得（Purpur → Paper 自動フォールバック）
   - オプションプラグイン（Chunky / ViaVersion）によるクラッシュループを自動特定し `plugins/.quarantine/` へ **自動隔離**
   - **JVM ハング（フリーズ）検知**：プロセス生存中でも SLP 無応答が 3 回連続（3 分）したらスレッドログを退避して強制復旧
   - 破損 YAML / `eula.txt` の `.bak` 自動復元、GCE 外部 IP 変化時の Geyser `advertise-addresses` 自動再同期
   - `MCXboxBroadcast` セッション断のレート制限付き自動再接続
   - ポート競合の孤立 Java 自動解放 / ディスク使用率 85% 超過時の古いログ＆余剰バックアップ自動整理 / カーネル OOM Kill 検知時の JVM ヒープ自動 15% ステップダウン
   - 健全稼働 3 分でゴールデンスナップショット自動保存＋クラッシュループ保護ブレーカー
2. **⏱️ 15 分無操作・無人での鉄壁自動停止（クレジット防衛）**
   - 全並列スロット横断で **15 分以上プレイヤー 0 人＆無操作**（サーバープロセスが停止・クラッシュ中でも確実にカウント！）が続いたら、全ワールドを `save-all flush` 保存して **VM 電源を自動 OFF**（CPU/RAM 課金完全ストップ）。
   - Chunky 事前生成中や Web 管理画面での操作中は稼働扱いとして自動延長。
3. **🌐 24 時間常駐・ブックマーク可能 HTTPS 管理サイト（`bash mc-gce.sh setup-portal`）＆ SSH トンネル管理（`bash mc-gce.sh web`）**
   - **24 時間消えない永続 HTTPS ポータル（`mc-wake` 常時無料枠 `e2-micro` 上）**：Cloud Shell を閉じても、東京サーバーが 15 分無人停止でスリープ中でも、スマホ・PC のブックマークから 24 時間アクセス可能。自動 SSL（Caddy 2）＋ 256-bit トークン ＋ 30 日 HttpOnly/Secure Cookie ＋ 総当たり 429 ロックアウト ＋ `noindex` 保護。
   - **東京停止中もフル監視＆1タップ起動**：停止中でも高精度課金（停止中ディスク＋Wake IP 自動加算）・残高・Switch 24h Bot 状態＆Xbox 認証コードを確認でき、1 タップで東京 Zen 5 サーバーを起動！
   - **東京稼働中は 8 タブ総合管理パネル（`/panel/`）をプライベート VPC 経由で透過接続**：リアルタイム CPU/RAM/Hyperdisk/SLP 監視、高精度料金＆\$300 クレジット監視・GCP 公式額 \$0.00 校正、並列サーバー管理（最大 4 台）、ライブコンソール、10 項目自己修復、設定エディタ、Switch 認証、バックアップ・プラグイン管理。
4. **🖥️ 並列マルチサーバー＆マルチ VM 対応**
   - **1 台の VM で最大 4 サーバー同時並列稼働**：`main`（Java `25565` / Bedrock `19132`）＋追加 3 スロット（`25566〜25568` / `19133〜19135`）。物理 RAM の 75% を超えない自動メモリ保護付き。
   - **複数 VM の同時管理**：`bash deploy.sh --name mc-2 --machine-type c4d-standard-2` のように 1 アカウント内で複数 VM も管理可能（`bash mc-gce.sh vms` で稼働 vCPU 合計 `/ 8 vCPU` を常時確認、`bash mc-gce.sh --vm mc-2 start` で個別操作）。
5. **🎮 Switch / Switch 2 フレンド 20 秒自動招待 ＆ 24 時間 Wake-on-Join**
   - `bash mc-gce.sh setup-switch`：`MCXboxBroadcast` の `friend-sync.update-interval: 20` / `auto-friend: true` / `initial-invite: true` / `expiry.enabled: false` を自動構成し、**フレンド追加後 20 秒以内に自動承認＆ワールド招待**！
   - `bash mc-gce.sh setup-wake`：Google Cloud 常時無料枠 `e2-micro`（`us-west1`）に 24 時間常駐ゲートウェイ `mc-wake` を構築。**東京メイン VM 停止中でも Switch のフレンド欄に「🟢 プレイ中（参加で自動起動！）」を表示し、誰かが入ろうとした瞬間だけ東京 Zen 5 VM を自動起動**します（ゲーム中の UDP 通信は Switch ↔ 東京 VM 直接通信のためラグなし）。
6. **⚡ v4.7 ULTRA 6 層限界高速化エンジン（`mc-turbo` / `bash mc-gce.sh turbo`）**
   - **Layer 1 カーネル / NVMe / ネットワーク**：`noatime,nodiratime`、NVMe `scheduler=none` / `rq_affinity=2` / `nr_requests=1024`、TCP BBR ＋ **64 MB UDP/TCP ソケットバッファ**、`busy_poll=50`、NIC RPS 全コア分散、`Nice=-15` / `OOMScoreAdjust=-900`。
   - **Layer 2 DDR5 PageCache 並列先読み**：サーバー JAR・ライブラリ・アクティブワールド `.mca` を Linux の DDR5 RAM ページキャッシュへ非同期プリロード（データ消失リスクゼロで RAM 速度読込）。
   - **Layer 3 Java 25 ULTRA JVM**：**JEP 519 Compact Object Headers (`-XX:+UseCompactObjectHeaders`)** ＋ 適応型 Generational ZGC ＋ AVX-512 SIMD Vector API ＋ NUMA ＋ SegmentedCodeCache 512MB ＋ `ExecStartPre` 単一起動化（起動時の二重再起動・同期バックアップ・AlwaysPreTouch 遅延を完全排除）。
   - **Layer 4 LZ4 リージョン圧縮**：`region-file-compression=lz4` ＋ `sync-chunk-writes=false` ＋ `network-compression-threshold=512`。
   - **Layer 5 Paper / Spigot / Geyser 全コア解放**：`worker-threads=6` / `io-threads=4` / `chunk-send-rate=300/s` / `region-file-cache-size=1024` / Spigot `netty-threads=8` / Geyser `compression-level=1`。
   - **Layer 6 Pufferfish / World 最適化**：`enable-async-mob-spawning` / DAB 動的 AI / `ALTERNATE_CURRENT` レッドストーン / 高速ホッパー (`disable-move-event`)。

---

## 🚀 クイックスタート（Google Cloud Shell）

### 新規構築
```bash
git clone https://github.com/sc8z35a-collab/minecraft-gce.git && cd minecraft-gce && bash deploy.sh
```

### 最強 90 日運用（15 分自動停止＋disk-eco＋24h Wake-on-Join＋24h 永続 HTTPS サイト）へ一発切り替え
```bash
cd ~/minecraft-gce && git pull && bash mc-gce.sh setup-ultimate
```

### 既存の `mc-wake` に 24 時間常駐 HTTPS サイトだけを追加・更新
```bash
cd ~/minecraft-gce && git pull && bash mc-gce.sh setup-portal
```

---

## 🛠️ 主要コマンド一覧

| コマンド | 内容 |
| --- | --- |
| `bash mc-gce.sh setup-ultimate` | **★ 最強 90 日構成を一発構築**（v4.7 ULTRA ＋ 15 分無人停止 ＋ `disk-eco` ＋ 4 vCPU ＋ 24h Wake-on-Join ＋ **24h 永続 HTTPS サイト**） |
| `bash mc-gce.sh setup-portal` | **★ 24 時間常駐・ブックマーク可能 HTTPS 管理サイトを構築**（`--url` / `--status` / `--domain` / `--rotate-token` / `--destroy`） |
| `bash mc-gce.sh portal` | 24 時間常駐サイトの永続 URL とワンタップログインリンクを即座に表示 |
| `bash mc-gce.sh web` | 総合 Web 管理サイトを Cloud Shell SSH トンネルで開く（8 タブ / ポート 8080） |
| `bash mc-gce.sh turbo [--pregen 1500]` | **6 層 ULTRA 限界高速化**（カーネル・NVMe・DDR5 先読み・診断＋任意の Chunky 事前生成） |
| `bash mc-gce.sh disk-eco` / `disk-boost` | Hyperdisk を無停止で無料ベースライン（3000 IOPS / 140 MB/s・90 日で約 \$168 節約）⇔ 高負荷モード切替 |
| `bash mc-gce.sh start` / `stop` | VM の起動 / 全ワールド安全保存して停止 |
| `bash mc-gce.sh status` | CPU・RAM・空き容量・無人自動停止残り・Switch 配信・全並列スロットを一括表示 |
| `bash mc-gce.sh heal` | **10 項目自己修復エンジンを即時実行**（`--report` で診断レポート JSON 表示） |
| `bash mc-gce.sh servers list` | 並列サーバー一覧（`servers create sub2 --memory-gb 6` で最大 4 台まで追加） |
| `bash mc-gce.sh setup-switch` | **Switch / Switch 2 フレンド自動招待（20 秒）** を導入＆認証（`--status` / `--reauth` / `--disable`） |
| `bash mc-gce.sh setup-wake` | **停止中でもフレンド欄常駐＆参加で自動起動** する 24h Wake ゲートウェイ構築（`--resize-4vcpu` / `--status` / `--destroy`） |
| `bash mc-gce.sh static-ip on` | GCE 固定外部 IP を有効化（稼働中は無停止昇格 / `off` で解放） |
| `bash mc-gce.sh vms` | 1 アカウント内の全 VM と稼働 vCPU 合計（/ 8 vCPU 無料上限）を確認 |
| `bash mc-gce.sh bench` / `pregen 1500` | 実機 CPU / AVX-512 / ULTRA 6 層 / Spark TPS 診断 / Chunky チャンク事前生成 |
| `bash mc-gce.sh download-world` | ワールドバックアップを手元へダウンロード（90 日満了前の退避に最適） |
| `bash mc-gce.sh destroy` | VM・ディスク・ファイアウォール・固定 IP を完全削除（課金 0 円） |

---

## 💰 \$300 クレジット消費と 8 vCPU 上限の目安

- **1 台の `c4d-standard-8`（8 vCPU / 31 GiB）で最大 4 サーバー並列稼働**：稼働中 **約 \$0.54/時間（約 80 円）**。15 分無操作で自動電源 OFF のため、毎日 1 時間 × 90 日でも **約 \$49**（\$300 の約 16%）。
- **24 時間 Wake-on-Join 併用（`c4d-standard-4` 4 vCPU ＋ `e2-micro` 2 vCPU ＝ 合計 6 vCPU ≤ 8 vCPU）**：東京機は同じ AMD Zen 5 **4.1 GHz** のまま時給半額（約 \$0.29/時間）＋ `e2-micro` は常時無料枠（IPv4 分 約 \$3.65/月のみクレジット消化）。
- **有効期限**：登録から **90 日経過** または **\$300 使い切り** の早い方で終了。手動アップグレードしない限り **自動請求は一切ありません**。
