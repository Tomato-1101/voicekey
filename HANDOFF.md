# HANDOFF — voicekey（2026-10-01 更新）

旧版（ベータ配布計画・履歴同期の実装メモ、537 行）は git 履歴 `c0819b6` の HANDOFF.md を参照。
履歴同期の仕様の正本は `docs/HISTORY_SYNC.md`。

## 恒久要件
- 録音部に AVAudioEngine を戻さない。待機中にエンジン／AU を作り直さない。HAL をループで叩かない（再試行は必ず上限付き）。
- 音声入力の経路に待ち時間を足さない。ダブルタップで録音を作り直さない（CLAUDE.md 参照）。送り先は停止前に外さない。
- テスト目的の課金 API 呼び出し・鍵発行はしない。モデル推奨は鍵の有無で絞らず全モデルから用途別に出す。
- 両 OS に存在する変更は Mac / Windows 同時実装。README・OVERVIEW・CHANGELOG はコードと同じコミットで更新。
- 文字起こしエンジン（スロットの backend）の切替は本人の判断。Claude は変えない（10-01 時点は右⌥・右⌘とも apple_local）。

## Soniox のキーと接続方式（12-10 更新）
- 目的: Soniox が 12-09 から 403 で使えない件の後始末。
- 現状: 直った（12-10 01:15）。原因は中央 Keychain の `SONIOX_API_KEY` が、12-03 に unimate の Worker 用に作った鍵
  （コンソール上の名前「unimate service (Cloudflare Worker)」・権限は async・Files・Model listing だけ）に入れ替わっていたこと。
  本人の指示で Claude がコンソールでこの鍵に「Speech-to-text, real-time」を足し、音声を送らない WebSocket 接続で 403 が消えたのを確認した。
  voicekey と unimate の Worker は同じ鍵を使っている（分けるなら voicekey 用の鍵を別に発行して中央 Keychain に入れ直す。本人の判断待ち）。
- 次にやること: Soniox は WebSocket の開始メッセージに `api_key` を入れる方式を **2027-01-15 に止める**
  （公式: docs/authentication/migrate-websocket-authentication）。voicekey は 3 か所ともこの古い方式
  （`SonioxLiveTranscriber.swift`・`Caption/Soniox/SonioxCaptionStream.swift`・`src/core/streaming_transcriber.py`）。
  期限までに `Authorization: Bearer` ヘッダーで送る方式へ移す。

## 押下→録音開始の短縮（Neon 実装・12-08 更新）
- 目的: 本人が「Neon に最適化させる」を試したい。対象はキー押下→録音開始。実装は Gemini 4 Neon、Claude は見張り（本人指示）。
- 現状: 57dec0a・45a0353 で main に push、`.claude/worktrees/neon-latency/macos/dist` を組み立てて起動中（それまで動いていた voice-input-screenshot-f10edc の dist から入れ替え）。検証モードの中央値 83ms → 80ms。テスト 765 件通過。未リリース（CHANGELOG の Unreleased 2026-12-08）。
- 次にやること: 本人の実使用ログで `[録音] 押下→IO開始` が縮んだか・押してすぐ離した時に音声が捨てられないかを見る。次のリリースに含める。

## STT エンジン入れ替え・API 料金表示（10-02 06:45 更新）
- 目的: 本人決定（10-01）の追加・削除を Mac に実装（Windows は開発停止中）。本人は主に日本語（混在は重視しない）。
- 現状: 3f207c9 で push・dist 入替済み。追加＝Soniox stt-rt-v5（ライブ・新規の既定）／gpt-transcribe／MAI-Transcribe-2／scribe_v2。
  疎通済み: gpt-transcribe 1.7〜1.8s／scribe_v2 0.6〜1.0s。Soniox は 733d7f4 で接続先をキーから自動判定（/v1/models を jp・us 並列、
  200 の方。キー指紋ごとに UserDefaults へ記憶）。
- Soniox JP（10-02）: 本人が JP プロジェクトのキーに差し替え済み（jp=200 / us=401）。承認済み 3 回で離鍵→確定 120〜128ms・誤りゼロ
  （米国窓口の 280〜300ms から短縮）。初回判定 554ms、2 回目以降はキャッシュ命中 0ms。
- 診断ログ（056bb13）: 1 回の入力ごとに `[計測]` 1 行（離鍵→確定→整形→翻訳→貼付の ms・経路・結果）、ほか [ホットキー][録音][デバイス]
  [貼付][整形][HUD][アイコン][ウィンドウ][設定][環境] を ~/Library/Logs/voicekey/ に出す（発話本文・キーは出さない）。
- 不具合 3 件（離鍵取りこぼし・貼付失敗の結果消失・API エラー本文の通知混入）は ae34aa7＋3a5f9b9 で修正済み。
- API 料金表示（8f079cb＋89bb0d3）: ホームに今日/今月/累計・内訳・30 日推移、メニューに今日の API 代。単価表は ApiPricing.swift（出典付き）。
  Groq の llama-3.1-8b-instant / llama-3.3-70b は公式が「Enterprise・Contact Sales」表記で単価未確認（整形・字幕の既定なので常に「未確認を含む」）。
  GroqTranslator のストリーミング usage は実応答で未確認（来なければ記録されないだけ）。
  bf953a4: ドルのみ（円は出さない・本人指示）＋「定価／実際に払った分」切替（有料＝OpenAI・Soniox・Azure、ApiPricing.paidProviders）＋
  10/2 以前の推定取り込み（ログの文字起こし要求行／ログの無い 7/3〜9/17 は stats.json を Groq と仮定）を本番反映済み。backfillVersion=1。
  5907d38: Google（Gemini）も有料側へ（本人「Google Cloud は Google 系モデルにお金がかかっている」）。有料＝OpenAI・Soniox・Azure・Google。
- 課金先の一本化は本人が不要と判断（10-02）。新モデル MAI-Transcribe-2-Streaming（$0.54/時・日本語可・リージョンは北米/欧州/印のみ）は未実装。
- 0341af3: `swift test` が本番ログへ書いていた（gen=- の Soniox 401・HUD 無効行の正体）のを一時ディレクトリへ分離。
  Soniox JP の実使用（10-02, n=70）は離鍵→確定 180〜300ms・STT 76〜194ms。発話が長いほど伸びる（120ms は短文 3 回の値）。
- 次にやること: ActionLog の `[計測]`／「Soniox 再送」の実測で再送待ち上限 15s を詰める。
  Azure（MAI）は本人が後で作る（10-02「作らないのではなく後で」）。作ったらサブスク→southeastasia に Speech→ENDPOINT/KEY 登録→MAI 3 回（承認済み）。

## 録音部の既知問題（10-01 15:10 更新）
- 目的: 重さ・ハング（7498144/91ded40）と末尾欠け（1ea7e59）は完了済み。残りの既知問題だけを置く。
- 範囲外: `LocalSpeechTranscriber.attach` が unlock 後に退避チャンクを feed（順序入替の可能性）／
  abortStalledRecordStart 後にキューが復帰すると誰も stop しない録音が残りうる。
- Bluetooth 入力（AirPods 等）で押下ごとに「再構成します」が出ないか実機確認（本人）。MicAutoDetector はまだ AVAudioEngine（低優先）。

## 設定画面の作り直し・画面記憶（10-01 21:00 更新）
- 目的: 本人指示「最小化して戻したら同じ画面のまま」「設定が押しにくいのでデザインし直して」。
- 現状: 68d4673 で push。サイドバーは見出し付きの常時一覧、grouped Form・行全体トグル・大きめの操作部品、最後の画面と窓の位置を復元。
  見た目確認は `dist/voicekey.app/Contents/MacOS/voicekey --ui-snapshot <dir> --appearance light|dark`（`[VERDICT] status=ok files=18`）。
- 次にやること: 本人の使用感待ち。参考収集（Superwhisper・MacWhisper・Wispr Flow 等）から残る改善候補は、ホットキーのチップ化・
  エンジン＋モデルの検索付き 1 リスト化・辞書の常時入力欄。ライトのスナップショットで一部 SF Symbol が薄いのは作り直し前からある画面外描画の癖。

## GitHub 配布・自動アップデート（10-02 06:30 更新）
- 現状: v2.2.0（build 23）を本体リポの GitHub Releases で公開（Latest・zip と appcast の 2 点）。DMG は本人指示で廃止。
  入口は `brew install --cask tomato-1101/tap/voicekey`（`~/Project/homebrew-tap`、0ede8c3 で 2.2.0）と `install.sh` だけ（両方 2.2.0 で導入確認済み）。
  サイトの「はじめかた」は brew / curl の 1 行＋コピー＋GitHub 導線（c194d82・本番反映済み）。
- 更新: 6 時間おきに確認→裏 DL→メニュー先頭・ホーム・設定の「vX に更新して再起動」で確認なしに入れ替え、押さなくても終了時。録音中は待つ。
  Sparkle 実 e2e（裏 DL・DL 中に押す・録音中待ち・自前再起動の肩代わり）は scratchpad で通過。2.1.0 の人は旧ピルから 1 回だけ従来手順。
- 次の版: `cd macos && ./scripts/build_release.sh --version X.Y.Z` → Info.plist・CHANGELOG・README 表をコミット → 表示される `gh release create`
  → 表示される version / sha256 で tap を更新 → 常用版は `./scripts/build_app.sh` で作り直す（build_release が dist を配布版で上書きするため）。
- 旧配布リポ voicekey-releases は 10-02 に GitHub・ローカルとも削除済み（保険は `_archive/voicekey-releases-2026-10-02.bundle`）。
  残り: Windows 側の voicekey-releases 参照（src/utils/updater.py・build_windows_dist.ps1・windows-build.yml）は開発停止中のため未修正。

## ロゴ・配色の刷新「17 LEGEND」（10-01 19:15 更新）
- 目的: 確定ロゴ 17 LEGEND（ライト=Bone／ダーク=Carbon を外観で自動切替）と配色（灯り #FF5A1F）を全面採用。原本・生成手順は design/brand/。
- 現状: Mac は a6980d9 で push 済み（アイコン・メニューバー・HUD・字幕ガラス・設定 UI）。Windows は停止中のため icon.ico だけ差替。
  GitHub: 本リポ PUBLIC・About/README/プロフィールから https://voicekey.vercel.app へ導線・ソーシャルプレビュー（本リポ＋releases）設定済み。
  サイトは 81937ed を本番反映済み（voicekey.vercel.app）。**voicekey.app は他社ドメイン**（一度誤ってリンクし、10-01 に全部差し戻した）。
  Vercel の環境変数は Production のみ＝preview は 500 になる。確認は `vercel deploy --prod --skip-domain` → 確認 → `vercel promote`。
- 次にやること: 任意で DMG 副題色を #7F796F に。promo/PROMPT.md は所在不明（本人に確認）。

## サイト LP の全面刷新（10-11 更新）
- 目的: 実績づくり用に voicekey-site の LP をデザインし直す（英語 `/` 既定・日本語 `/ja`）。
- 現状: voicekey-site a0e1eca を push・`vercel deploy --prod` 済み。本番の / ・/ja 200、/login 200、/admin 401、appcast 307 を確認。
  中身は app/components/landing/（文言は copy.ts だけ・見た目は landing.css）。詳細は voicekey-site/CLAUDE.md。
  遅延の表記は実測（ストリーミング時 0.1〜0.3 秒）に合わせた。製品の挙動・数値が変わったら copy.ts の en/ja も直す。
- 英語用の OG 画像は済（11-23・voicekey-site fdb3f70 を本番反映）。/ は app/opengraph-image.png（英語）、/ja は app/ja/opengraph-image.png（日本語）。
  元は design/brand/svg/og-light-en.svg（gen_og_en.py が og-light.svg のタグラインだけ差し替える）。
- 次にやること（任意）: html lang は ja 固定のまま（LP 側は要素の lang で上書き）。

## 全機能見直し・v2.3.0（10-12 01:40 更新）
- 目的: Mac 版の全機能を見直して不具合を潰す（字幕は速さ優先・議事録/Meet を分かりやすく・1 回翻訳キー・全エンジンのモデル選択）。
- 現状: v2.3.0 を GitHub Releases（f5c3126）と homebrew-tap（bf50dee）に公開済み。常用アプリも 2.3.0 で再起動済み。
  レビューは Opus 読み取り専用 4 回（Codex は上限のため未使用）。指摘の中・高は全部修正済み。Meet ボットはスイッチに関係なく議事録を必ず保存。
- 未確認（実機・本人のみ）: Soniox の実通話と 30 秒無音切断（課金・約 $0.02、未承認）、Meet の実会議での参加・字幕判定（captionsOn）・通知クリック、
  ボットのタップ `.mutedWhenTapped`、字幕の短い行の結合の見え方。
- 見送った低指摘: 字幕停止に最大 1.5 秒、Soniox の文分割が「Mr.」等でずれる可能性（推測）。

## Windows を Mac に追いつかせる・Meet の画面と要約・2.5.0（11-15 更新）

- 目的: Windows 版（1.8.0）を Mac（2.3.0）と同じ機能・同じ見た目にし、両 OS を 2.4.0 で出す。**見た目だけ Mac と同一、中身は Windows に合う作り**。ライブ字幕は Windows に入れない。計画は `~/.claude/plans/iterative-purring-aho.md`。
- 済み（コミット済み）: Windows のログイン層除去（d2d21ef）／HUD を Mac と同じ見た目に＋`ui/theme.py`・`ui/components.py`（05d97de）／Mac の Meet 画面表示・要約・ゲスト参加（01a5e4e。**常用アプリには未反映**＝`build_app.sh` 未実行）。
- 済み（0c155e1・push 済み）: Windows のエンジン 6 種と設定移行（`core/engines.py`）・整え方 4 種・送り直し／ロゴを Mac と同じ画像に（`ui/brand.py`）／料金の計算と記録（`core/api_pricing.py`・`api_usage.py`。**画面・app.py への配線は未了**）／更新先＝本リポ Releases／窓の骨格（`ui/shell.py`）。全テスト 574 件 OK。
- 済み（063a61b）: トレイを Mac と同じ並び・文言に。GitHub のテストは Windows ランナーも通過（996cde9 時点）。
- 済み（11-12 コミット）: 設定ページを `ui/pages/*.py`（1 ページ 1 ファイル・`PageContext` で即時反映）に作り直し、全ページ・ダッシュボード（アプリ別使用状況まで）を Mac の実画面と突き合わせ済み。`app.py` の配線（料金・翻訳キー・再貼り付け・`[計測]`・アプリ別）、Meet ボット Windows 版（`src/meetbot/`）と議事録・会議ページ、トレイの Meet／翻訳の項目。全テスト 797 件 OK。
- 済み（11-12）: 画面の試し描き `scripts/dev/preview_ui.py` と CI の PNG（9dc8b23）／Windows 録音経路のレビュー 10 件を修正（97cbfdb・829 件 OK）／版を 2.4.0 に・ドキュメントの「Windows 停止」を解除。
- 済み（11-12）: Release v2.4.0 公開（Mac zip＋appcast・Windows exe＋.sig）・homebrew-tap 更新・常用 Mac アプリを 2.4.0 で再起動。
- 済み（11-13・8f8873c/6b80743）: 本人の Windows 実機報告 2 件を修正し 2.4.1 に。音量下げ＝新しい pycaw の `GetSpeakers()` が `.Activate` を持たず黙って失敗していた（`.EndpointVolume` を優先）。左端の履歴パネル＝アクリルと半透明の描画をやめ Mac と同じ見た目で作り直し（CI の実画面撮影では表示 OK。実機で中身が出なかった真因は未確定）。
- 済み（11-15・685cc19/d8880eb）: 本人「Windows のフォントがダサい・ネイティブに」で、Windows の見た目を Windows 11 の「設定」アプリに合わせ 2.5.0 に（Segoe UI Variable＋Yu Gothic UI・`theme.px` で Windows の文字段・Fluent の部品・カード・狭い窓で行を縦積み）。一般 › 表示 › アクセント色（オレンジ／Windows の色。Windows のみ）。CI に実画面撮影 `scripts/dev/settings_probe.py`。オンボーディング窓はフォントだけ替え、作りは旧のまま。
- 次: 本人の Windows 実機で 2.5.0 の見た目と、2.4.1 の音量下げ・履歴パネルを確認。ほかホットキー・貼り付け・HUD の位置、実会議でのゲスト参加・要約。
- 未検証: 実会議でのゲスト参加（DOM 文言は推測）・未ログインのゲストに字幕が出るか・Groq 要約の実通信・Windows 実機の見た目（Mica は未採用で単色下地）。
- 注意: テストは偽 keyring で回す（`PYTHON_KEYRING_BACKEND=keyring.backends.null.Keyring`。サービス名が Mac の Keychain と同じ）。`.gitignore` の `src/config/embedded_keys.py` 除外行は消さない。

## Windows の入力速度・Meet 同じアカウント参加・2.5.1／会議開始・自動退出・2.5.2／オープン化・2.5.3（11-19 22:50 更新）

- 2.5.3: ボットが始めた会議はボットが主催者・既定「信頼済み」で、別アカウントの本人が承諾待ちで入れなかった → 入室後に主催者用ボタンで「オープン」にしてから URL を渡す（両 OS）。起動時に残ったボット Chrome を終わらせる。
  Windows 版で実会議を確認（オープン=true・パネル閉・「この通話は誰でも参加できます」表示）。Mac は同じ JS（本文一致を機械比較）＋単体テスト。別アカウントからの実入室は本人確認待ち。

- 2.5.2: Meet ボットが「会議を始める」（`meet.google.com/new`・URL をコピーして開く・要ボットのログイン）と自動退出（他人を見た後に 1 人が 60 秒／誰も来ず 15 分）。
  Windows 版を Mac 上の実会議で確認（開始 6 秒・2 人目が抜けて 61 秒で退出）。Mac 版は同じスクリプト＋単体テストのみ。15 分ルールは実会議未確認。

- 目的: 本人報告「Windows が Soniox でも Mac より遅い」「Meet ボットが両 OS で入れない（本人のアカウントでログイン・本人も在室）」の修正。
- 済み: Meet の原因は同じアカウントだと「今すぐ参加」が出ず「切り替える／その他の参加方法」だけになること。両 OS の参加スクリプトを「その他の参加方法」→「このデバイスでも参加」に（切り替え・コンパニオンは押さない）。実会議で両 OS とも入室を確認。専用アカウントは不要と判断（作るならパスワード・SMS 認証は本人）。
- 済み: Windows の遅延 5 点（確定後の WS 切断を待たない・窓口判定を `soniox_regions.json` に保存・低遅延の入力ストリーム・離鍵時刻を計測へ・見回り停止の確認）。全テスト OK（Python／Swift 608 件）。
- 次: 本人の Windows 実機で `[計測]` の「離鍵→停止」「停止→確定」と Meet 入室を確認。
## 新機能の計画・Windows 再開・設定画面（10-19 更新）
- 計画: `docs/SCREENSHOT_ATTACH_PLAN.md`（スクショ添付・本人「追加する」・着手は話し合い後）、
  `docs/FILE_MENTION_PLAN.md`（@ でファイル差し込み・ベクトル検索は 10-19 本人判断で削除・要否を検討中）、
  `docs/WINDOWS_CATCHUP_PLAN.md`（10-19 着手）。
- 10-19 本人指示: Windows を Mac に追いつかせる（難しい機能は入れる前に聞く）＋設定画面の手直し（`指示.txt`）を今すぐ。新機能はまだ始めない。

## 未合流だった 5 機能の合流・字幕と Meet の文字起こしエンジン選択（11-20 更新）
- 目的: 別ブランチ `claude/elegant-pasteur-gw80nl`（10-19〜11-10）にだけあった機能が 2.4〜2.5 に入っておらず、
  サイドノッチからクリップボード履歴が消えていた。5 機能（Mac の設定画面作り直し・AI 宛て整形省略・クリップボード履歴・記号の自動削除・スクショ添付）を main に戻す。
- 現状: 合流 ccbc70e、Windows（今の main の Windows を土台）に履歴・記号削除・AI 整形省略を移植 e920364、
  Mac のライブ字幕・Meet ボット録音の文字起こしエンジン選択（おすすめ表示付き）7ab4ec9。main へ push 済み。
  swift test 713 件・Python 953 件通過。常用アプリは 7ab4ec9 相当でビルド・再起動済み。
- 未確認: Windows 実機（Win+V に残らない印・パスワード管理アプリの除外）。Apple 以外の字幕/Meet 録音エンジンの実動作（課金のため未実行）。
  スクショ添付の実機確認（範囲選択と Esc・画面収録の許可・ターミナルの ⌃V）。
- 次: Windows のエンジン選択は本人指示で保留（「Windows は一旦放置、合流だけ」）。

## Windows の「更新して再起動」修正・強制リセット削除・2.6.0（11-23 更新）
- 目的: 本人報告「Windows の『更新して再起動』が全然できない」「フリーズ復帰はいらない」。
- 原因: アプリが閉じきる前にインストーラがファイルを置き換えようとして「使用中」でサイレント中止 → 新版も起動しなかった。
  インストーラ 309MB（torch 同梱）でダウンロード中も無反応に見えた。
- 済み: インストーラはミューテックス `voicekey-running` が消えるのを最大 30 秒待つ → 残れば強制で閉じる → 失敗時は旧版を起動し直す。
  進み具合の表示、トレイの「強制リセット」削除（Mac には元から無い）、インストーラ 68.4MB。
  CI `windows-update-e2e.yml` で配布中 v2.5.3 からの更新・自分で終わる・終わらないの 3 通りが成功（新版起動＋15 秒生存）。
- 未確認: 本人の Windows 実機で、アプリのボタンから押した更新（ダウンロード→インストーラ起動→終了→新版起動）。

## 辞書の取り込み・AI に提案・整形の指示 1 本化・認識エンジンへの単語リスト（12-01 更新・2.8.0 でリリース）
- 目的: 本人の 3 案（AI が辞書を入れやすく／整形はプロンプト 1 本で詳しく／履歴を AI に投げて聞き間違いを辞書に提案）。3 案とも採用。
- 済み（両 OS・2.7.0）: 辞書の取り込み・書き出し、「AI に提案をもらう」（依頼文をコピーするだけ。アプリは AI を呼ばない）、
  履歴の `raw`（整形前の認識文。同期には送らない）、整形の指示 1 本化（整え方 4 種は廃止）、Mac の `voicekey://dictionary-import?path=`。
  「貼り付け先が AI のときは整形しない」は本人決定で今のまま（既定 ON）。
- 整形の指示は実際の Groq で 5 通り・計約 80 回試して決めた（11-29。本人「Groq はお金がかからないから自由に試していい」）。採った形:
  文末に必ず「。」／読点だけで長い文は用件の切れ目で 2〜3 文に分ける（見本つき）／「1つ目は…」と数えて並べたときだけ番号付き／
  文を分けても丁寧さと言い方を変えない・「まず／それから／あと」を残す。良好だったもの: 長い依頼文（本人の実発話 548 文字を含む）・敬語・英語・
  製品名と数字・質問に答えない・指示のふりをした文に従わない。
  残っている弱点: 「まず…それから…最後に」と続けて話した手順は箇条書きにならない（句点は付く）／「聞いてない」（効いてない）のような誤変換は直らない（辞書の役目）／
  指示のふりをした文は文末の「。」が付かない回がある／くだけた文で「あと、」が 2 回中 1 回落ちた。
- 続けて話すと原文のまま貼られていた原因（HTTP 429）が分かり、直した: Groq の無料枠は出力を「この 1 分に使った分＋頼んだ上限」で毎分 1000 まで数える
  （エラー文「Limit 1000, Used 169, Requested 911」）。上限の式を「文字数×3＋512」→「文字数＋余裕（qwen は 128・ほかは 512）」に下げた。
  直したあとの実測: 133 文字を間を空けずに 10 回 → 7 回目まで通り、8 回目から入力側の枠（毎分 7000。1 回 921 トークン）で 429。
  ＝ 無料枠では 1 分に 7 回までが上限（指示を長くするとさらに減る。書き換えるときは長さに注意）。429・失敗のときは原文のまま貼られ、画面には何も出ない（ログだけ）。
- 本人の利用ログで分かったこと（11-29）: 11 月の貼り付け 618 回で整形が走ったのは 0 回。613 回は整形スイッチが OFF（録音キー 1 は
  11-29 19:38 に ON になるまで OFF。誰の操作かは未確認）、5 回は「AI 宛て」で省略。貼り付け先は Claude デスクトップ 518 回（84%）・Warp 35・
  Chrome 31・Codex 23・LINE 8 ほか。＝ スイッチを ON にしても「貼り付け先が AI のときは整形しない」が ON のままだと、本人の入力の大半は整形されない
  （どちらのスイッチも本人が決める。Claude は切り替えない）。
- 配布前のレビュー（11-30。Codex は利用上限で使えず Gemini に依頼）で直したもの: Mac の取り込みが行数の 2 乗の時間（表引きに）／
  ファイルは上限＋1 バイトまでしか読まない・URL で指されたファイルはメインスレッドの外で読む／両 OS の読み方の食い違い
  （`- 1. A → B`・先頭の `|` が無い罫線・4 個以上のフェンス・貼り付けの BOM・囲みを外した後の空白）／既存行との照合は両 OS とも文字どおり。
  採らなかったもの: 辞書に同じ変換元が重なっているときの扱い（上の行と突き合わせるまま。テストで固定）／gpt-oss の考える過程が余裕 512 を超える懸念
  （短い入力は旧式でも同じ大きさ。切れたら原文で続行）／「タイ語などは出力が文字数＋128 を超える」という指摘（実測で否定。整形は 1 文字 0.20〜0.60 トークン、
  翻訳は入力 1 文字あたり最大 0.92〔中国語 → スペイン語〕）。
- 11-30 に見つけて直した: 指示が日本語で書いてあるため、タイ語・ヒンディー語・ベトナム語で話した文が整形で日本語に訳されていた。
  「話した言語のまま出力する…日本語に訳さない」の 1 行を入れた（3 か所とも一字一句同じ）。日本語・英語の見本 9 本は変わらず。
  ひらがなで書いた金額（「じゅうにまんえん」）は 17 回中 1 回「1200万円」と読み違えた（足した 1 行の有無で差は見えない。実際の認識結果は数字で来るので起きにくい）。
- 配布（11-30）: Release v2.7.0 公開（db01afe。Mac zip＋appcast・Windows exe＋.sig の 4 点・Latest）、homebrew-tap 更新（3d29905）、常用 Mac アプリを 2.7.0（build 31）で再起動済み。
- 未確認: 実際の録音での使い心地（本人が試す）。Windows の実機での更新。
- 12-01 追加（2.8.0 でリリース）: 辞書の変換先を認識エンジンへ単語リストとして渡すスイッチ（設定 › 辞書。**既定オフ。オンにするのは本人**。
  Soniox と OpenAI は渡した言葉の分だけ料金が増えるため）。Soniox=`context.terms`／OpenAI（gpt-transcribe）=`keywords[]`／Groq=`prompt` の後ろ。
  ほかのエンジンは対象外（ElevenLabs の `keyterms` は 20% の追加料金）。Groq の prompt は 896 バイトを 1 バイト超えると HTTP 400 で認識ごと失敗する（実測）ので、
  入る分だけ足し、プロンプトだけで超えるときは切る。Groq の実測: グロック→Groq・キャディ→Caddy は直る、ボイスキー・ソニオックスは直らない。待ち時間の差は無い。
  未確認: Soniox と OpenAI の実通信（課金になるので送っていない。送る形は公式文書どおりにテストで固定）。本人の辞書は 12-01 時点で空。
- 配布（12-01）: Release v2.8.0 公開（5ed101e。Mac zip＋appcast・Windows exe＋.sig の 4 点・Latest）、homebrew-tap 更新（2fc1ed2）、常用 Mac アプリを 2.8.0（build 32）で再起動済み。
- 次にやること: なし（本人が辞書に言葉を入れてスイッチをオンにし、実際の録音で試す）。
