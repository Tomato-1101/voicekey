# OVERVIEW — voicekey 全体地図

プロジェクトが大きくなっても全体像を一目で掴むための「地図」。
**最初にここを読めば、何がどこにあるか・どのドキュメントを見ればいいかが分かる**ようにしてある。
詳細は重複させず、各専門ドキュメント（README / CHANGELOG / HANDOFF / CLAUDE.md）へのリンクで示す。

> ブランチは `personal` 1 本なので、このファイルの内容が唯一の正本。
> 機能・アーキを変えたら同じコミットで該当行を直す（末尾「更新ルール」）。

---

## 1. voicekey とは

ホットキーを押している間だけ音声を録音し、文字起こし結果を**いま使っているアプリのカーソル位置へ自動入力**する常駐型音声入力ツール。
Mac はメニューバー常駐、Windows はタスクトレイ常駐。文字起こしはクラウド API、発話区間検出（VAD）だけローカル実行（Python=Silero ONNX を onnxruntime/CPU、Mac=エネルギー RMS）。

## 2. 構成（プラットフォーム二本立て）

| | Mac 版 | Windows 版 |
|---|---|---|
| 言語/UI | Swift（AppKit メニューバー + SwiftUI 設定画面） | Python（PySide6 / Qt） |
| 置き場所 | `macos/Sources/Voicekey/` | `src/` |
| 設定の保存先 | `UserDefaults`（`ConfigStore`） | `settings.yaml`（`ConfigManager`）+ `QSettings`（フラグ） |
| ビルド | `macos/scripts/build_app.sh` / 配布は `build_release.sh`（personal 版を GitHub Releases へ） | `scripts/build/build_windows_dist.ps1`（PyInstaller → 鍵の混入チェック → Inno Setup。配布は GitHub Actions の `windows-build.yml`） |
| エディション判定 | `EmbeddedKeys.isPersonal` / `isDist`（生成物） | — （エディションの区別なし。キーは Credential Manager → 環境変数の順に読んで直叩き） |

同じ機能でも別コードベース。**UI 文言・表示名・設定項目・機能挙動など両 OS に同等に存在する要素を変えるときは、両方を同じコミットで直す**（OS 固有 API でしか存在しないものだけ片方で完結）。詳細は `CLAUDE.md` / `AGENTS.md`。

## 3. ブランチ運用（personal 一本）

**`personal` ブランチ 1 本だけで運用する。** 旧 `main`（自分用）/ `release`（製品版）/ `voice-agent` は
**2026-08-23 に personal へ統合してアーカイブ済み**（GitHub からも削除。バックアップは
`~/Project/_archive/voicekey-all-branches-2026-08-23.bundle`）。

| 項目 | personal（唯一の版） |
|---|---|
| 文字起こしの選択肢 | **Mac**: Soniox（ライブ・stt-rt-v5）/ OpenAI ライブ / OpenAI（gpt-transcribe）/ Microsoft MAI（MAI-Transcribe-2）/ ElevenLabs（scribe_v2・v1）/ Groq を**実名表示**＋ **ローカル（Apple）オンデバイス**（macOS 26+・キー不要）。新規インストールの既定は macOS 26+ なら両録音キーともローカル（Apple）、それ以前は録音キー 1 = Soniox / 2 = Groq。Deepgram は選択肢から外し、保存済みの Deepgram は Soniox へ自動移行。**Windows** もローカル（Apple）以外は同じ 6 種（`core/engines.py`）。既定は録音キー 1 = Soniox / 2 = Groq。保存済みの Deepgram は Soniox へ自動移行 |
| モデル選択 | あり（フルコントロール）。**Mac** はエンジンとモデルを 1 つのポップアップで選ぶ（提供元の見出しの下にモデル。録音キー・字幕翻訳・翻訳して入力で共通の作り） |
| テキスト整形（Groq） | トグルあり（録音キーごと）。指示（プロンプト）は両 OS とも録音キー共通の 1 本（設定「プロンプト」ページで書き換え可。既定の文は Mac `TextFormatter.defaultPrompt` と Win `DEFAULT_FORMAT_PROMPT` で一字一句同じ（2026-12-11〜 あいさつの行・3 つ以上の項目は見出し＋箇条書き・見本つき。2026-12-16〜 本文は 1 段落・丁寧語の文は仕事の連絡向けの書き言葉に）。整え方 4 種は 2026-11-29 に廃止）。既定はエンジン別（録音後に送るエンジン=ON / 録音しながら送るエンジン・ローカル=OFF）。貼り付け先が AI（Claude・ChatGPT・ターミナル等）なら録音開始時の前面アプリで判定して整形を省く（Mac・Windows 共通・既定 ON・一覧は Mac `Core/AIDestination.swift`）。Windows は画面でモデル/プロンプトを選ばず、整形モデルは `llm_catalog.RECOMMENDED_MODEL` |
| API キー | 利用者が設定 › API キー で入力（アプリ専用 Keychain 項目）。読み順は **アプリ項目 → 環境変数 → 中央 Keychain（service = 変数名 / account = `shared`）**（`Keychain.resolve` の 1 か所）。**ログイン・課金・アクティベーションキーは無し**（サーバー往復ゼロ＝最速） |
| personal 限定機能 | ライブ字幕 / ローカル（Apple）文字起こし / 翻訳して入力（いずれも Mac・macOS 26+） |

共通: **VAD・長文分割・ストリーミング・録音ピルは常時 ON 固定**（設定 UI から撤去済み。Mac は `ConfigStore` で true 固定、Windows は `config_manager._force_always_on` が読込・保存時に矯正）。

製品版（顧客配布・課金）の運用は終了した。2026-10-01 から personal 版そのものを本リポジトリの GitHub Releases で
一般配布している（§6）。サイト（`voicekey-site`）は GitHub への導線とインストールの 1 行だけを持つ。旧配布リポ `voicekey-releases` は廃止。

## 4. 機能一覧（両 OS 対応）

| 機能 | 概要 | Mac | Win |
|---|---|:--:|:--:|
| 初回セットアップガイド | 初回起動時にオンボーディングを自動表示。権限・ログインの後ろに**体験ステップ**（例文を実際に声で入力→成功で褒める）を置いた体験型・**左＝説明／右＝画面イメージの 2 ペインに全面再デザイン**。**Mac**＝本体ウィンドウ内の全画面（ようこそ＋権限3〔1つずつ〕＋ログイン＋動作確認＋**マイクテスト**＋**録音キーテスト**＋体験3＋まとめ・完了でホームへ着地）／**Win**＝ようこそ＋ログイン＋**マイクテスト**＋**録音キーテスト**＋体験3＋まとめ（権限ステップ無し）。両 OS とも機能ツアーは実テストに置換。体験は「スキップ」で任意。既存ユーザーには出さない・完了フラグで再表示抑止（Mac はホームの「セットアップガイド」カード／Win は設定「一般」の「セットアップガイドを開く」から再表示可・メニュー/トレイの再表示口は撤去）（詳細は CHANGELOG） | ✅ | ✅ |
| デュアルホットキー | 2 スロットを独立設定（キー/モード/バックエンド） | ✅ | ✅ |
| hold / toggle モード | 押している間 / トグルで録音 | ✅ | ✅ |
| ハンズフリー録音 | 切替キーで開始・停止（録音中は HUD 表示） | ✅ | ✅ |
| ダブルタップ Enter | ホットキーを素早く 2 回 → 貼り付け後に Enter（送信） | ✅ | ✅ |
| テキスト整形 | 文字起こし後に Groq で整文（§3 参照・トグルで ON/OFF） | ✅ | ✅ |
| ユーザー辞書（確定置換） | 貼り付け直前に from→to を機械置換（設定「辞書」ページで編集・部分一致・ローカル処理＝遅延ゼロ）。テキスト（1 行 1 件 `聞き取られた表記 → 直したい表記`）での取り込み・書き出しと、履歴＋辞書を依頼文にしてコピーする「AI に提案をもらう」付き（アプリからは AI を呼ばない）。Mac は `voicekey://dictionary-import?path=` で取り込み画面を開ける | ✅ | ✅ |
| 辞書の言葉を認識エンジンへ渡す | 辞書の変換先を、文字起こしの前に単語リストとして渡す（Soniox=`context.terms`・OpenAI=`keywords[]`・Groq=`prompt` の後ろ。ほかのエンジンは対象外）。既定オフ（Soniox・OpenAI は料金が増える）。設定「辞書と数字」（Win は「ユーザー辞書」）のスイッチ | ✅ | ✅ |
| 数字変換 v2 | 貼付直前に漢数字→半角（全角半角化・裸数字列・位取り〔千二百三十四→1234〕・助数詞つき単独漢数字〔三時→3時〕）。決定的・純関数・冪等（LLM 不使用）。設定「辞書」の「数字の書き方」で 2 トグル＋保護リスト編集（誤変換を防ぐ語・先頭アンカー照合） | ✅ | ✅ |
| 記号の自動削除 | 貼付直前に「残す記号」以外の記号（！？「」（）… など 14 グループ）を消す。既定で残すのは 、。,. のみ。3.5・1,000・10:30・example.com・don't は保護。訳文・ライブ表示にも適用。設定「辞書と数字」の「記号」で編集（`SymbolFilter` / `symbol_filter.py`） | ✅ | ✅ |
| VAD / 長文分割 / ストリーミング / 録音ピル | 常時 ON 固定（§3） | ✅ | ✅ |
| マイク自動検出 | 入力レベルの分散で使用マイクを推定 | ✅ | ✅ |
| 認識の調査（録音の一時保存） | 既定オフ。オンの間だけ加工前の録音を Mac 内に wav で保存（30 本・7 日まで・外へ送らない）。聞き比べは `benchmark/quiet_voice_compare.sh` | ✅ | — |
| 履歴 | 直近の文字起こし結果を保持（両 OS とも既定 200 件〔設定で 50〜1000〕＋貼付先アプリ・日時のメタデータ、検索付き。Win のアプリ名は Win32 API の実行ファイル名＋FileDescription）。整形・置き換え前の文字起こし（`raw`）も端末内にだけ残す（辞書の提案用・同期には送らない） | ✅ | ✅ |
| ホーム画面 | 統計 3 カード（累計入力／節約できた時間／この期間）＋最近の履歴のダッシュボード。**Mac** は起動・再オープンで開くメインウィンドウのホーム面（アプリ別使用率・マイクテスト・ガイド再表示・サイドバーで同一ウィンドウ設定切替つき。再オープン時は最後の画面を復元）／**Win** は設定ウィンドウ先頭の「ホーム」ページ（アプリ別使用率は履歴のアプリ情報なしのため非対応）。詳細は CHANGELOG | ✅ | ✅ |
| API の利用料金 | ホームに今日/今月/累計の推定料金（USD）・プロバイダー×モデル別内訳・直近 30 日推移（定価／実際に払った分の切替つき）、メニュー（Win はトレイ）に「今日の API 料金」。10/2 以前はログ・統計から推定（`Core/ApiUsageBackfill.swift`）。単価表は `Core/ApiPricing.swift`、日次集計は `Core/ApiUsageStore.swift`（api-usage.json・数量のみ保存） | ✅ | ✅ |
| クリップボード履歴 | コピーした文字と画像（クリップボードに入れたスクショも。100 枚・300MB まで）を記録し、履歴バーの履歴パネルに音声入力の履歴と並べて出す（すべて／音声入力／クリップボードの切替・パスワード管理アプリ等の印付きは記録しない・件数は設定で 50〜1000・既定 ON） | ✅ | ✅ |
| 履歴バー | 画面左端の履歴バー → クリックで検索付き履歴パネル（黒基調・録音中はアクセント点灯・フォーカス非奪取・既定 ON。検索は Mac＝テキスト/アプリ名・Win＝テキスト） | ✅ | ✅ |
| 操作音 / メディアダッキング | 録音開始/停止のブリップ音（同一周波数で合成）・録音中はメディア音量を自動で下げる（既定 ON。Win ダッキングは Core Audio/pycaw・非対応時は無害スキップ） | ✅ | ✅ |
| 最後の入力を再貼り付け | グローバルキー（既定 Mac ⌃⌘V・Win Ctrl+Alt+V）で直前の入力を再貼り付け | ✅ | ✅ |
| 使用実績（統計＋チャート＋レベル） | レベル/経験値・推定節約時間・連続利用日数に加え、今日/今週/累計の入力量と期間切替（週/月/年）の棒グラフを表示（両 OS ともホーム画面・カウントアップ／棒伸びアニメ・集計は貼付後の処理＝遅延ゼロ）。Mac はアプリ別使用状況も集計。実績はこの端末のローカル集計（personal はログイン・アカウント連携なし） | ✅ | ✅ |
| 自動更新 | Mac=Sparkle（本リポジトリの GitHub Releases の appcast。`build_release.sh` 製の配布版＝`EmbeddedKeys.isRelease` だけ。自前ビルドは更新しない）/ Win=本リポジトリの GitHub Releases の Latest（`voicekey-{version}-windows-setup.exe` と署名 `.sig`）。**Mac は 6 時間おきに確認して裏でダウンロード → メニュー最上段・ホーム左上・バージョン情報の「vX に更新して再起動」1 回で入れ替え、押さなくても終了時に入る。録音・変換中は終わってから** | ✅ | ✅ |
| ログイン起動 | OS のログイン時に自動起動 | ✅ | ✅ |
| ライブ字幕（personal のみ・macOS 26+） | 再生中のシステム音声を認識 → **翻訳（英→日）／文字起こし（日本語・英語）の 2 モード** → 録音ピルの真上に固定したガラス字幕（ピルが上へ育つ見た目・音声入力中は自動で隠れる）。最前面アプリの音だけが既定・**文字起こしエンジン**は Apple（既定・端末内）/ Soniox / OpenAI ライブ / OpenAI / ElevenLabs / Microsoft MAI / Groq から選択（Apple 以外は音声を送る・有料・失敗時は Apple へ）・翻訳エンジンは Apple（既定）/ Groq / Gemini / Soniox（認識も Soniox のときだけ）から選択・速さ優先の区切り値・クリック透過・⌥⌘S で開始停止・起動時の自動開始は既定 OFF（統合元は旧 subglass。詳細は CHANGELOG） | ✅ | ❌ |
| 議事録（文字起こしの自動保存・personal のみ・macOS 26+） | 字幕が確定した文字起こしを `~/Documents/voicekey/transcripts/*.md` へ時刻つきで追記（訳文は保存しない・5 分以上あくと別ファイル） | ✅ | ❌ |
| Google Meet 議事録ボット（personal のみ・macOS 26+・要 Chrome） | 会議 URL を渡すと専用プロファイルの Chrome を裏で起動して参加し、文字起こしを議事録へ保存。**取得元は 2 択**（既定＝Meet の内蔵字幕・話者名つき / 録音して文字起こし。録音の認識エンジンは既定＝端末内の Apple・ライブ字幕と同じ一覧から選べる〔Mac〕）。マイク・カメラは切って参加。本人と同じアカウントで本人が在室中でも「このデバイスでも参加」で入る（「切り替える」は押さない）。voicekey から会議を始められる（ボットが先に入り、会議をオープン＝承諾なしで参加可にしてから URL をコピーして開く）。ほかの参加者がいなくなって 60 秒・誰も来ないまま 15 分で自動退出。落ちて残ったボット用 Chrome は次の起動時に終わらせる。議事録は字幕の保存スイッチに関係なく必ず保存（会議ごとに 1 ファイル）・終了通知から開ける | ✅ | ✅（Meet の字幕のみ） |
| ローカル文字起こし「ローカル（Apple）」（personal のみ・macOS 26+） | 文字起こしを Apple のオンデバイス音声認識（SpeechAnalyzer）で Mac の中だけで行う。通信・API キーなし＝オフライン可。録音中から並行認識し離した瞬間に確定（実測 92〜155ms）。認識言語は「言語」設定に従い、初回だけモデル DL（進捗は録音 HUD） | ✅ | ❌ |
| 翻訳して入力（personal のみ・macOS 26+） | 文字起こしの最終テキストを訳してから貼り付ける（本命は「日本語で話す→英語が入力される」）。**全体で 1 トグル**・出力言語は 英/中/韓/西/日 から選択・エンジンは Apple オンデバイス（既定）/ Groq の 2 択（Gemini は出さない）。貼り付け直前に 1 回だけ適用し、失敗時は原文フォールバック。録音中に押すとその回だけ翻訳する「1 回翻訳キー」（既定 右⇧）つき | ✅ | ✅（Groq のみ） |
| スクリーンショット添付 | 録音中に撮影キー（既定 左⌃）を押して離すと範囲選択で撮影し、文に `[画像N]` の印を入れて画像と一緒に貼る（GUI は画像→文を ⌘V、ターミナルは印で区切って画像を ⌃V）。撮るとハンズフリーへ切替・ピルに枚数（`Core/ScreenshotAttach.swift` / `Paster.pasteSequence`・計画 `docs/SCREENSHOT_ATTACH_PLAN.md`） | ✅ | ❌ |
| 履歴同期（Mac ⇄ Windows） | Cloudflare Workers + D1 + KV 経由で音声入力の履歴・コピーした文字と画像を数秒で共有（コピーした物は暗号化・サーバーでは 7 日で削除・自分専用・共有トークン 1 本・既定オフ）。詳細は `docs/HISTORY_SYNC.md` | ✅ | ✅ |

## 5. アーキ地図（責務 → ファイル）

主要な責務ごとに Mac / Windows のどのファイルを見ればいいか。

| 責務 | Mac (`macos/Sources/Voicekey/`) | Windows (`src/`) |
|---|---|---|
| 起動エントリ | `VoicekeyApp.swift`（AppKit, NSStatusBar） | `main.py` |
| 中央コントローラ | `AppController.swift` | `app.py`（`VoicekeyApp` / `HotkeySlot`） |
| 設定モデル・既定値 | `Config/AppConfig.swift`（`ConfigStore`） | `config/config_manager.py` / `constants.py` / `types.py` |
| ホットキー検出 | `Core/HotkeyMonitor.swift` / `KeyToken.swift` | `app.py` 内 pynput リスナ / `platform/common/keymap.py` |
| 音声録音 | `Core/AudioRecorder.swift` / `AudioDevices.swift` | `core/audio_recorder.py` / `audio_preprocess.py` / `audio_utils.py` |
| 文字起こしエンジン一覧（id・モデル・鍵） | `Config/AppConfig.swift`（`Backend`） | `core/engines.py` |
| 文字起こし（REST） | `Core/Transcriber.swift`（OpenAI / Microsoft MAI / ElevenLabs / Groq） | `core/api_transcriber.py` |
| 文字起こし（ストリーミング） | `Core/SonioxLiveTranscriber.swift`（Soniox）/ `Core/OpenAILiveTranscriber.swift`（OpenAI ライブ）/ `Core/StreamingTranscriber.swift`（Deepgram・選択肢からは外した） | `core/streaming_transcriber.py` |
| テキスト整形（Groq）/ 後処理 | `Core/TextFormatter.swift` | `core/text_formatter.py` / `text_processor.py` / `text_utils.py` |
| 整形モデルの一覧 | `Core/LLMModelCatalog.swift` | `core/llm_catalog.py` |
| 文字入力（貼り付け） | `Core/Paster.swift`（復元判定は `ClipboardRestorePolicy` / `CLI/PasteRestoreTestMode.swift` が `--paste-restore-test` で実動検証） | `core/input_handler.py`（判定は `decide_restore`） |
| VAD / マイク自動検出 / 履歴 | `Core/VoiceActivity.swift` / `MicAutoDetector.swift` / `HistoryStore.swift` | `core/vad.py` / `mic_auto_detect.py` / `history.py` |
| 辞書の取り込み・書き出し / AI への依頼文 | `Core/DictionaryImport.swift`（`voicekey://dictionary-import` の解釈も）/ `Core/DictionarySuggestion.swift` / `UI/DictionaryImportSheet.swift` | `core/dictionary_import.py` / `core/dictionary_suggestion.py` / `ui/pages/dictionary_import_dialog.py` |
| 辞書の言葉を認識エンジンへ渡す | `Core/RecognitionHints.swift`（選び方と上限。送るのは `Transcriber.swift` / `SonioxLiveTranscriber.swift`） | `core/recognition_hints.py`（送るのは `api_transcriber.py` / `streaming_transcriber.py`） |
| 履歴同期（Mac ⇄ Windows） | `Core/HistorySync.swift`・`Core/ClipboardSync.swift`・`Core/ClipboardCrypto.swift` | `core/history_sync.py`・`core/clipboard_sync.py`・`core/clipboard_crypto.py` |
| クリップボード履歴 | `Core/ClipboardHistoryStore.swift`（changeCount のポーリング・clipboard-history.json） | `core/clipboard_history.py`（`QClipboard.dataChanged`・clipboard_history.json） |
| 使用実績（統計・レベル） | `Core/StatsStore.swift` | `core/stats.py` |
| 設定画面 UI | `UI/SettingsView.swift`（サイドバー＝初期設定 / 音声入力 / 字幕と議事録 / アプリ・タブ id は `MainWindowView.TabID`）/ `HotkeyRecorderView.swift`（キーキャップ表示）/ `GroupedChoiceMenu.swift`＋`Config/EngineModelChoice.swift`（エンジン＋モデルの 1 ポップアップ。録音キー・ライブ字幕・Meet ボットの録音で共用・「（おすすめ）」は一覧に 1 件）/ `Core/FormatPromptTemplates.swift`（整形プロンプトのひな形）/ `Glass.swift`（ガラス様式・押しやすい行の共通部品）。見た目の確認は `--ui-snapshot`（`CLI/UISnapshotTestMode.swift`・画面外で全ページを PNG 化） | `ui/settings_window.py`（窓とサイドバー）/ `ui/pages/*.py`（1 ページ 1 ファイル・開いたときに作る）/ `ui/theme.py`（色・寸法・QSS・Windows 11 の文字の段とアクセント色）/ `ui/components.py`（Windows 11 の「設定」アプリに合わせた行・スイッチ・ボタン等の部品）。実画面の確認は CI の `scripts/dev/settings_probe.py` |
| ホーム画面 | `UI/HomeView.swift` / `MainWindowView.swift`（ホーム＋設定を 1 ウィンドウで切替・Mac） | `ui/pages/home.py`（設定ウィンドウ先頭「ホーム」） |
| 履歴バー | `UI/SideNotch.swift`（スリット＋検索付き履歴パネル） | `ui/side_notch.py` |
| 操作音 / メディアダッキング / フルスクリーン判定 | `Core/SoundFX.swift` / `MediaDucker.swift` / `FrontAppTracker.swift`（Mac） | `core/sound_fx.py` / `media_ducker.py` / `fullscreen.py`、実ブラーは `platform/windows/acrylic.py` |
| 初回セットアップ（オンボーディング） | `UI/OnboardingView.swift`（起動分岐は `VoicekeyApp.swift`） | `ui/onboarding_window.py`（表示配線は `app.py`） |
| HUD / トレイ | `UI/Hud.swift` / `VoicekeyApp.swift`（メニューバー） | `ui/hud.py` / `system_tray.py` |
| ブランド（配色・アプリアイコン） | `UI/Brand.swift`（パレットと外観で切り替わる `BrandIcon`。マスターは `design/brand/`） | `ui/brand.py`（Mac と同じアプリアイコン画像 `ui/assets/` ＋ メニューバーと同じ形のトレイアイコン） |
| API キー保管 | `Core/Keychain.swift`（`ApiKeyItem`・`resolve`）/ `UI/SettingsView.swift`（API キータブ）/ `Config/EmbeddedKeys.generated.swift` | `utils/secrets.py` / `.env` |
| 自動更新 | `Core/UpdaterController.swift`（Sparkle） | `utils/updater.py` |
| ライブ字幕（personal のみ） | `Caption/`（`CaptionService` / `CaptionGenerationGate` 停止後の古い結果を捨てる世代ゲート / `Audio` システム音声タップ / `Speech` 認識・読み上げ / `Translation` Apple・Gemini・Groq / `Soniox` 音声ストリーミングの認識＋翻訳（`SonioxCaptionStream`・`SonioxCaptionAssembler`） / `Recognition` 連続音声の認識エンジン共通部品（`CaptionSpeechStream` 共通の形と組み立て・`UtteranceSegmenter` 声のある区間の切り出し・`UtteranceCaptionStream` 発話単位で REST／OpenAI ライブへ送る。エンジンと翻訳の組み合わせは `CaptionSettings.swift` の `CaptionRecognitionPolicy`） / `Transcript` 議事録の保存 / `Pipeline` 録音パイプライン・`PauseFinalizeTrigger` 無音での確定前倒し / `UI` 字幕 HUD・`CaptionLiveLinePolicy` ライブ行の出し方・メニュー・設定タブ / `CLI` 検証ハーネス） | — （Mac 専用） |
| Meet 議事録ボット（personal のみ） | `Caption/MeetBot/`（`ChromeDevTools` CDP クライアント / `MeetBotService` 参加・字幕ポーリング・録音の認識（Apple または選んだエンジン） / `CaptionSettleTracker` 伸びる字幕の確定判定 / `MeetBotPolicies` 参加の押し直し・時間切れ・終了通知文などの純ロジック / `MeetBotNotifier` 通知 / `MeetBotScripts` **Meet の DOM 依存はここだけ** / `MeetBotMenu` / `MeetBotTestRunner` 疎通・ログイン画面・音声・通し文字起こしのハーネス） | `meetbot/`（`chrome` CDP / `scripts` Meet の DOM 依存 / `settle` 確定判定 / `transcript` 保存 / `summarizer` 要約 / `service` 本体）/ `ui/pages/meeting.py` |
| ローカル文字起こし（personal のみ） | `Core/LocalSpeechTranscriber.swift`（`LiveTranscribing` 実装・認識器は `Caption/Speech/SpeechRecognizer` を共用） / `Core/Transcriber.swift`（1 発フォールバック） / `CLI/DictationTestMode.swift`（検証ハーネス） | — （Mac 専用） |
| 翻訳して入力（personal のみ） | `Core/DictationTranslator.swift`（設定 `DictationTranslation` ＋ Apple/Groq 翻訳・1 回翻訳キーの判定） / `AppController.swift`（貼り付け直前の 1 回適用・1 回翻訳キーのトグル） / `UI/SettingsView.swift`（「翻訳して入力」タブ） | `core/dictation_translator.py` / `app.py`（1 回翻訳キー）/ `ui/pages/translate.py` |
| OS 権限 | `AppController.swift`（マイク/入力監視/アクセシビリティ） | — （Windows は OS ゲートなし） |
| OS 抽象化 / ログイン起動 / ログ | ネイティブ API 直 | `platform/` / `utils/autostart.py` / `utils/logger.py` |
| 行動ログ（操作と状態遷移の記録・14 日で自動削除） | `Core/ActionLog.swift`（`~/Library/Logs/voicekey/voicekey-YYYY-MM-DD.log`）/ `Core/DiagnosticLog.swift`（1 回ごとの `[計測]` 行・ライブ接続・設定差分の診断ログ） | `utils/logger.py`（日付ローテート・`%LOCALAPPDATA%\voicekey\logs\app.log`）/ `core/diagnostics.py`（1 回ごとの `[計測]` 行） |

**履歴同期**: Mac と Windows の履歴バーの中身（音声入力・コピーした文字・画像）を共有する機能。両 OS 共通のバックエンドとして `sync-worker/`
（Cloudflare Workers + D1 + KV、1 Worker・共有トークン 1 本）を新設し、Mac（`Core/HistorySync.swift`）と
Windows（`core/history_sync.py`）の両クライアントを実装済み。詳細・API 仕様は `docs/HISTORY_SYNC.md` を参照。

## 6. 配布構成（要点のみ・詳細は HANDOFF.md）

- **Mac**: personal 版（キーなし・利用者が設定 › API キー で入力）を本リポジトリの GitHub Releases（タグ `v<版>`）で配布。
  入口は Homebrew の tap（`Tomato-1101/homebrew-tap`）と `install.sh`（curl 1 行）。公証なしでも quarantine が付かない／外すので警告なしで開ける。
  添付は zip（brew・install.sh・Sparkle 共通）と `appcast.xml` の 2 つで、アプリは `releases/latest/download/appcast.xml` を見る（draft / pre-release にしない）。
  作り方は `macos/scripts/build_release.sh --version X.Y.Z`（終了時に公開コマンドと tap の version / sha256 を表示）。DMG は 2026-10-02 に廃止。
  旧版が見ていた `voicekey.vercel.app/mac/appcast.xml` はサイト側で GitHub の appcast へリダイレクトしている。
- **Windows**: 本リポジトリの GitHub Releases にインストーラ（`voicekey-<版>-windows-setup.exe`）と更新用の署名 `.sig` を置く。Mac の Release を先に作り、`windows-build.yml`（手動実行・版を入力）が同じ Release に添付する。
- サイト `voicekey.vercel.app`（`/Users/tomato/Project/voicekey-site/`）は紹介と GitHub への導線だけ。直接ダウンロードの仕組みは撤去済み。
- 製品版（ログイン・無料体験・アクティベーションキー・サーバー経由の文字起こし）は 2026-10-01 に配布を終了し、サーバー側の提供元キーは削除・失効済み。
  旧版 v1.0.0〜v1.5.1 の配布物には提供元キーが埋め込まれていた（該当キーは失効済み・旧リリースは非公開化）。
- 版番号は semver で Claude が決める（Mac は `Info.plist`、Windows は `APP_VERSION` が正本）。

## 7. ドキュメント体系（どれを見ればいいか）

| ファイル | 役割 | 読むタイミング |
|---|---|---|
| **OVERVIEW.md**（これ） | 全体地図（機能・アーキ・ブランチ・配布の索引） | まず全体像を掴みたいとき |
| `README.md` | ユーザー向け（特徴・インストール・使い方・設定・配布ステータス） | 使い方・対外説明 |
| `HANDOFF.md` | 作業の現在地・恒久要件・フェーズ・リリース手順 | 長期作業の再開時（最初に読む） |
| `CHANGELOG.md` | 変更履歴（時系列） | 「いつ何を変えたか」 |
| `CLAUDE.md` | AI 向け開発ルール（ブランチ運用・両 OS 同時実装・README 更新等） | 実装に入る前 |
| `AGENTS.md` | 他 AI エージェント向けの同趣旨ルール（簡約版） | 同上 |
| `CONTRIBUTING.md` | コミット規約・バージョニング | コミット時 |
| `docs/BUILD_WINDOWS.md` | Windows ビルド/実機チェックリスト | Windows 配布時 |
| `docs/HISTORY_SYNC.md` | 履歴同期の API 仕様・構築手順・障害対応 | 履歴同期に触るとき |
| `docs/SCREENSHOT_ATTACH_PLAN.md` | 録音中のスクショ添付の実装計画（着手前・本人と仕様詰め中） | 着手するとき |
| `docs/FILE_MENTION_PLAN.md` | 録音中に @ でファイルのパスを差し込む計画（未着手・要否を本人と検討中） | 着手するとき |
| `docs/WINDOWS_CATCHUP_PLAN.md` | Windows 版を Mac 版に追いつかせる計画（10-19 着手） | Windows に触るとき |
| `design/brand/` | ロゴ「17 LEGEND」のマスター SVG・生成スクリプト・展開先の一覧（`README.md`） | アイコン・ロゴを作り直すとき |

## 8. 更新ルール（重要・README 更新ルールと同じ精神）

**機能・アーキ・ブランチ仕様・配布構成・ドキュメント構成が変わったら、同じコミットで OVERVIEW.md の該当行も直す。**
- 上の表（機能一覧 §4 / アーキ地図 §5 / ブランチ運用 §3）が現状とズレないように保つ。
- ただし詳細は書かない（重複はドリフトの元）。詳細は各専門ドキュメントに置き、ここはリンクと 1 行要約に留める。
- ブランチは 1 本なので、personal の内容が唯一の正本（両 OS 同時実装のルールは維持）。
