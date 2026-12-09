# ⚡ Google Cloud 2026最強 Minecraft サーバー（Java基盤 ＋ 統合版クロスプレイ完全対応）

Google Cloud の **\$300 無料クレジット（90日間・自動請求なし・同時上限 8 vCPU）** の枠内で、**2026年12月時点で最もマインクラフトに適した最高性能ハードウェア＆フルチューニング環境**を **東京リージョン（`asia-northeast1`）** へワンコマンド構築するリポジトリです。

---

## 🏆 なぜ `c4d-standard-8`（AMD 第5世代 EPYC Turin / Zen 5）が 2026年12月の絶対王者なのか？

マインクラフトサーバー（Java版基盤）は GPU を使わず、**CPU のシングルスレッド性能（最新 IPC × 持続ブーストクロック × L3 キャッシュ効率）** がそのまま TPS / MSPT に直結します。無料トライアル上限の **8 vCPU** 以内で比較すると以下の結論になります。

| 順位 | マシンタイプ | CPU アーキテクチャ | 周波数 / 特性 | RAM / Disk | 東京料金目安 |
| --- | --- | --- | --- | --- | --- |
| **🥇 1位 (第1優先)** | **`c4d-standard-8`** | **AMD 第5世代 EPYC Turin (Zen 5)** | **最大 4.1 GHz・周波数制限なし** / 巨大 L3 キャッシュ＆分岐予測強化（Google 公式 2026 ベンチマークで x86 シングル最上位） | **31 GiB DDR5** / Hyperdisk Balanced (**10,000 IOPS**) | 約 \$0.49/時（約 73 円） |
| **🥈 2位 (自動切替)** | **`c4-standard-8`** (`--min-cpu-platform="Intel Granite Rapids"`) | **Intel Xeon 6 (Granite Rapids)** | **全コア 3.9 GHz / 最大 4.2 GHz**（※通常の C4 は旧 Emerald Rapids 3.1 GHz が混在するため Granite Rapids を明示指定） | **30 GiB DDR5** / Hyperdisk Balanced (**10,000 IOPS**) | 約 \$0.51/時（約 76 円） |
| **🥉 3位以下** | `c4-standard-8` → `c3d-standard-8` (Zen 4 3.7 GHz) → `c3-standard-8` → `c2-standard-8` → `n2-standard-8` | 自動フォールバック | ゾーン在庫や無料トライアルのクォータに応じて最強順で自動確保 | 30〜32 GiB | — |

> **※ `c4a-standard-8`（Google Axion ARM）ではなく `c4d-standard-8` を選んだ理由**
> `c4a` は 8 物理コア（SMT なし）でマルチスレッド対ドル比は優秀ですが、マインクラフトのボトルネックとなる 1 スレッドあたりのクロック・IPC では **4.1 GHz 常時無制限ブーストの AMD Zen 5 (`c4d`)** が圧倒します。

`deploy.sh` は **東京リージョン全ゾーン（`asia-northeast1-b` → `c` → `a`）を横断探索**し、あなたのアカウントで確保できる最強マシンを 100% 自動で選び抜きます。

---

## 🔥 プログラム＆OS・JVM「本気」のフルチューニング内容

1. **サーバーコア：`Purpur`（デフォルト）＋ `PaperMC Fill v3` 自動フォールバック**
   - Paper 26.3 の最新非同期チャンク（Moonrise）＋内蔵 Spark プロファイラに加え、**Pufferfish 由来の SIMD（AVX-512 / AVX2）ベクトル最適化・遠距離モブ AI 間引き（DAB）** を搭載した最速コア `Purpur` を MD5 検証付きで自動導入。
   - Purpur 未対応の瞬間や障害時は自動で公式 PaperMC Fill v3（SHA-256 検証付き）へフォールバック。
2. **Java 25 LTS ＋ 極限 JVM チューニング**
   - **`--add-modules=jdk.incubator.vector`**（Zen 5 / Xeon 6 の **AVX-512 SIMD** を Java 25 から直接駆動）
   - **Generational ZGC**（Java 25 正式完成版・GC 停止時間 **`< 1ms`** でエリトラ高速飛行や TNT 大量爆破でも無スパイク）
   - **`-XX:+UseTransparentHugePages`**（OS 側 THP `madvise` と連携し 18 GiB ヒープの TLB キャッシュミスを激減）
   - **ヒープ 18 GiB 自動最適化**（31 GiB DDR5 の残り 13 GiB を Linux ページキャッシュへ配分し、ワールドデータを事実上 RAM キャッシュ化）
   - **`-XX:ConcGCThreads=2`**（GC スレッドがメイン Tick コアを奪わない最適配分）
3. **Hyperdisk Balanced 10,000 IOPS / 500 MB/s ＋ Linux カーネル最適化**
   - NVMe I/O スケジューラ `none` / ルートマウント `noatime` / `systemd Nice=-10`（最優先 CPU スケジューリング）
   - **TCP BBR ＋ TCP Fast Open**（Java 版 `TCP 25565` の低遅延チャンク転送）
   - **統合版 UDP 32MB 大容量ソケットバッファ**（GeyserMC `UDP 19132` のパケットロスを極小化）
4. **統合版クロスプレイ完全最適化（GeyserMC ＋ Floodgate ＋ Chunky ＋ ViaVersion）**
   - **Java アカウント不要**（Floodgate により統合版 Microsoft / Xbox アカウントのまま即参加）
   - 統合版向け神設定を自動適用：攻撃クールダウン表示（`show-cooldown: title`）、**エモートでオフハンド持ち替え**（`emote-offhand-workaround: emotes-and-offhand`）、低遅延圧縮（`compression-level: 4`）
   - **Chunky** 自動導入済み → `bash mc-gce.sh pregen 2000` でスポーン周辺を一気に事前生成し、探索ラグを完全ゼロ化！
5. **バニラ挙動を壊さない本気の YAML 自動パッチ**
   - 描画距離 **`20` チャンク** / シミュレーション距離 `10`
   - `redstone-implementation: ALTERNATE_CURRENT`（レッドストーン演算を最大 20 倍高速化・バニラ互換）
   - `max-auto-save-chunks-per-tick: 8` / `optimize-explosions: true` / `prevent-moving-into-unloaded-chunks: true`
6. **切り忘れ課金防止の 3 重ガード**
   - 起動から **65 分後**（5分前・1分前チャット通知あり）または **全員退出後 15 分**で自動保存＆VM 自体を停止（CPU/RAM 課金ストップ）
   - GCP コンソール停止・Spot 中断時もシャットダウンスクリプトで安全保存

---

## 🚀 1 行で起動（Google Cloud Shell）

1. Google Cloud の \$300 無料クレジット登録を完了し、[Google Cloud Console](https://console.cloud.google.com/) を開きます。
2. 画面右上の **`>_`（Cloud Shell をアクティブにする）** をクリックします。
3. 以下の 1 行を貼り付けて Enter を押すだけです（初回 EULA 確認で `y` を入力）：

```bash
git clone https://github.com/sc8z35a-collab/minecraft-gce.git && cd minecraft-gce && bash deploy.sh
```

> **💡 最初から固定 IP ＆ Switch フレンド配信を有効にして作る場合**
> ```bash
> bash deploy.sh --static-ip --switch-friend
> ```
>
> **💡 プロジェクト未設定と表示された場合**
> ```bash
> gcloud projects list
> gcloud config set project <プロジェクトID>
> bash deploy.sh
> ```

約 2〜4 分で構築・最適化再起動が完了し、接続用 IP アドレスが表示されます！（※新規プロジェクトの初回のみ Step 2 のファイアウォール作成に 1〜3 分かかる場合があります）

---

## 🎮 ゲームからの接続方法

デプロイ完了時に表示される `<外部IP>` を使います（GeyserMC 2.12+ の **NetherNet 外部IP 通知（`advertise-addresses`）は起動ごとに自動同期** されるため、GCE の 1:1 NAT 環境でもタイムアウトなく接続できます）。

- **☕ Java 版（PC）**：マルチプレイ → サーバーを追加 → **`<外部IP>:25565`**
- **📱 統合版（スマホ Android/iOS・Windows 統合版）**：遊ぶ → サーバー → サーバーを追加
  - サーバーアドレス：**`<外部IP>`** / ポート：**`19132`**（※Java アカウント不要！）
- **🎮 Nintendo Switch / Switch 2（2 つの方法に対応・併用も可）**
  - **★ 方法①：フレンド欄から毎回 1 タップ参加（`MCXboxBroadcast`・Switch 2 完全対応・IP 入力ゼロ）**
    ```bash
    bash mc-gce.sh setup-switch
    ```
    画面に出る URL（`https://www.microsoft.com/link`）とコードを使って **専用の無料サブ Microsoft / Xbox アカウント** でログインするだけ。あとは Switch の「ソーシャル（フレンド）」からそのサブアカウントをフレンド追加すれば、毎回「ワールド / フレンド」欄から 1 タップで参加できます（DNS 変更も IP 入力も不要）。
  - **方法②：DNS 設定（BedrockConnect）＋ GCE 固定 IP**
    ```bash
    bash mc-gce.sh static-ip on
    ```
    IP を固定化したうえで、Switch の Wi-Fi DNS を **優先 `104.238.130.180` / 代替 `8.8.8.8`** にして完全再起動 → 特集サーバー（The Hive 等）から `<固定IP>` / ポート `19132` を保存すれば次回以降 IP 打ち直し不要で参加できます。

---

## 🛠️ 日常の管理コマンド（Cloud Shell から実行）

```bash
cd ~/minecraft-gce
```

| コマンド | 内容 |
| --- | --- |
| `bash mc-gce.sh start` | 遊ぶときに起動（2回目以降は 20〜40 秒で起動＆接続 IP 表示） |
| `bash mc-gce.sh stop` | 遊び終わったらワールド保存＆VM 停止（課金ストップ） |
| `bash mc-gce.sh setup-switch` | **Switch / Switch 2 フレンド欄 1 タップ参加（MCXboxBroadcast）を自動導入＆認証**（`--status` / `--reauth` / `--disable` 対応） |
| `bash mc-gce.sh static-ip on` | **GCE 固定外部 IP を有効化（稼働中は無停止昇格）**（`off` で解放 / `status` で確認） |
| `bash mc-gce.sh bench` | **実機 CPU モデル・AVX-512・THP・BBR・Spark TPS を一括診断** |
| `bash mc-gce.sh pregen 2000` | Chunky でスポーン周辺半径 2,000 ブロックを事前生成（探索ラグゼロ化） |
| `bash mc-gce.sh op <名前>` | Java 版プレイヤーへ OP 権限付与 |
| `bash mc-gce.sh op-bedrock <タグ>` | 統合版プレイヤーへ OP 権限付与（`.` を自動補完） |
| `bash mc-gce.sh extend 60` | 自動停止タイマーを 60 分延長（`off` で最大時間制限を解除） |
| `bash mc-gce.sh status` | オンライン人数・実 CPU・Switch 配信状態・残り時間・IP を確認 |
| `bash mc-gce.sh console` | リアルタイムコンソールに接続（`Ctrl+B` → `D` で安全に抜ける） |
| `bash mc-gce.sh update` | Purpur / Geyser / Floodgate / Chunky / ViaVersion / MCXboxBroadcast を一括更新 |
| `bash mc-gce.sh download-world` | ワールドバックアップを手元へダウンロード（90 日満了前の退避に最適） |
| `bash mc-gce.sh destroy` | VM・ディスク・ファイアウォール・固定 IP を完全削除（以降の課金 0 円） |

---

## 💰 \$300 クレジット消費と有効期限の目安

- `c4d-standard-8`（東京オンデマンド）＋ Hyperdisk 40GB (10,000 IOPS)：稼働中 **約 \$0.54/時間（約 80 円）**
  - 毎日 1 時間プレイ × 90 日間 ＝ **約 \$49**（\$300 無料クレジットの **約 16%** で余裕！）
- 停止中の保管コスト：ディスク分で月 約 \$4〜\$6 程度（固定 IP 有効化時は追加で月 約 \$7 程度。いずれも \$300 クレジットから消化され、`bash mc-gce.sh destroy` で完全 0 円）。
- **有効期限と自動課金なし**：無料トライアル登録日から **90 日経過** または **\$300 使い切り** の早い方で終了し、無料トライアルのままなら**自動請求は一切ありません**（終了後は 30 日間の復旧猶予ののちにリソースが削除されるため、終了前に `bash mc-gce.sh download-world` でワールドを退避しておけば安心です）。
