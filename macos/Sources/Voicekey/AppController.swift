//
//  AppController.swift
//  全コンポーネントを統合する中央コントローラー
//
//  設計方針（Python 版の刷新で得た知見をそのまま適用）:
//  - ホットキーコールバックは軽量処理のみ（タップのスレッドをブロックしない）
//  - UI 状態は内部状態から一意に計算する（単一の状態発信点）
//  - 文字起こしは 正規化 → VAD → API → 貼り付け を非同期タスクで直列処理
//

import AppKit
import AVFoundation
import Combine
import Foundation
import os.log

private let log = Logger(subsystem: "com.voicekey.app", category: "app")

/// 録音がこの秒数を超えたら自動停止する保険
private let kMaxRecordingSec: TimeInterval = 300
/// これより短い録音は誤操作とみなして破棄（秒）
private let kMinAudioSec = 0.3

/// ログ用の秒表記。os_log の補間は @escaping autoclosure なので、
/// MainActor 隔離のメンバーを掴ませないよう free function にしてある
private func secText(_ seconds: TimeInterval) -> String { String(format: "%.2f", seconds) }

/// 録音末尾の指定秒数を切り落とす。ダブルタップの 2 打目を待つあいだ録音を止めない設計なので、
/// 2 打目が来なかったときは待っていたぶんの無音が末尾に付く。それを文字起こしへ送らないため。
/// audio キューの完了ハンドラから呼ばれるので MainActor には触れない。
private func trimTrailing(_ samples: [Float], seconds: TimeInterval) -> [Float] {
    guard seconds > 0 else { return samples }
    let drop = Int(seconds * AudioRecorder.sampleRate)
    guard drop > 0 else { return samples }
    guard drop < samples.count else { return [] }
    return Array(samples.prefix(samples.count - drop))
}

@MainActor
final class AppController: ObservableObject {

    /// 現在のアプリ状態（メニューバーアイコン・HUD が購読）
    @Published private(set) var state: AppState = .idle

    let config = ConfigStore()
    let hud = HudController()
    /// 音声入力履歴（貼り付けたテキストを最大 historyLimit 件保持。設定の「履歴」タブで再コピー可）
    let history = HistoryStore(limit: ConfigStore.savedHistoryLimit())
    /// クリップボード履歴（サイドノッチの履歴パネルに音声入力の履歴と並べて出す）
    let clipboardHistory = ClipboardHistoryStore(limit: ConfigStore.savedClipboardHistoryLimit())
    /// Mac ⇄ Windows 履歴同期（認証層とは独立し、通信は専用直列キューで行う）
    let historySync: HistorySync
    /// 使用実績（節約時間・レベル・連続日数。設定の「実績」タブで表示。貼り付け後に集計する）
    let stats = StatsStore()
    /// 前面アプリ（貼り付け先）の追跡。HUD アイコン表示とアプリ別実績の記録に使う
    let frontApp = FrontAppTracker()

    /// ライブ字幕サービスの実体（macOS 26 以降のみ）。
    /// 型を直接持つと Package の最低 OS（macOS 14）でコンパイルできないため AnyObject で保持する。
    /// **最初に `caption` を参照するまで生成しない**（ディクテーションの起動経路に一切足さない）。
    private var captionStorage: AnyObject?

    /// Meet 議事録ボットの実体（`meetBot` を参照するまで作らない）。
    /// 字幕と同じく macOS 26 限定型なので AnyObject で持つ。
    private var meetBotStorage: AnyObject?

    /// 「翻訳して入力」の翻訳器。Apple のセッションを使い回して 2 回目以降の遅延を消すため保持する。
    /// macOS 26 限定型なので caption と同じく AnyObject で持ち、使うときにキャストする。
    private var translatorStorage: AnyObject?
    /// 保持中の翻訳器の構成（エンジン/出力言語）。変わったら作り直す。
    private var translatorKey = ""

    private let recorder = AudioRecorder()
    private let hotkeys = HotkeyMonitor()
    /// 貼り付け前の LLM テキスト整形（失敗時は原文を返すため全スロットで共用できる）
    private let formatter = TextFormatter()

    /// スロット ID → トランスクライバ（設定変更時に作り直す）
    private var transcribers: [Int: Transcriber] = [:]
    /// ハンズフリー(toggle 実効)録音で groq スロットの代わりに使う ElevenLabs(scribe_v1) トランスクライバ。
    /// 長時間録音の精度対策。言語変更時も rebuildTranscribers で作り直す（backend/model は固定）。
    private var handsfreeTranscriber: Transcriber?

    // --- 録音状態 ---
    private var recordingSlot: Int?
    /// 録音中の実効モード（ハンズフリー切替キー併用時は hold スロットでも toggle になる）
    private var recordingEffectiveMode: HotkeyMode = .hold
    private var autoEnter = false
    /// ストリーミング録音中のライブセッション（Deepgram / OpenAI ライブ。非ストリーミング時は nil）
    private var streamer: (any LiveTranscribing)?
    /// 録音開始時に確定した不変の処理コンテキスト（finishRecording で処理タスクへ引き継ぐ）
    private var recordContext: RecordContext?
    /// 未完了の文字起こしタスク数
    private var outstanding = 0
    /// 録音の最大時間の保険タイマー
    private var failsafeTask: Task<Void, Never>?
    /// 録音セッションの世代（録音を始めるたびに +1）。
    ///
    /// ライブ字幕やモデル準備の進捗は**離鍵より後に**遅れて届く（ストリーミングの最終確定は
    /// 実測で離鍵の 100ms 前後あと・パイプラインが詰まればさらに遅れる）。すぐ次の録音を
    /// 始めるとその取りこぼしが新しい録音のピルに書き込まれ、「前回の入力の文字が残って
    /// 波形が出ない」状態になる。コールバックに開始時の世代を持たせ、古いものは捨てる。
    private var recordingGeneration = 0
    /// ログ用: 現在の録音世代（ウィンドウ・アイコンのログに添える。動作には使わない）
    var currentGeneration: Int { recordingGeneration }

    // --- 詳細ログ（動作には一切使わない）---
    /// 録音 1 回分の計測（世代 → 計測）。`[計測]` 行を出したら消す
    private var timelines: [Int: DictationTimeline] = [:]
    /// 直近の設定スナップショット（変更差分のログ用。プロンプト・キーは長さ/件数だけ）
    private var lastSettingsSnapshot: [String: String] = [:]
    /// `[設定]` 行のまとめ待ち。打鍵・スライダー 1 目盛りごとに書かず、操作が 1 秒止まってから 1 行にする
    private var settingsLogTask: Task<Void, Never>?
    /// スリープ・画面構成変化の監視（ログ用）
    private var environmentObservers: [NSObjectProtocol] = []

    /// ホットキーイベントの時刻（ログ専用）。タップスレッドで取ってメインへ渡し、
    /// 「イベント発生→タップ受信→メインで処理」のどこで待たされたかを分けて測る
    private struct HotkeyEventTime {
        let timestamp: UInt64
        let tapAt: TimeInterval
    }

    // --- ダブルタップ検出 ---
    /// 1 打目を離した後、2 打目を待っているあいだの状態。**録音は止めずに続いている**。
    /// nil でなければ「キーは離されたが録音は継続中」を意味する。
    private var pendingDoubleTap: DoubleTapPolicy.Pending?
    /// 2 打目が来なかったときに録音を確定させるタイマー
    private var pendingFinishTask: Task<Void, Never>?
    /// 録音開始時刻（＝押下時刻。ダブルタップ 1 打目のホールド時間の算出に使う）
    private var recordingStartedAt: TimeInterval = 0

    /// 文字起こしパイプラインの直列化チェーン。
    /// 連続録音時も「録音順にテキストが挿入される」ことを保証する
    private var pipelineTail: Task<Void, Never>?
    /// pipelineTail が担当している録音世代（ハングで打ち切るとき、チェーンの末尾が
    /// その世代なら鎖を切って次の録音を巻き添えにしない）
    private var pipelineTailGeneration = 0

    // --- ハング対策（2026-09-02 の「変換中で固まる」障害の恒久対策）---
    /// 録音開始が返ってこないことを見張るタイマー（**メイン側で走る**。
    /// 詰まり得る audio-control キューに置くと、見張り役ごと道連れになる）
    private var recordStartWatchdog: Task<Void, Never>?
    /// 開始完了をまだ受け取っていない録音世代（受け取ったら nil）。
    /// **録音中かどうかとは別に持つ**: 短いタップだと開始完了より先に離鍵が来るので、
    /// recordingSlot を見て判断するとキューの詰まりを取り逃がす
    private var pendingStartGeneration: Int?
    /// 開始の見張りが打ち切った直近の世代。その世代の開始失敗が遅れて届いても通知を重ねないために控える
    private var startTimedOutGeneration: Int?
    /// 文字起こしが返ってこないことを見張るタイマー（録音世代ごと）
    private var transcribeWatchdogs: [Int: Task<Void, Never>] = [:]
    /// ウォッチドッグで打ち切った世代。遅れて届いた結果はここと突き合わせて捨てる
    private var abandonedSessions = AbandonedSessions()
    /// audio-control キューが詰まっていると判断している間 true。
    /// 死んだキューに録音要求を積み増さないためのゲート（ping の実行で解除する）
    private var audioQueueStalled = false
    /// ping の返事を待つ見張り（時間内に返らなければアプリを再起動する）
    private var audioQueueRecoveryWatchdog: DispatchWorkItem?
    /// 待機中に制御キューの生死を確かめるタイマー（暴走をユーザーより先に見つける）
    private var audioQueueHeartbeat: Timer?
    /// ping が返らなかった連続回数。1 回の取りこぼしで再起動しないための保険
    private var audioQueueHeartbeatMisses = 0

    private var configObservation: Any?
    private var historySyncObservations: Set<AnyCancellable> = []
    private var historyLimitObservations: Set<AnyCancellable> = []

    /// オンボーディングの整形体験ステップ中だけ整形を強制 ON にする一時フラグ（保存しない）。
    /// true の間の録音は、スロットの formatEnabled 設定に関わらず整形を実行する
    /// （フィラー除去を体験させるため）。ステップを出たら必ず false へ戻す。
    var practiceFormatOverride = false

    /// オンボーディングのホットキーテスト中フラグ。true の間はキー押下で録音を始めず、
    /// 押された録音キーのスロットだけを onHotkeyHeldChanged で通知する（無料枠を消費させない）。
    var hotkeyTestActive = false
    /// ホットキーテストで押されている録音キーのスロット（1/2・押されていなければ nil）の変化通知。
    /// オンボーディングの「巨大キー点灯」表示がこのコールバックを登録して購読する。
    var onHotkeyHeldChanged: ((Int?) -> Void)?

    /// キー未設定・無効など「設定 › API キー」で直せる失敗が起きたときの通知。
    /// メニューバー側が登録し、API キーの設定画面を開く（初めて使う人を入力先へ案内する導線）。
    var onNeedsApiKey: (() -> Void)?
    /// 上の設定画面を自動で開くのを起動中 1 回に絞る判定
    private var apiKeyPrompt = ApiKeyPromptPolicy()

    /// マイクテスト（モニタ）中にレベルを受け取るハンドラ。非 nil の間はレベルを HUD ではなく
    /// こちらへ流す（録音とモニタは排他なので、これで出し分けできる）。
    private var micMonitorHandler: ((Float) -> Void)?

    /// マイク／入力監視サブシステムの起動済みフラグ（冪等化＝プロンプトや二重起動を避ける）。
    private var micSubsystemStarted = false
    private var hotkeySubsystemStarted = false

    /// /ephemeral 関数を一定間隔で温め続けるタイマー（Deepgram ストリーミング利用時の cold start 回避）
    private var warmTimer: Timer?
    /// App Nap 抑止トークン。放置中も暖機ループ（セッション/トークンの温存）を間引かせないための
    /// もの＝「放置後の初回録音が遅い」の根治。ログイン中のみ保持し、shutdown で解放する。
    private var antiNapActivity: NSObjectProtocol?

    init() {
        let sync = HistorySync(history: history, config: config)
        historySync = sync
        history.onAdd = { [weak sync] item in sync?.enqueue(item) }
        // クリップボードの履歴も Windows と揃える（送り先・トークンは音声入力の履歴の共有と同じ設定を使う）。
        // 接続先を渡す applyConfig より先につなぐ（後だと、最初の通信が遅い間のコピーを取りこぼす）
        let clipboardHistory = clipboardHistory
        let clipboardSync = ClipboardSync(
            imagesDirectory: clipboardHistory.imagesDirectory,
            discard: { [weak clipboardHistory] items in
                MainActor.assumeIsolated { clipboardHistory?.discardRemote(items) }
            },
            deliver: { [weak clipboardHistory] items, saved in
                MainActor.assumeIsolated { clipboardHistory?.mergeRemote(items, completion: saved) }
            }
        )
        clipboardHistory.shareSender = { clipboardSync.sender() }
        clipboardHistory.onClear = { clipboardSync.discardPending() }
        sync.beforeConnecting = { [weak clipboardHistory] in clipboardHistory?.checkNow() }
        sync.attachClipboard(clipboardSync)
        sync.applyConfig()

        rebuildTranscribers()

        // 設定変更でトランスクライバを作り直し、HUD 表示設定を反映
        configObservation = config.objectWillChange.sink { [weak self] _ in
            // objectWillChange は変更「前」に発火するため次のループで反映する
            DispatchQueue.main.async {
                guard let self else { return }
                ActionLog.shared.write("app", "設定変更を反映（トランスクライバ再構築）")
                // 何が変わったかを残す（値はプロンプト・キー以外。プロンプト類は長さだけ）。
                // 連続した変更は 1 秒止まるまでまとめ、変更前のスナップショットとの差分を 1 行だけ書く
                // （変更ごとにスナップショットを取るとメインスレッドの負荷とログ行が打鍵数ぶん増える）
                self.settingsLogTask?.cancel()
                self.settingsLogTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled else { return }
                    let snapshot = SettingsChangeLog.snapshot(self.config)
                    if let diff = SettingsChangeLog.diff(old: self.lastSettingsSnapshot, new: snapshot) {
                        ActionLog.shared.write(
                            "app", "[設定] gen=\(DiagnosticText.gen(self.recordingGeneration)) 変更: \(diff)")
                    }
                    self.lastSettingsSnapshot = snapshot
                }
                self.rebuildTranscribers()
                self.hud.enabled = self.config.hudEnabled
                // ピル常時表示トグルの変更を即時反映（待機中なら idle 分岐を再評価する）
                self.hud.alwaysVisible = self.config.hudAlwaysVisible
                if self.state == .idle { self.hud.update(for: .idle) }
                // Dock 常時表示 ON なら即 Dock を出す（OFF はウィンドウを閉じたときに戻る）
                if self.config.dockIconAlwaysVisible {
                    NSApp.setActivationPolicy(.regular)
                }
            }
        }
        // OFF はその場で効かせる（下の反映は少し遅れる）
        config.$historySyncEnabled
            .dropFirst()
            .filter { !$0 }
            .sink { [weak sync] _ in sync?.stopSharingNow() }
            .store(in: &historySyncObservations)
        // URL 欄は 1 文字ごとに保存されるので、打鍵のたびに再接続・ログ出力しないよう少し待つ
        Publishers.CombineLatest(config.$historySyncEnabled, config.$historySyncURL)
            .dropFirst()
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .debounce(for: .milliseconds(800), scheduler: RunLoop.main)
            .sink { [weak sync] _ in sync?.applyConfig() }
            .store(in: &historySyncObservations)
        // 履歴の件数・クリップボード記録の ON/OFF。@Published は購読時に現在値を流すので起動時の反映もここで済む
        config.$historyLimit
            .sink { [weak self] in self?.history.limit = $0 }
            .store(in: &historyLimitObservations)
        config.$clipboardHistoryLimit
            .sink { [weak self] in self?.clipboardHistory.limit = $0 }
            .store(in: &historyLimitObservations)
        config.$clipboardHistoryEnabled
            .sink { [weak self] enabled in
                if enabled { self?.clipboardHistory.start() } else { self?.clipboardHistory.stop() }
                clipboardSync.setRecording(enabled)
            }
            .store(in: &historyLimitObservations)
        // 音声入力の後に戻した原本を、クリップボード履歴が新しいコピーとして記録しないように知らせる
        Paster.onRestoreWrite = { [weak self] pasteboard in
            self?.clipboardHistory.noteSelfWrite(on: pasteboard, changeCount: pasteboard.changeCount)
        }
        hud.enabled = config.hudEnabled
        hud.alwaysVisible = config.hudAlwaysVisible
        hud.logGeneration = { [weak self] in self?.recordingGeneration ?? 0 }
        // LLM のモデルが提供終了で自動差し替えされたら、設定画面の写しを直して 1 回だけ知らせる。
        // 差し替えは翻訳キュー等どのスレッドからも起きるのでメインへ戻してから触る
        LLMModelCatalog.onModelReplaced = { [weak self] replacement in
            Task { @MainActor in self?.applyModelReplacement(replacement) }
        }
        // 壊れた保存ファイルを退避した（またはできなかった）ことを 1 回だけ知らせる。
        // 履歴・統計はこのクラスより先に作られるので、それまでの分は溜まっていてここで届く
        CorruptFileQuarantine.setNoticeHandler { [weak self] message in
            Task { @MainActor in self?.hud.notice(message, isError: true) }
        }
        // 選べるモデルの実在一覧を 1 日 1 回取り直す（無料の一覧 GET のみ。キーが無ければ何もしない）
        Task.detached(priority: .utility) {
            for provider in LLMProvider.allCases {
                await LLMModelCatalog.refreshAvailable(provider, force: false)
            }
        }
        lastSettingsSnapshot = SettingsChangeLog.snapshot(config)
        // 音声入力中（録音・変換中・通知）はライブ字幕を隠す。字幕を一度も使っていなければ何もしない。
        hud.model.onModeChanged = { [weak self] mode in
            ActionLog.shared.write("app", "HUD 表示: \(Self.hudModeLabel(mode))")
            self?.applyCaptionVisibility(for: mode)
        }
        // 起動時に常時表示 ON なら待機ピルを出す（state は初期値 idle のままで変化しないため明示的に呼ぶ）
        if hud.alwaysVisible { hud.update(for: .idle) }
        // デバッグ用: VOICEKEY_HUD_DEBUG_STATE が指定されていれば HUD を固定状態で表示する（検証専用・
        // 指定時は update(for:) が無視され、その状態を出しっぱなしにして見え方を計測できる）
        hud.applyDebugStateIfNeeded()

        wireRecorder()

        // ホットキーイベント（タップスレッドから来るためメインへホップ）
        hotkeys.onPress = { [weak self] token in
            let pressed = self?.hotkeys.pressedTokens ?? []
            // ログ用: イベント時刻とタップでの受信時刻（読むだけ・タップスレッドを待たせない）
            let event = HotkeyEventTime(
                timestamp: self?.hotkeys.lastEventTimestamp ?? 0, tapAt: ProcessInfo.processInfo.systemUptime)
            DispatchQueue.main.async {
                self?.handlePress(token: token, pressed: pressed, event: event)
            }
        }
        hotkeys.onRelease = { [weak self] token in
            let pressed = self?.hotkeys.pressedTokens ?? []
            let event = HotkeyEventTime(
                timestamp: self?.hotkeys.lastEventTimestamp ?? 0, tapAt: ProcessInfo.processInfo.systemUptime)
            DispatchQueue.main.async {
                self?.handleRelease(token: token, pressed: pressed, event: event)
            }
        }
    }

    /// 録音器のコールバックを結線する。
    private func wireRecorder() {
        // 音声レベル → HUD（audio スレッドから来るためメインへホップ）。
        // マイクテスト（モニタ）中はオンボーディング／ホームのメーターへ流し、HUD には出さない。
        recorder.levelHandler = { [weak self] level in
            DispatchQueue.main.async {
                guard let self else { return }
                if let monitor = self.micMonitorHandler {
                    monitor(level)
                } else {
                    self.hud.pushLevel(level)
                }
            }
        }

        // 録音中のマイク切断・構成変更 → 録音を確定して知らせる
        // （エンジンは静かに止まるため、放置するとユーザーは喋り続けるが何も入らない）
        recorder.deviceChangedHandler = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.recordingSlot != nil else { return }
                log.warning("録音中にオーディオ構成が変化したため録音を確定します")
                self.finishRecording()
                self.hud.notice("マイクの構成が変わったため録音を停止しました", isError: true)
            }
        }
    }

    private var started = false

    /// アプリ起動時に呼ぶ（権限確認 → 監視開始）。多重呼び出しは無視する。
    /// オンボーディング完了後・既存ユーザー・スキップ時に呼ぶ「全部起動」の入口。
    ///
    /// 権限プロンプトの直列化（重要）: このメソッドはマイク／入力監視サブシステムを起動するが、
    /// **オンボーディング中は呼ばない**。オンボーディングの各権限ステップで個別に許可を取り、
    /// マイクテスト／ホットキーテスト／練習の各ステップで対応サブシステムだけを起動する
    /// （下の startMicSubsystem / startHotkeySubsystem）。これにより「初回起動で権限ポップアップが
    /// 一気に複数出る」事故を防ぐ。ここへ来る時点では各権限は確定済み（付与 or 拒否）のため、
    /// サブシステム起動でプロンプトは出ない。
    /// - Parameter showPermissionAlert: 権限不足時の NSAlert を出すか。オンボーディング完了直後は
    ///   すでに権限を案内済みなので false を渡し、案内が二重に出ないようにする。
    func startup(showPermissionAlert: Bool = true) {
        guard !started else { return }
        started = true
        // 前回録音中に異常終了していた場合のダッキング巻き戻し（残存フラグがあれば元音量へ戻す）
        MediaDucker.restore()
        log.notice("startup(): 権限誘発サブシステムをまとめて起動します")
        Task {
            let micOK = await startMicSubsystem()
            startBackendWarmupIfLoggedIn()
            // 入力監視・アクセシビリティ権限の確認と監視開始
            let tapOK = startHotkeySubsystem()
            checkPermissions(micGranted: micOK, tapCreated: tapOK, showAlert: showPermissionAlert)
            logEnvironment(micGranted: micOK, tapCreated: tapOK)
            startEnvironmentObservers()
        }
    }

    /// マイクサブシステム（権限確認＋入力ユニットのプリウォーム）を起動する。冪等。
    /// マイク許可が確定済みのステップ（マイクテスト・練習・完了）でのみ呼ぶこと。
    /// requestPermission は未決定のときだけダイアログを出す（付与済みなら出ない）ため、
    /// マイク権限ステップより後に呼ぶ限りプロンプトは発火しない。
    /// - Returns: マイクが許可されているか。
    @discardableResult
    func startMicSubsystem() async -> Bool {
        let micOK = await AudioRecorder.requestPermission()
        if micOK {
            if !micSubsystemStarted {
                micSubsystemStarted = true
                // 初回録音の開始遅延を減らすため入力ユニットを温めておく
                recorder.prewarm()
                startAudioQueueHeartbeat()
                announceStallRelaunchIfNeeded()
                log.notice("マイクサブシステムを起動しました（プリウォーム）")
            }
        } else {
            log.error("マイクの使用が許可されていません")
        }
        return micOK
    }

    /// 入力監視サブシステム（ホットキーのイベントタップ）を起動する。冪等。
    /// 入力監視許可が確定済みのステップ（ホットキーテスト・練習・完了）でのみ呼ぶこと。
    /// tapCreate は未許可でも失敗してログを出すだけでプロンプトは出さない（明示の許可要求は
    /// オンボーディングの入力監視ステップの CGRequestListenEventAccess が担う）。
    /// - Returns: タップ作成に成功したか。
    @discardableResult
    func startHotkeySubsystem() -> Bool {
        if hotkeySubsystemStarted { return true }
        let ok = hotkeys.start()
        if ok {
            hotkeySubsystemStarted = true
            log.notice("入力監視サブシステム（ホットキー監視）を起動しました")
        }
        return ok
    }

    /// 製品版（ログイン済み）なら、サーバー接続の暖機を開始する（トークン先読み・暖機ループ・
    /// App Nap 抑止・スリープ復帰ハンドラ）。権限には触れないため任意のタイミングで呼べる。冪等
    /// （warmTimer/antiNapActivity は再セットしても実害はないが、二重登録を避けるため guard する）。
    private func startBackendWarmupIfLoggedIn() {
        guard BackendClient.isLoggedIn else { return }
        // 起動時にサーバー接続を 1 回だけ暖機して初回のサーバー往復（serverless cold start を
        // 含む最大数秒）を前払いする。有料・無料とも再利用可トークンを先取りしてキャッシュへ載せる
        // （消費ゼロ・往復ゼロで話し始められる）。失敗は無視（録音時に通常経路で再取得される）。
        Task { await self.warmBackendsNow() }
        if warmTimer == nil {
            startEphemeralWarmLoop()  // 以後も数分間隔でプロキシ関数を温存（cold start 回避）
        }
        // 放置中も暖機ループが確実に回るよう App Nap を抑止する。
        // .background＝システムスリープは妨げず、アイドル時のタイマー間引き（nap）だけ止める。
        if antiNapActivity == nil {
            antiNapActivity = ProcessInfo.processInfo.beginActivity(
                options: .background,
                reason: "keep auth session and transcription token warm"
            )
            // スリープ復帰直後は serverless 関数が冷え・短命トークンも失効済み＝「放置後の初回録音が
            // 遅い」の主因。復帰イベントで即・暖機してから話し始めの待ちを消す。
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in await self?.warmBackendsNow() }
            }
        }
    }

    // MARK: - オンボーディング用（マイクテスト・ホットキーテスト・練習エンジン）

    /// 練習ステップ用: 録音に必要なサブシステム（マイク＋入力監視＋バックエンド暖機）を起動する。
    /// 各サブシステムは個別・冪等に起動するため、マイクテスト／ホットキーテストで既に起動済みなら
    /// 何もしない。権限は前段のステップで確定済みのためプロンプトは出ない。
    func startEngineForPractice() {
        Task {
            await startMicSubsystem()
            startBackendWarmupIfLoggedIn()
            startHotkeySubsystem()
        }
    }

    /// マイクテスト: 録音せずレベルだけを onLevel へ流すモニタリングを開始する。
    /// マイク許可が確定済みのステップでのみ呼ぶこと（内部で startMicSubsystem を通す）。
    func startMicMonitor(_ onLevel: @escaping (Float) -> Void) {
        micMonitorHandler = onLevel
        // 選択中の入力デバイスをモニタにも反映する（録音開始時と同じ扱い）
        recorder.inputDeviceUID = config.inputDeviceUID
        Task {
            let micOK = await startMicSubsystem()
            guard micOK else { return }
            recorder.startMonitoring { _ in }
        }
    }

    /// マイクテストのモニタリングを停止する。
    func stopMicMonitor() {
        recorder.stopMonitoring()
        micMonitorHandler = nil
    }

    /// マイクテストの入力デバイスを切り替える（モニタ中なら止めて選択デバイスで再開する）。
    /// config へ保存もするため、以後の録音でも選択が使われる。
    func setMicTestDevice(_ uid: String, monitoring: Bool) {
        config.inputDeviceUID = uid
        recorder.inputDeviceUID = uid
        guard monitoring else { return }
        recorder.stopMonitoring { [weak self] in
            self?.recorder.startMonitoring { _ in }
        }
    }

    /// オンボーディング終了時に、テスト用の一時状態（マイクモニタ・ホットキーテスト・整形オーバーライド）を
    /// すべて解除する。× クローズ・完了のどちらでも呼ぶ（冪等）。
    func teardownOnboardingTestModes() {
        stopMicMonitor()
        hotkeyTestActive = false
        onHotkeyHeldChanged = nil
        practiceFormatOverride = false
    }

    /// ライブ字幕サービス（初回アクセス時に生成する）
    ///
    /// システム音声のキャプチャ・翻訳・字幕 HUD 一式を持つ。**参照するまで何も作らない**ので、
    /// 字幕を使わない限り録音〜貼り付けのクリティカルパスには一切乗らない。
    @available(macOS 26.0, *)
    var caption: CaptionService {
        if let existing = captionStorage as? CaptionService { return existing }
        let created = CaptionService()
        captionStorage = created
        // 字幕が出ている間は待機ピルを引っ込める。字幕はピルの真上でピルから育つ設計なので、
        // 残したままだと半透明の字幕越しにピルが透け、字幕とピルが別物に見える（2026-08-12 修正）。
        // 通常はメインスレッドから来るので同期で反映する（字幕の伸縮と同じ実行ターンで
        // ピルを出し入れしないと、順序が入れ替わってピルが出たままになりうる）。
        // ただし停止経路は CoreAudio のコールバック側から呼ばれうるため、そのときだけ
        // main へ回す。assumeIsolated をメイン以外で直に踏むとその場で落ちる。
        created.onHUDVisibilityChanged = { [weak self] visible in
            guard Thread.isMainThread else {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.hud.captionCovering = visible }
                }
                return
            }
            MainActor.assumeIsolated { self?.hud.captionCovering = visible }
        }
        // 録音中に字幕を開始したときも隠れた状態から始まるよう、今の HUD 状態を反映しておく
        applyCaptionVisibility(for: hud.model.mode)
        log.notice("ライブ字幕サービスを初期化しました")
        return created
    }

    /// ライブ字幕が既に生成されているか（終了処理で「作っていなければ触らない」ために使う）
    var hasCaptionService: Bool { captionStorage != nil }

    /// Google Meet 議事録ボット（初回アクセス時に生成する）
    ///
    /// 字幕と同じく**参照するまで何も作らない**。Chrome の起動もユーザーが「会議に参加」を
    /// 押すまで行わない。
    @available(macOS 26.0, *)
    var meetBot: MeetBotService {
        if let existing = meetBotStorage as? MeetBotService { return existing }
        let created = MeetBotService()
        meetBotStorage = created
        // 会議音声を拾い始める前にライブ字幕を止める。同じ Chrome の音を 2 本のタップで
        // 拾うことになり（HAL に余計な負荷）、議事録も二重に書かれてしまうため。
        created.onWillStartRecording = { [weak self] in
            guard let self, let caption = self.captionStorage as? CaptionService else { return }
            guard caption.state.isActive else { return }
            log.notice("会議の記録を始めるためライブ字幕を停止します")
            caption.stop()
        }
        log.notice("Meet 議事録ボットを初期化しました")
        return created
    }

    /// ボットが既に生成されているか（終了処理で「作っていなければ触らない」ために使う）
    var hasMeetBot: Bool { meetBotStorage != nil }

    /// 議事録を記録中か（更新の再起動で会議の記録を途中で切らないために使う）。
    /// どちらも参照するまで作らないので、生成済みのものだけを見る（ここで生成しない）
    var isRecordingMeeting: Bool {
        guard #available(macOS 26.0, *) else { return false }
        let captionActive = (captionStorage as? CaptionService)?.state.isActive ?? false
        let botActive = (meetBotStorage as? MeetBotService)?.state.isActive ?? false
        return Self.isMeetingBeingRecorded(
            captionActive: captionActive, savesTranscript: CaptionSettings.savesTranscript, botActive: botActive)
    }

    /// 更新の再起動を待たせるべき「会議の記録中」か（純関数・テスト対象）
    ///
    /// 字幕は表示しているだけなら再起動で失うものが無い。字幕を出しっぱなしにしていると更新が
    /// いつまでも入らないので、議事録へ保存しているときだけ数える。ボットは議事録を取るのが役目なので常に数える。
    nonisolated static func isMeetingBeingRecorded(captionActive: Bool, savesTranscript: Bool, botActive: Bool) -> Bool {
        (captionActive && savesTranscript) || botActive
    }

    /// 行動ログ用の HUD 状態名（通知の本文は残さない＝状態遷移だけを追う）
    private static func hudModeLabel(_ mode: HudModel.Mode) -> String {
        switch mode {
        case .hidden: return "非表示"
        case .idlePill: return "待機ピル"
        case .recording(let autoEnter, let handsFree):
            return "録音中(auto_enter=\(autoEnter), handsfree=\(handsFree))"
        case .transcribing: return "変換中"
        case .notice: return "通知"
        }
    }

    /// HUD の表示状態に合わせてライブ字幕を隠す／戻す
    ///
    /// 音声入力（録音・変換中・通知）の間は字幕を出さない（2026-08-10 ユーザー指示）。
    /// 字幕サービスを**作っていなければ何もしない**（遅延生成を壊さないため）。
    ///
    /// - Parameter mode: HUD の新しい表示状態
    private func applyCaptionVisibility(for mode: HudModel.Mode) {
        guard #available(macOS 26.0, *), let caption = captionStorage as? CaptionService else { return }
        let dictating: Bool
        switch mode {
        case .recording, .transcribing, .notice: dictating = true
        case .hidden, .idlePill: dictating = false
        }
        caption.setDictationActive(dictating)
    }

    func shutdown() {
        // 変換中の画像を履歴と送信待ちに入れてから同期を止める（逆だと、コピー直後に終了した分が送られない）
        clipboardHistory.finishPendingImages()
        historySync.shutdown()
        clipboardHistory.waitForPendingSaves()
        // 字幕を動かしていたらタップと Aggregate Device を確実に片付ける
        // （残すと HAL 側にゴーストデバイスが溜まる）
        if #available(macOS 26.0, *), let caption = captionStorage as? CaptionService {
            caption.shutdown()
        }
        // 会議ボットを動かしていたら、議事録を閉じて Chrome とタップも畳む
        if #available(macOS 26.0, *), let bot = meetBotStorage as? MeetBotService {
            bot.shutdown()
        }
        // 字幕を畳んだので待機ピルの退避も解く（ピルが出せない状態で残らないように）
        hud.captionCovering = false
        hotkeys.stop()
        pendingFinishTask?.cancel()
        pendingFinishTask = nil
        pendingDoubleTap = nil
        // ハング見張りのタイマーも畳む（終了処理中に発火して通知を出さない）
        recordStartWatchdog?.cancel()
        recordStartWatchdog = nil
        pendingStartGeneration = nil
        for task in transcribeWatchdogs.values { task.cancel() }
        transcribeWatchdogs.removeAll()
        warmTimer?.invalidate()
        warmTimer = nil
        audioQueueHeartbeat?.invalidate()
        audioQueueHeartbeat = nil
        audioQueueRecoveryWatchdog?.cancel()
        audioQueueRecoveryWatchdog = nil
        if let activity = antiNapActivity {
            ProcessInfo.processInfo.endActivity(activity)
            antiNapActivity = nil
        }
    }

    /// 製品版で使用中のプロキシ関数（/ephemeral・/transcribe/elevenlabs）を一定間隔で温める。
    /// cold start（Vercel serverless の起動）が「話し始めの遅延」の主因なので、消費なしの
    /// 軽量 GET で関数を温存し、録音ごとの POST を warm path に乗せる。
    /// 重い常駐ループは張らず、約 4 分間隔で GET を打つだけ（Vercel の warm 保持は数分程度）。
    /// 使っていないプロバイダの関数は温めない（設定スロットを見て該当時だけ打つ）。
    private func startEphemeralWarmLoop() {
        warmTimer?.invalidate()
        warmTimer = Timer.scheduledTimer(withTimeInterval: 240, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.warmBackendsNow() }
        }
    }

    /// 使用中プロバイダのサーバー関数を温め、短命トークンを先読みする（消費ゼロ）。
    /// 起動時・録音後・暖機ループ・スリープ復帰直後に共通で呼ぶ。
    /// トークンは残 TTL が warmMinRemaining(360s) 未満なら強制再取得する＝暖機間隔 240s では満了の
    /// 120 秒以上前に必ず差し替わり、アイドル中も常に手元に有効トークンがある（録音開始ゼロ待ち）。
    /// 以前は「残 15 秒超なら取得しない」短絡で満了直前まで更新されず、満了〜次 tick に周期コールド窓が
    /// 生じていた（token_grants が毎時 1 回しか並ばない実測で確認）＝それを根治した。
    private func warmBackendsNow() async {
        guard BackendClient.isLoggedIn else { return }
        // 放置後初回の「セッション期限切れ→更新往復」を録音時に踏まないよう、暖機のたびに
        // 先回りでセッションを有効化しておく（Groq/EL プロキシは録音時に ensureValidSession を
        // 呼ぶが、それを事前に済ませておけば録音のクリティカルパスから更新往復が消える）。
        // App Nap でこのループが間引かれても、スリープ復帰ハンドラ経由で必ず通る。
        try? await AuthClient.ensureValidSession()
        let usesDeepgramStreaming = config.streamingEnabled
            && (config.slot(1).backend == .deepgram || config.slot(2).backend == .deepgram)
        let usesGroq = config.slot(1).backend == .groq || config.slot(2).backend == .groq
        // ハンズフリーで内部利用する EL を温める条件: groq スロットが toggle か、または
        // ハンズフリー切替キーが設定されている（hold スロットも切替キー併用で toggle 実効になる）。
        // EL は選択肢から外れたので、backend == .elevenlabs では永久に温まらない。
        let handsfreeConfigured = !config.handsfreeKey.isEmpty
        let usesElevenLabs =
            (config.slot(1).backend == .groq && (config.slot(1).mode == .toggle || handsfreeConfigured))
            || (config.slot(2).backend == .groq && (config.slot(2).mode == .toggle || handsfreeConfigured))
        if usesDeepgramStreaming {
            // 段階3: 有料も無料も再利用可トークンを先読みしてキャッシュを温める＝録音開始のサーバー往復ゼロ。
            // 先読み自体は無料枠を消費しない（消費は録音成立後の非同期 confirm で数える）。これで
            // 「無料の話し始めが遅い」の主因だった録音ごとのトークン取り直し（cold start 込み）を根絶する。
            // 残 TTL が warmMinRemaining(360s) 未満なら強制再取得＝満了 120 秒以上前に必ず更新して
            // 「満了〜次 tick」の周期コールド窓（録音がトークン往復＋WS 接続を待つ）を消す。
            let warm = await BackendClient.warmEphemeralToken(minRemaining: BackendClient.warmMinRemaining)
            let remain = warm.remaining.map { Int($0) } ?? -1
            log.notice("warm tick: token \(warm.fetched ? "fetched" : "skip", privacy: .public) remain=\(remain, privacy: .public)s")
        }
        if usesGroq {
            // 普通入力=Groq プロキシの関数・接続を温める（Edge なので cold start はほぼ無いが導線統一）。
            await BackendClient.warmGroqTranscribe()
        }
        if usesElevenLabs {
            await BackendClient.warmElevenLabs()
        }
    }

    // MARK: - ホットキーイベント（メインスレッド）

    private func handlePress(token: String, pressed: Set<String>, event: HotkeyEventTime? = nil) {
        // ホットキーテスト中は録音を始めず、押された録音キーのスロットだけを点灯通知する
        // （録音→文字起こしで無料枠を消費させないため）。
        if hotkeyTestActive {
            for slotId in [1, 2] {
                let slot = config.slot(slotId)
                if !slot.hotkey.isEmpty, slotMatches(slot, pressed: pressed) {
                    onHotkeyHeldChanged?(slotId)
                    return
                }
            }
            return
        }

        // 録音中（2 打目待ちの保留中も含む）に「この 1 回だけ翻訳」キーが押されたら、この録音の翻訳を付け外しする。
        // 離鍵の直前まで受け付ける。保留分岐より先に見て return するのは、2 打目待ちの間に押した
        // 修飾キーが「無関係なキー」扱いになって 1 打目が単発で確定してしまうのを防ぐため。
        if let slotId = recordingSlot, recordContext != nil,
           DictationTranslation.isTranslateOnceToken(token, key: translateOnceKey),
           DictationTranslation.isTranslateOnceRequested(
               key: translateOnceKey, slotHotkey: config.slot(slotId).hotkey + config.handsfreeKey,
               pressed: pressed) {
            toggleTranslateOnce()
            return
        }

        // 撮影キーを押したまま別のキーも押された（⌃C などの組み合わせ）。撮影の操作ではないので、
        // 離したときに範囲選択を始めないよう取り消す（録音はハンズフリーのまま続ける）
        if let session = recordContext?.screenshots, session.armedShot != nil,
           !ScreenshotAttach.isToken(token, key: config.screenshotKey) {
            session.cancelArmed()
            hud.setScreenshotCount(session.visibleCount)
            ActionLog.shared.write("app", "[撮影] gen=\(DiagnosticText.gen(recordingGeneration)) 別のキーと一緒に押されたため取消")
        }
        // 録音中（2 打目待ちの保留中も含む）に撮影キーが押された。1 回翻訳キーと同じく保留分岐より先に見る
        if let slotId = recordingSlot, recordContext != nil,
           ScreenshotAttach.isToken(token, key: config.screenshotKey),
           ScreenshotAttach.isRequested(
               key: config.screenshotKey, slotHotkey: config.slot(slotId).hotkey + config.handsfreeKey,
               pressed: pressed) {
            armScreenshot()
            return
        }

        // 1 打目を離した後、録音を止めずに 2 打目を待っている状態。
        // 下の「録音中」分岐より先に見る（recordingSlot は入ったままなので、
        // ここで拾わないと 2 打目が「録音中の再押下」に食われて無視される）。
        if let pending = pendingDoubleTap {
            let handsfree = !config.handsfreeKey.isEmpty && handsfreeKeyPressed(pressed)
            let hitSlot = [1, 2].first { slotId in
                let slot = config.slot(slotId)
                return !slot.hotkey.isEmpty && slotMatches(slot, pressed: pressed)
            }
            let now = ProcessInfo.processInfo.systemUptime
            let window = DoubleTapPolicy.gapWindow(doubleClickInterval: NSEvent.doubleClickInterval)
            let decision: DoubleTapPolicy.Decision
            if let hitSlot, !handsfree {
                decision = DoubleTapPolicy.decide(
                    pending: pending, slotId: hitSlot, pressedAt: now, gapWindow: window)
            } else {
                // ハンズフリー起動や無関係なキーはダブルタップにしない
                decision = .otherSlot
            }
            logDoubleTap(decision, pending: pending, pressedAt: now, window: window)
            if decision.isDoubleTap {
                logHotkey("押下(2打目)", slot: pending.slotId, generation: recordingGeneration, event: event)
                acceptDoubleTap()
                return
            }
            // 2 打目ではなかった。1 打目を単発の録音として確定してから通常処理へ進む
            resolvePendingAsSingleTap()
        }

        if let slotId = recordingSlot {
            let slot = config.slot(slotId)
            // toggle 実効モード: 録音中の再押下で停止（ハンズフリー切替キー併用での起動も含む）
            if recordingEffectiveMode == .toggle, slotMatches(slot, pressed: pressed) {
                ActionLog.shared.write("app", "ホットキー押下 slot=\(slotId) mode=toggle 録音停止")
                // toggle は再押下が「離鍵」に当たる（離鍵→確定の起点）
                timelines[recordingGeneration]?.releasedAt =
                    logHotkey("押下(停止)", slot: slotId, generation: recordingGeneration, event: event)
                finishRecording()
                return
            }
            // hold 実効モードのダブルタップは上の保留分岐で処理済み。ここに来るのは
            // 押しっぱなし中の別キー押下など（録音は続行させる）。
            return
        }

        // 再貼り付けショートカット（録音中でない・キー設定あり・全キー押下）。
        // 録音キー判定より先に見て、押されていれば録音を始めず直近テキストを貼り付ける。
        if !config.repasteKey.isEmpty, repasteKeyPressed(pressed) {
            repasteLast()
            return
        }

        for slotId in [1, 2] {
            let slot = config.slot(slotId)
            guard !slot.hotkey.isEmpty, slotMatches(slot, pressed: pressed) else { continue }
            // ハンズフリー切替キーが併用されていれば、このスロットを toggle 実効で起動する
            // （切替キーは空でなく全キーが押されていること。スロット設定が hold でも toggle になる）
            let handsfree = !config.handsfreeKey.isEmpty && handsfreeKeyPressed(pressed)
            let effectiveMode: HotkeyMode = handsfree ? .toggle : slot.mode
            // 録音キーと一緒に 1 回翻訳キーが押されていれば、この録音だけ翻訳する。
            // ハンズフリーキーと同じキーにしてある場合はハンズフリーを優先する（既存の使い方を変えない）
            let translateOnce = DictationTranslation.isTranslateOnceRequested(
                key: translateOnceKey, slotHotkey: slot.hotkey + config.handsfreeKey, pressed: pressed)
            // ダブルタップ（auto_enter）はここでは決めない。1 打目の離鍵で「保留」に入り、
            // 2 打目の押下で **同じ録音を auto_enter に切り替える**方式にしたため。
            // 録音を作り直さないので、1 打目に入った声が消えず、録音の開始タイミングも
            // auto_enter かどうかで変わらない（どちらも最初の押下が開始点）。
            beginRecording(slotId: slotId, autoEnter: false, effectiveMode: effectiveMode,
                           translateOnce: translateOnce, event: event)
            break
        }
    }

    private func handleRelease(token: String, pressed: Set<String>, event: HotkeyEventTime? = nil) {
        // ホットキーテスト中: どの録音キーも押されなくなったら消灯（録音はしない）。
        if hotkeyTestActive {
            let held = [1, 2].first { slotId in
                let slot = config.slot(slotId)
                return !slot.hotkey.isEmpty && slotMatches(slot, pressed: pressed)
            }
            onHotkeyHeldChanged?(held)
            return
        }

        // 撮影キーが離された → 範囲選択を始める（録音は armScreenshot でハンズフリーに固定済み）
        if recordingSlot != nil, let session = recordContext?.screenshots, let shot = session.armedShot,
           ScreenshotAttach.isToken(token, key: config.screenshotKey) {
            startScreenshotCapture(session, shot: shot)
        }

        guard let slotId = recordingSlot else { return }
        let slot = config.slot(slotId)
        // toggle 実効モード（ハンズフリー起動含む）は離鍵で止めない（再押下で停止）
        guard recordingEffectiveMode == .hold else { return }

        // 離されたキーがホットキーの構成キーなら録音停止
        let isHotkeyKey = slot.hotkey.contains { required in
            KeyToken.acceptableNames(for: required).contains(token)
        }
        if isHotkeyKey {
            ActionLog.shared.write("app", "ホットキー離鍵 slot=\(slotId) mode=hold auto_enter=\(autoEnter)")
            // ダブルタップでは 2 回目の離鍵で上書きする（確定の起点は最後の離鍵）
            timelines[recordingGeneration]?.releasedAt =
                logHotkey("離鍵", slot: slotId, generation: recordingGeneration, event: event)
            // ダブルタップ確定後（autoEnter）の離鍵はもう待たない。この録音で確定する。
            if autoEnter {
                finishRecording()
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            let pending = DoubleTapPolicy.Pending(
                slotId: slotId, pressedAt: recordingStartedAt, releasedAt: now)
            guard DoubleTapPolicy.isTapCandidate(hold: pending.hold) else {
                // 口述の長さ。ダブルタップの 1 打目にはしない（長く喋った直後に素早く
                // 押し直しただけで Enter が自動送信される事故を防ぐ）。そのまま確定する。
                log.notice("""
                    ダブルタップ判定 slot=\(slotId, privacy: .public) \
                    hold=\(secText(pending.hold), privacy: .public)s \
                    hold上限=\(secText(kTapHoldMax), privacy: .public)s \
                    結果=不成立(hold超過)
                    """)
                ActionLog.shared.write(
                    "app",
                    "ダブルタップ判定 slot=\(slotId) hold=\(secText(pending.hold))s 結果=不成立(hold超過)"
                )
                finishRecording()
                return
            }
            // タップ相当の短さ。**録音は止めずに**2 打目を待つ。ここで止めると 2 打目で
            // 録り直しになり、1 打目に入った声が捨てられるうえ、auto_enter のときだけ
            // 録音の開始点が 2 打目までずれる（どちらもユーザー指摘）。
            beginPendingDoubleTap(pending)
        }
    }

    /// 1 打目の離鍵。録音は続けたまま 2 打目を待ち、来なければ単発として確定する。
    private func beginPendingDoubleTap(_ pending: DoubleTapPolicy.Pending) {
        pendingDoubleTap = pending
        let window = DoubleTapPolicy.gapWindow(doubleClickInterval: NSEvent.doubleClickInterval)
        pendingFinishTask?.cancel()
        pendingFinishTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(window))
            guard let self, !Task.isCancelled, self.pendingDoubleTap == pending else { return }
            self.logDoubleTap(
                .noSecondTap, pending: pending,
                pressedAt: pending.releasedAt + window, window: window)
            self.resolvePendingAsSingleTap()
        }
    }

    /// 2 打目が来た。**録音は作り直さず**、いま録っているものを auto_enter に切り替えるだけ。
    private func acceptDoubleTap() {
        pendingFinishTask?.cancel()
        pendingFinishTask = nil
        pendingDoubleTap = nil
        autoEnter = true
        // HUD は録音中のまま auto_enter 表示に変わる（作り直しの明滅が起きない）
        emitState()
    }

    /// 2 打目が来なかった（または無関係なキーが来た）。1 打目を単発の録音として確定する。
    /// 待っていたあいだに伸びた末尾は切り落とす（その無音を文字起こしへ送らないため）。
    private func resolvePendingAsSingleTap() {
        guard let pending = pendingDoubleTap else { return }
        pendingFinishTask?.cancel()
        pendingFinishTask = nil
        pendingDoubleTap = nil
        let extra = ProcessInfo.processInfo.systemUptime - pending.releasedAt
        finishRecording(quietIfNoSpeech: true, trimTrailingSec: extra)
    }

    /// ダブルタップ判定の実測値をそのまま残す。
    /// 「たまに検出されない」を次回は推測でなく数値で追うための記録なので、
    /// **必ず .notice**（info は永続化されず `log show` から追えない）。
    /// 出すのは数値と結果だけ（キー名や本文は出さない）。
    private func logDoubleTap(
        _ decision: DoubleTapPolicy.Decision,
        pending: DoubleTapPolicy.Pending,
        pressedAt: TimeInterval,
        window: TimeInterval
    ) {
        log.notice("""
            ダブルタップ判定 slot=\(pending.slotId, privacy: .public) \
            hold=\(secText(pending.hold), privacy: .public)s \
            gap=\(secText(pressedAt - pending.releasedAt), privacy: .public)s \
            hold上限=\(secText(kTapHoldMax), privacy: .public)s \
            窓=\(secText(window), privacy: .public)s \
            結果=\(decision.logLabel, privacy: .public)
            """)
        ActionLog.shared.write(
            "app",
            "ダブルタップ判定 slot=\(pending.slotId) hold=\(secText(pending.hold))s "
                + "gap=\(secText(pressedAt - pending.releasedAt))s 結果=\(decision.logLabel)"
        )
    }

    /// ホットキー由来のイベントの実時刻（CGEvent のタイムスタンプ。読めなければ nil）
    private func hotkeyEventUptime(_ event: HotkeyEventTime?, handledAt: TimeInterval) -> TimeInterval? {
        guard let event else { return nil }
        let timebase = HotkeyEventClock.timebase
        return HotkeyEventClock.uptime(
            timestamp: event.timestamp, handledAt: handledAt, numer: timebase.numer, denom: timebase.denom)
    }

    /// ホットキーの押下・離鍵を `[ホットキー]` 行に残し、その操作の実時刻を返す
    /// （イベント時刻が読めなければタップ受信時刻、それも無ければ今）。録音に関わる操作だけで呼ぶ
    @discardableResult
    private func logHotkey(
        _ action: String, slot: Int, generation: Int, event: HotkeyEventTime?,
        handledAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> TimeInterval {
        guard let event else { return handledAt }
        let eventAt = hotkeyEventUptime(event, handledAt: handledAt)
        ActionLog.shared.write(
            "hotkey",
            "[ホットキー] gen=\(DiagnosticText.gen(generation)) \(action) slot=\(slot) "
                + "イベント→処理=\(DiagnosticText.ms(from: eventAt, to: handledAt)) "
                + "タップ→処理=\(DiagnosticText.ms(from: event.tapAt, to: handledAt))"
        )
        return eventAt ?? event.tapAt
    }

    /// 計測を `[計測]` 行として出して捨てる（まだ残っているときだけ＝同じ録音で 2 行出さない）。
    /// 処理タスクの終了とウォッチドッグの打ち切りが両方ここを通るので、先に来た方の 1 行だけが出る
    /// - Parameter outcome: 結果。nil なら処理タスクが書き込んだ結果のまま出す
    private func emitTimeline(_ generation: Int, outcome: String?) {
        guard var timeline = timelines.removeValue(forKey: generation) else { return }
        if let outcome { timeline.outcome = outcome }
        ActionLog.shared.write("metrics", timeline.summaryLine())
    }

    /// 録音 1 回分の入力統計を `[録音]` 行に残し、計測へ写す（ログ専用）
    private func noteRecordingStats(_ stats: AudioRecorder.RecordingStats, keptSamples: Int, generation: Int) {
        let pressedAt = timelines[generation]?.pressedAt ?? stats.requestedAt
        var line = "[録音] gen=\(DiagnosticText.gen(generation)) "
            + "押下→IO開始=\(DiagnosticText.ms(from: pressedAt, to: stats.startedAt)) "
            + "押下→最初のバッファ=\(DiagnosticText.ms(from: pressedAt, to: stats.firstBufferAt)) "
            + "バッファ数=\(stats.bufferCount) 打ち切り=\(stats.truncated) 変換エラー=\(stats.convertErrors) "
            + "確保失敗=\(stats.allocFailures) 0フレーム=\(stats.zeroFrames) "
            + "音声=\(secText(Double(keptSamples) / AudioRecorder.sampleRate))s"
        // 「喋ったのに何も入らない」の最有力手掛かりなので、届かなかったことを明示する
        if stats.firstBufferAt == nil { line += " 最初の音声バッファが届かなかった" }
        ActionLog.shared.write("audio", line)
        timelines[generation]?.recordStartedAt = stats.startedAt
        timelines[generation]?.firstAudioAt = stats.firstBufferAt
        timelines[generation]?.recordingSec = Double(keptSamples) / AudioRecorder.sampleRate
    }

    /// 起動時の環境（OS・版・権限・スロット設定）を残す。プロンプトは長さだけ
    private func logEnvironment(micGranted: Bool, tapCreated: Bool) {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "-"
        let build = info?["CFBundleVersion"] as? String ?? "-"
        let gen = DiagnosticText.gen(recordingGeneration)
        ActionLog.shared.write(
            "app",
            "[環境] gen=\(gen) OS=\(ProcessInfo.processInfo.operatingSystemVersionString) app=\(version)(\(build)) "
                + "マイク=\(micGranted) AX=\(AXIsProcessTrusted()) 入力監視=\(CGPreflightListenEventAccess()) "
                + "タップ作成=\(tapCreated)"
        )
        for id in [1, 2] {
            ActionLog.shared.write("app", "[環境] gen=\(gen) \(SettingsChangeLog.slotSummary(id, config.slot(id)))")
        }
    }

    /// スリープ／復帰・画面構成の変化を残す（録音やデバイスの異常がこれらの直後に起きていないかを追うため）
    private func startEnvironmentObservers() {
        guard environmentObservers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        for (name, label) in [(NSWorkspace.willSleepNotification, "スリープへ移行"),
                              (NSWorkspace.didWakeNotification, "スリープから復帰")] {
            environmentObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    ActionLog.shared.write(
                        "app",
                        "[環境] gen=\(DiagnosticText.gen(self?.recordingGeneration ?? 0)) \(label) "
                            + "録音中=\(self?.recordingSlot != nil)")
                }
            })
        }
        environmentObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                let main = NSScreen.main.map {
                    "\(Int($0.frame.width))x\(Int($0.frame.height))@\($0.backingScaleFactor)x"
                } ?? "-"
                ActionLog.shared.write(
                    "app",
                    "[環境] gen=\(DiagnosticText.gen(self?.recordingGeneration ?? 0)) 画面構成変更 "
                        + "画面数=\(NSScreen.screens.count) メイン=\(main)")
            }
        })
    }

    /// スロットの必要キーがすべて押されているか
    private func slotMatches(_ slot: SlotConfig, pressed: Set<String>) -> Bool {
        slot.hotkey.allSatisfy { required in
            !KeyToken.acceptableNames(for: required).isDisjoint(with: pressed)
        }
    }

    /// ハンズフリー切替キーがすべて押されているか（汎用修飾キーは左右どちらでも可）
    private func handsfreeKeyPressed(_ pressed: Set<String>) -> Bool {
        config.handsfreeKey.allSatisfy { required in
            !KeyToken.acceptableNames(for: required).isDisjoint(with: pressed)
        }
    }

    /// 再貼り付けキーがすべて押されているか（汎用修飾キーは左右どちらでも可）
    private func repasteKeyPressed(_ pressed: Set<String>) -> Bool {
        config.repasteKey.allSatisfy { required in
            !KeyToken.acceptableNames(for: required).isDisjoint(with: pressed)
        }
    }

    /// ⌘V を送れなかったときの通知（結果はクリップボードに残してあるので手で貼ってもらう）
    private static let pasteFailedNotice = "貼り付けできませんでした。⌘V で貼り付けてください"
    /// auto_enter の Enter を送れなかったときの通知（本文は貼り付け済みなので送信だけ手でしてもらう）
    private static let enterFailedNotice = "送信できませんでした。Enter を押してください"

    /// 履歴の先頭テキストをもう一度貼り付ける（履歴が空なら何もしない）。
    /// 録音中はこの経路に来ない（handlePress の録音中分岐で return 済み）。
    private func repasteLast() {
        guard let last = history.items.first else { return }
        log.info("再貼り付けショートカット: 直近テキストを貼り付け (\(last.text.count) 文字)")
        Task {
            // ⌘V を送れなかったときは結果がクリップボードに残っているので、手で貼るよう知らせる
            if !(await Paster.paste(last.text)) { hud.notice(Self.pasteFailedNotice, isError: true) }
        }
    }

    // MARK: - 録音制御

    /// 録音開始時に確定する不変の処理コンテキスト（スナップショット）。
    ///
    /// 設定の hot-reload やスロット変更が「録音中〜処理開始」の間に挟まっても、
    /// 録音開始時点で選ばれた transcriber（＝プロバイダー）と処理フラグだけで
    /// 文字起こしを完遂させるために使う。これが無いと、滞留中に backend が変わると
    /// 録音開始時とは別プロバイダーへ音声を送ってしまう。transcriber は参照を固定する
    /// （backend 変更時は rebuildTranscribers が新インスタンスを作るため、開始時の
    /// プロバイダーが確実に保持される）。
    private struct RecordContext {
        let transcriber: Transcriber?
        /// 録音中の設定変更で保存の可否やファイル名が変わらないよう、保存する回だけ実際のエンジンを控える
        let recordingSaveBackend: Backend?
        let vadEnabled: Bool
        let splitEnabled: Bool
        let autoEnterDelayMs: Int
        /// この録音で整形するか（貼り付け先が AI で省いた回は false が入っている）
        let formatEnabled: Bool
        /// 貼り付け先が AI（`AIDestination`）だったので整形を省いた回か（ログの表記用）
        let formatSkippedForAI: Bool
        let formatPrompt: String
        let formatModel: String
        /// 整形プリセット（standard/punctuation/clean/bullets）。サーバー統合整形・
        /// クライアント整形のどちらの経路にも渡し、整形の「削り方」を切り替える。
        let formatPresetId: String
        /// サーバー統合整形（Groq プロキシで STT と整形を 1 リクエストに）を使えるか。
        /// groq スロット × 整形 ON × ログイン済み × ハンズフリー EL 差し替えでない、が条件。
        /// 単発送信のときだけこれを見て serverFormat=true にし、後段のクライアント整形をスキップする。
        let serverFormatEligible: Bool
        /// この録音を翻訳してから貼り付けるか。常時 ON の設定か、1 回翻訳キーの押下で付け外しされる
        /// （1 回翻訳キーは録音中にも押せるので、ここだけ var）
        var translate: Bool
        /// 常時 ON の設定で翻訳しているか（1 回翻訳キーで外せるのは、キーで付けた翻訳だけにするため）
        let translateAlways: Bool
        /// 翻訳エンジンと出力言語（録音開始時に固定。録音中に設定を変えても進行中の録音は変わらない）
        let translateEngine: DictationTranslationEngine
        let translateTarget: String
        /// この録音で撮ったスクリーンショット。撮影キーを初めて押したときに作る（撮らない録音は nil のまま）
        var screenshots: ScreenshotSession? = nil
    }

    /// 判定に使う 1 回翻訳キー。macOS 26 未満は翻訳できないので空（＝押しても何も起きない）にする
    private var translateOnceKey: [String] {
        DictationTranslation.effectiveTranslateOnceKey(
            config.translateOnceKey, supported: DictationTranslation.isSupported)
    }

    /// 録音中に 1 回翻訳キーが押された。押すたびにこの録音の翻訳を付け外しし、HUD の印も合わせる
    /// （押し間違えたときに取り消せるように。常時 ON の翻訳はここでは外さない）
    private func toggleTranslateOnce() {
        guard var context = recordContext else { return }
        let next = DictationTranslation.toggledTranslate(current: context.translate, alwaysOn: context.translateAlways)
        guard next != context.translate else { return }
        context.translate = next
        recordContext = context
        let gen = DiagnosticText.gen(recordingGeneration)
        if next {
            ActionLog.shared.write("app", "[翻訳] gen=\(gen) 1回翻訳キー(録音中)")
            prepareTranslation(for: context)
        } else {
            ActionLog.shared.write("app", "[翻訳] gen=\(gen) 1回翻訳キーで取り消し(録音中)")
            hud.setTranslateBadge("")
        }
    }

    /// 翻訳する録音の下準備（HUD の印と、Apple 翻訳セッションの温め）。録音経路は待たせない
    private func prepareTranslation(for context: RecordContext) {
        guard context.translate else { return }
        hud.setTranslateBadge(DictationTranslation.badge(for: context.translateTarget))
        if #available(macOS 26.0, *) {
            let translator = dictationTranslator(engine: context.translateEngine, target: context.translateTarget)
            Task { await translator.prepare() }
        }
    }

    // MARK: - スクリーンショット添付

    /// 録音中に撮影キーが押された。押した時点を印の位置として控え、録音をハンズフリーに固定する
    /// （範囲を選ぶ間に録音キーを離しても止まらないように。もう一度録音キーを押すと確定）
    private func armScreenshot() {
        guard var context = recordContext else { return }
        let session: ScreenshotSession
        if let existing = context.screenshots {
            session = existing
        } else {
            session = ScreenshotSession()
            context.screenshots = session
            recordContext = context
        }
        // 撮影中（範囲選択中）の再押下は無視する
        guard !session.isBusy else { return }
        if recordingEffectiveMode != .toggle {
            // 2 打目待ちの保留も解く（解かないと保留の期限切れで録音が確定してしまう）
            pendingFinishTask?.cancel()
            pendingFinishTask = nil
            pendingDoubleTap = nil
            recordingEffectiveMode = .toggle
            emitState()
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - recordingStartedAt
        session.arm(ScreenshotAttach.ShotMark(elapsed: elapsed, liveText: hud.model.liveText))
        hud.setScreenshotCount(session.visibleCount)
        ActionLog.shared.write(
            "app", "[撮影] gen=\(DiagnosticText.gen(recordingGeneration)) 撮影キー 押下 \(secText(elapsed))s")
    }

    /// 撮影キーが離された。標準の範囲選択でスクリーンショットを撮る（押した瞬間に始めないのは、
    /// ⌃ を押したまま選ぶとクリップボード行きになる等、修飾キーが選択操作に干渉するため）
    private func startScreenshotCapture(_ session: ScreenshotSession, shot: ScreenshotSession.Shot) {
        let generation = recordingGeneration
        let gen = DiagnosticText.gen(generation)
        // 画面収録の許可は撮るときだけ確かめる（初回起動では要求しない）
        guard CGPreflightScreenCaptureAccess() else {
            session.finish(shot, capture: nil)
            hud.setScreenshotCount(session.visibleCount)
            ActionLog.shared.write("app", "[撮影] gen=\(gen) 画面収録の許可なし")
            _ = CGRequestScreenCaptureAccess()
            hud.notice("画面収録の許可が必要です。システム設定で voicekey を許可してから voicekey を再起動してください",
                       isError: true)
            return
        }
        session.markCapturing(shot)
        ActionLog.shared.write("app", "[撮影] gen=\(gen) 範囲選択を開始")
        Task { [weak self] in
            let capture = await ScreenshotSession.captureInteractively()
            session.finish(shot, capture: capture)
            ActionLog.shared.write("app", "[撮影] gen=\(gen) " + (capture.map { "撮影 \($0.png.count) バイト" } ?? "取消"))
            // 録音が続いている間だけピルの枚数を直す（確定後のピルは変換中の表示）
            guard let self, self.recordingGeneration == generation, self.recordingSlot != nil else { return }
            self.hud.setScreenshotCount(session.visibleCount)
        }
    }

    /// 撮影が終わるまで待ってから、撮れた画像のある記録を返す（1 枚も無ければ nil）
    ///
    /// 範囲選択は人の操作で長くかかりうるので、待つ間は文字起こしの見張りを止め、待ち終えたら張り直す。
    private func settledScreenshots(_ session: ScreenshotSession?, generation: Int, backend: Backend?) async
        -> ScreenshotSession? {
        guard let session else { return nil }
        if session.isBusy {
            let watchdog = transcribeWatchdogs.removeValue(forKey: generation)
            watchdog?.cancel()
            ActionLog.shared.write("app", "[撮影] gen=\(DiagnosticText.gen(generation)) 撮影の終わりを待つ")
            await session.waitUntilSettled()
            if watchdog != nil, !isAbandoned(generation) {
                startTranscribeWatchdog(generation: generation, backend: backend)
            }
        }
        return session.completed.isEmpty ? nil : session
    }

    /// 貼り付けの結果
    private enum PasteResult {
        case pasted
        case failed
        /// 文が空で画像も無いので、何も貼らなかった
        case nothingToPaste
    }

    /// 最終の文（と撮った画像）を前面アプリへ貼る。ストリーミング／REST の両経路の共通部分
    ///
    /// 履歴への記録・計測の記録・失敗の通知までをここで行う。Enter と実績の集計は呼び出し側。
    /// - Parameter raw: 音声認識そのままの文（整形・正規化・辞書・翻訳の前）。履歴に残し、
    ///   「AI に提案をもらう」で聞き間違いを探す材料にする。手に入らない経路は nil
    private func pasteOutput(_ output: String, raw: String? = nil, screenshots: ScreenshotSession?, generation: Int) async
        -> (result: PasteResult, target: FrontAppTracker.Snapshot) {
        // 貼り付け先アプリを貼り付け直前に再取得する（録音中に切り替えた場合は今の前面が正）
        let target = frontApp.snapshot()
        let captures = screenshots?.completed ?? []
        // 文が空で画像も無ければ何も貼らない（空の貼り付けは成功扱いになり、Enter だけが送られてしまう）
        if ScreenshotAttach.isNothingToPaste(text: output, imageCount: captures.count) {
            ActionLog.shared.write(
                "app", "[貼付] gen=\(DiagnosticText.gen(generation)) 最終の文が空のため貼り付けと Enter をしない")
            timelines[generation]?.outcome = DictationTimeline.Outcome.emptyAfterCleanup
            return (.nothingToPaste, target)
        }
        // 整形・翻訳で印が崩れていたら置き直す（画像が無ければ素通し）
        let text: String
        if let screenshots, !captures.isEmpty {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            text = trimmed.isEmpty ? "" : screenshots.ensureMarkers(in: output)
        } else {
            text = output
        }
        // 貼り付けに失敗しても履歴から救出できるよう、貼り付け前に記録する（履歴保存 OFF はスキップ）。
        // 画像は保存しない（印入りの文だけ）
        if config.historyEnabled, !text.isEmpty {
            history.add(text, raw: raw, appBundleID: target.bundleID, appName: target.name)
        }
        let pasteStart = ProcessInfo.processInfo.systemUptime
        let pasted: Bool
        if let screenshots, !captures.isEmpty {
            let items = screenshots.pasteItems(text: text, terminal: ScreenshotAttach.isTerminal(bundleID: target.bundleID))
            pasted = await Paster.pasteSequence(items, fallbackText: text, logGeneration: generation)
        } else {
            pasted = await Paster.paste(text, logGeneration: generation)
        }
        let pastedAt = ProcessInfo.processInfo.systemUptime
        timelines[generation]?.pasteMs = Int((pastedAt - pasteStart) * 1000)
        timelines[generation]?.pastedAt = pastedAt
        timelines[generation]?.characters = text.count
        timelines[generation]?.targetBundleID = target.bundleID
        timelines[generation]?.outcome = pasted
            ? DictationTimeline.Outcome.pasted : DictationTimeline.Outcome.pasteFailed
        // 結果はクリップボードに残してあるので、手で貼るよう知らせる
        if !pasted, !isAbandoned(generation) { hud.notice(Self.pasteFailedNotice, isError: true) }
        return (pasted ? .pasted : .failed, target)
    }

    /// 文が取れなかった録音（無音・短すぎ・空の結果）でも、撮った画像があれば画像だけ貼る。
    /// 撮影ゼロ枚なら何もしない（今の経路を変えない）
    private func pasteScreenshotsOnly(
        context: RecordContext?, generation: Int, autoEnter: Bool, delayMs: Int
    ) async {
        guard context?.screenshots != nil else { return }
        guard let shots = await settledScreenshots(
            context?.screenshots, generation: generation, backend: context?.transcriber?.backend) else { return }
        if discardIfAbandoned(generation) { return }
        let (result, _) = await pasteOutput("", screenshots: shots, generation: generation)
        // 入っていないのに Enter を送ると入力欄の別の内容を送信しかねないので、貼れたときだけ送る
        if autoEnter, result == .pasted {
            try? await Task.sleep(for: .milliseconds(max(0, delayMs)))
            if !isAbandoned(generation), !(await Paster.pressEnter(logGeneration: generation)) {
                hud.notice(Self.enterFailedNotice, isError: true)
            }
        }
    }

    private func beginRecording(
        slotId: Int, autoEnter: Bool, effectiveMode: HotkeyMode = .hold, translateOnce: Bool = false,
        event: HotkeyEventTime? = nil
    ) {
        guard recordingSlot == nil else { return }
        // ログ用: メインで押下を受け取った時刻（行の書き出しは録音を仕掛けた後に回す）
        let handledAt = ProcessInfo.processInfo.systemUptime
        // 直前の録音開始がタイムアウトした（audio-control キューが詰まっている）間は、
        // 新しい録音要求を積まずにその場で断る。死んだキューにジョブを積み上げても
        // 全部まとめて刺さるだけで、復帰したときに古い要求が一斉に走って事故になる
        guard !audioQueueStalled else {
            log.notice("オーディオシステムの復帰待ちのため録音を開始しません")
            ActionLog.shared.write("audio", "録音開始を拒否（オーディオキューの復帰待ち）")
            // 録音に入らなかった押下も [計測] に 1 行残す（世代は進めていないので gen=-）
            let rejectedSlot = config.slot(slotId)
            var rejected = DictationTimeline(
                generation: 0, slot: slotId, backend: rejectedSlot.backend.rawValue, model: rejectedSlot.model,
                pressedAt: hotkeyEventUptime(event, handledAt: handledAt) ?? handledAt)
            rejected.outcome = DictationTimeline.Outcome.rejectedStalled
            ActionLog.shared.write("metrics", rejected.summaryLine())
            hud.notice("オーディオシステムの復帰を待っています")
            return
        }
        // --- 最優先経路: マイクの IO 開始を他の処理（HUD 描画・アイコン取得・WebSocket 開始等）より先に仕込む ---
        // AudioOutputUnitStart は制御キュー（別スレッド）で走るため、先にキューへ投入して
        // 後続の HUD 表示・前面アプリ取得・ライブ接続開始をその裏で進める。
        // 見張り・timelines・recordContext・failsafe などの状態はすべて stream.start() より前に整える
        // （Keychain 未キャッシュ時に stream.start() 内の子プロセス待機でメインの実行ループが回り、
        // 離鍵や開始完了が割り込み得るため）。
        let slot = config.slot(slotId)
        recordingSlot = slotId
        // この録音の世代。ライブ系のコールバックはこれを捕まえて、前の録音のぶんを捨てる
        recordingGeneration &+= 1
        let generation = recordingGeneration
        recordingEffectiveMode = effectiveMode
        self.autoEnter = autoEnter
        recordingStartedAt = ProcessInfo.processInfo.systemUptime

        // 設定された入力デバイスと世代を反映（変更がなければ recorder 側では何もしない）
        recorder.inputDeviceUID = config.inputDeviceUID
        recorder.logGeneration = generation

        // ライブ系バックエンド（Soniox / OpenAI ライブ / ローカル）かつストリーミング有効なら、
        // 先にインスタンス生成と chunkHandler 登録だけ済ませる（recorder.start() がキュー投入前に
        // chunkHandler を claim するため）。実際の接続開始（stream.start()）は録音状態を揃え終えた
        // 一番後ろに回す。全ライブ実装は接続前に届いたチャンクを pending へ退避するため取りこぼしは
        // 起きず、開始できなかったときはこの録音ぶんの claim だけ無効化する。
        let liveStream: (any LiveTranscribing)?
        if config.streamingEnabled {
            liveStream = Self.makeLiveTranscriber(
                backend: slot.backend, model: slot.model, language: config.language, prompt: slot.prompt,
                terms: hintTerms(for: slot.backend))
            if let stream = liveStream {
                recorder.chunkHandler = { [weak stream] chunk in stream?.send(chunk) }
            }
        } else {
            liveStream = nil
        }

        // マイク起動を最優先で仕掛ける（UI・プリウォーム・Keychain 読み等で録音開始を遅らせない）
        let startRequestedAt = ProcessInfo.processInfo.systemUptime
        let chunkClaim = recorder.start { [weak self] failure in
            // 成功・失敗どちらでもメインへ返す。ウォッチドッグを止めるために
            // 「返ってきた」こと自体を知る必要がある（成功時の遅延は増やさない＝
            // 録音はこの時点で既に走っており、後片付けの通知にすぎない）
            DispatchQueue.main.async {
                self?.handleRecordStartResult(
                    failure, slotId: slotId, generation: generation, requestedAt: startRequestedAt)
            }
        }

        // 録音開始が返ってこない（HAL のブロックで audio-control キューごと詰まる）ケースを
        // 見張る。ブロックそのものは防げないので、待たずに知らせて待機へ戻すのが役目。
        // recorder.start() の直後（stream.start() 等で実行ループが回り得る処理より前）に張る
        pendingStartGeneration = generation
        recordStartWatchdog?.cancel()
        recordStartWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(StallPolicy.recordStartTimeout))
            guard let self, !Task.isCancelled else { return }
            self.abortStalledRecordStart(slotId: slotId, generation: generation)
        }

        // --- ここからは制御キューが IO 開始を進めている裏で実行される ---

        // 貼り付け先アプリのアイコンとスナップショットを 1 回の取得で済ませ、HUD と AI 宛て判定に使う
        // （emitState 前にアイコンを設定する元の順序は維持）
        let frontInfo = frontApp.snapshotAndIcon()
        hud.setAppIcon(frontInfo.icon)
        emitState()

        // 操作音・メディアダッキングを撃ちっぱなしで開始（各々専用キューへ非同期投入）
        if config.soundEffectsEnabled { SoundFX.shared.play(.start) }
        if config.duckMediaEnabled { MediaDucker.duck() }

        log.info("録音開始 (スロット\(slotId), \(slot.backend.rawValue, privacy: .public)\(autoEnter ? ", auto_enter" : "", privacy: .public))")
        ActionLog.shared.write(
            "app",
            "ホットキー押下 slot=\(slotId) mode=\(effectiveMode.rawValue) backend=\(slot.backend.rawValue) model=\(slot.model)"
        )

        // ハンズフリー(toggle 実効)で groq スロットのときは、この録音の処理エンジンだけ内部で
        // ElevenLabs(scribe_v1) に差し替える（長時間録音の精度対策。保存値 groq は変えない）。
        // それ以外（hold 実効・groq 以外）は選択中スロットの transcriber をそのまま使う。
        // ElevenLabs のキーが無い人（新規インストールで Groq だけ入れた人など）に差し替えると
        // 「ElevenLabs のキーが未設定」で失敗するので、キーがあると分かっているときだけ差し替える。
        // 判定はキャッシュと環境変数だけを見る（録音開始前に Keychain・子プロセスを待たない）。
        let wantsHandsfreeEL = effectiveMode == .toggle && slot.backend == .groq
        let usesHandsfreeEL = wantsHandsfreeEL && Keychain.isApiKeyKnown(for: .elevenlabs)
        let activeTranscriber = usesHandsfreeEL ? handsfreeTranscriber : transcribers[slotId]
        if usesHandsfreeEL {
            log.info("ハンズフリー: 内部エンジン切替 (groq→elevenlabs)")
        } else if wantsHandsfreeEL {
            log.info("ハンズフリー: ElevenLabs のキーが未確認のため groq のまま処理")
            // まだ読んでいないだけかもしれないので裏で一度読み、あれば次の録音から差し替える
            Self.warmHandsfreeELKey()
        }
        // この録音の計測を始める（押下の起点は CGEvent の実時刻。読めなければメインでの受信時刻）
        timelines[generation] = DictationTimeline(
            generation: generation, slot: slotId,
            backend: activeTranscriber?.backend.rawValue ?? slot.backend.rawValue,
            model: activeTranscriber?.model ?? slot.model,
            pressedAt: hotkeyEventUptime(event, handledAt: handledAt) ?? handledAt)
        // 出し損ねた計測（停止コールバックが返らなかった等）が溜まり続けないよう古いものから捨てる
        if timelines.count > 20, let oldest = timelines.keys.min() { timelines.removeValue(forKey: oldest) }

        // オンボーディング体験（整形ステップ）中はスロット設定に関わらず整形を強制 ON にする。
        let slotFormatEnabled = practiceFormatOverride || slot.formatEnabled
        // 貼り付け先が AI（Claude・ChatGPT・ターミナル等）なら、この録音の整形を省く
        // （AI は言いよどみ入りでも理解できる。Groq の往復ぶん速く・安くなる）。
        // 判定は録音開始時の最前面アプリで行い、スナップショット（RecordContext）に載せる＝
        // 貼り付け直前に問い合わせて待ち時間を足さない。前面アプリは既に取得済みのスナップショットを使う。
        // 整形体験中は voicekey 自身が前面（判定先が直前のアプリになる）なので省かない
        let checksAIDestination = slotFormatEnabled && !practiceFormatOverride && config.skipFormatForAI
        let formatTarget = checksAIDestination ? frontInfo.snapshot : nil
        let skipsFormatForAI = checksAIDestination && AIDestination.shouldSkipFormat(
            formatEnabled: slotFormatEnabled, skipForAIEnabled: config.skipFormatForAI,
            bundleID: formatTarget?.bundleID)
        let effectiveFormatEnabled = slotFormatEnabled && !skipsFormatForAI
        if skipsFormatForAI { timelines[generation]?.formatSkipNote = AIDestination.skippedLabel }

        // サーバー統合整形（Groq プロキシで STT と整形を 1 リクエストに）が使えるか。
        // 条件: activeTranscriber が groq（＝ハンズフリー EL 差し替えなら backend が .elevenlabs に
        // なるので自動的に除外される）× 整形 ON × ログイン済み。単発送信のときだけ発動する。
        let serverFormatEligible = activeTranscriber?.backend == .groq
            && effectiveFormatEnabled
            && BackendClient.isLoggedIn

        // 録音開始時点の transcriber（プロバイダー）と処理フラグを不変スナップショット化する。
        // 設定 hot-reload やスロット変更が録音中〜処理開始に挟まっても開始時の設定で完遂する
        recordContext = RecordContext(
            transcriber: activeTranscriber,
            recordingSaveBackend: config.saveRecentRecordings ? (activeTranscriber?.backend ?? slot.backend) : nil,
            vadEnabled: config.vadEnabled,
            splitEnabled: config.splitParallelEnabled,
            autoEnterDelayMs: config.autoEnterDelayMs,
            formatEnabled: effectiveFormatEnabled,
            formatSkippedForAI: skipsFormatForAI,
            formatPrompt: config.autoFormatPrompt,
            formatModel: config.formatModel,
            formatPresetId: slot.formatPresetId,
            serverFormatEligible: serverFormatEligible,
            translate: DictationTranslation.shouldTranslate(
                alwaysOn: DictationTranslation.isEnabled, translateOnce: translateOnce,
                supported: DictationTranslation.isSupported),
            translateAlways: DictationTranslation.isEnabled,
            translateEngine: DictationTranslation.engine,
            translateTarget: DictationTranslation.targetLanguage
        )

        // マイク許可が外れていると無音のまま録音が進む。TCC への問い合わせを録音経路に
        // 載せないよう、録音を仕掛けた後に別キューで確かめる（許可済みなら何も書かない）
        DispatchQueue.global(qos: .utility).async {
            let status = AVCaptureDevice.authorizationStatus(for: .audio)
            guard status != .authorized else { return }
            ActionLog.shared.write(
                "audio", "[録音] gen=\(DiagnosticText.gen(generation)) マイク許可が未付与 status=\(status.rawValue)")
        }

        // 録音中に TLS 接続を事前確立して、停止後の初回 API 往復を短縮（切替時は EL 側を温める）
        activeTranscriber?.prewarm()
        // 整形が有効なら整形 LLM への接続も録音中に温めておく
        if effectiveFormatEnabled {
            formatter.prewarm()
        }
        // AI 宛てで整形を省いた回は理由を残す（アプリ名・bundle ID だけ。本文は出さない）。
        // ログの書き出しは非同期だが、念のため録音を仕掛けた後に回す
        if skipsFormatForAI {
            ActionLog.shared.write(
                "app",
                "[整形] gen=\(DiagnosticText.gen(generation)) 整形=省略(AI 宛て) "
                    + "app=\(formatTarget?.name ?? "-") bundle=\(formatTarget?.bundleID ?? "-")")
        }
        // 翻訳する録音なら翻訳セッションも録音中に温める（初回のモデルロードを隠す）。
        // 訳さないときは何も生成しない＝他バックエンドのクリティカルパスに一切足さない。
        if let recordContext { prepareTranslation(for: recordContext) }

        logHotkey("押下", slot: slotId, generation: generation, event: event, handledAt: handledAt)

        // 録音時間の上限（release 取りこぼし等での永久録音を防ぐ保険）
        failsafeTask?.cancel()
        failsafeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(kMaxRecordingSec))
            guard let self, !Task.isCancelled, self.recordingSlot != nil else { return }
            log.warning("録音時間が上限に達したため自動停止します")
            self.hud.notice("録音時間の上限に達したため停止しました", isError: true)
            self.finishRecording()
        }

        // ライブ文字起こしのコールバック結線と接続開始。
        // 見張り・timelines・recordContext・failsafe を揃え終えた最後に呼ぶ。
        // 鍵は起動時・設定変更時に先読みしているが、キャッシュ未ヒット時に Keychain 読みの
        // 子プロセス待機でメインの実行ループが回っても、割り込んだ離鍵や開始完了が不完全な状態を
        // 見ないようにするため。戻り後に世代・スロットが変わっていれば即キャンセルする。
        if let stream = liveStream {
            // personal（個人用最速版）: ストリーミングの暫定（interim）テキストを HUD に
            // ライブ字幕として逐次表示する（喋りながら見せる）。onInterim は URLSession の
            // 受信キューから来るためメインへホップする。確定入力（貼付）は従来どおり。
            if EmbeddedKeys.isPersonal {
                // 数字正規化の設定を録音開始時にスナップショット（確定入力と同じ規則・保護リストを
                // 字幕にも効かせる）。captured な不変値なので受信キューから直接読んでも thread-safe。
                let numEnabled = config.numeralNormalizeEnabled
                let numCounter = config.numeralConvertCounter
                let numProtect = Set(config.numeralProtectWords)
                let symEnabled = config.symbolRemovalEnabled
                let symKeep = config.symbolKeepGroups
                stream.onInterim = { [weak self] text in
                    // ライブ字幕にも確定入力と同じ数字正規化（漢数字/全角→半角アラビア）をかけて、
                    // 「喋っている最中は漢数字→確定で半角に変わる」チラつき（不一致）を無くす。
                    // NumeralNormalizer は純関数なので受信キューから直接呼んで描画直前に一枚噛ませる。
                    let normalized = SymbolFilter.filter(
                        NumeralNormalizer.normalize(
                            text, enabled: numEnabled, convertCounter: numCounter, protectWords: numProtect),
                        enabled: symEnabled, keepGroups: symKeep)
                    DispatchQueue.main.async {
                        // 前の録音の遅れて届いた更新は捨てる（新しいピルに前回の文字を残さない）
                        guard let self, self.recordingGeneration == generation else { return }
                        self.hud.setLiveText(normalized)
                    }
                }
            }
            // ローカル（Apple）は初回だけ言語モデルのダウンロードが走る。無言で固まって
            // 見えないよう進捗を出す（導入済みなら一度も呼ばれない）。
            // **通知（notice）ではなくピルの中に出す**。通知はピルを丸ごと置き換えるので、
            // 進捗が来るたびに録音表示が消えてしまう（ユーザー指摘の再発源）。
            if #available(macOS 26.0, *), let local = stream as? LocalSpeechTranscriber {
                local.onAssetProgress = { [weak self] message in
                    DispatchQueue.main.async {
                        guard let self, self.recordingGeneration == generation else { return }
                        self.hud.setLiveText(message)
                    }
                }
            }
            stream.sessionLog?.generation = generation
            let started = stream.start()
            if started, recordingGeneration == generation, recordingSlot == slotId {
                streamer = stream
            } else {
                if started { stream.cancel() }
                // 開始できなかった・または待機中にこの録音が終わっていた場合は、
                // 自分が引き取った分だけ無効化する（前の録音の停止フラッシュや次の録音には触らない）
                recorder.cancelChunkClaim(chunkClaim)
            }
        }
    }

    // MARK: - ハング対策（録音開始・文字起こしのウォッチドッグ）

    /// 録音開始の結果を受け取る（メインスレッド）。
    ///
    /// ウォッチドッグを止め、詰まり判定を解除してから、失敗なら録音セッションを畳む。
    /// ウォッチドッグが先に発火して打ち切った世代の完了は**捨てる**（UI を触らない）。
    private func handleRecordStartResult(
        _ failure: AudioRecorder.StartFailure?, slotId: Int, generation: Int, requestedAt: TimeInterval
    ) {
        // 返ってきた＝キューは生きている。見張りを解く。
        // ただし見張っているのがこの世代のときだけ（古い録音の開始完了が遅れて届いたときに、
        // 次の録音の見張りまで解いてしまうと、その録音が詰まっても誰も気付けなくなる）
        if StallPolicy.startCompletionDisarms(pendingGeneration: pendingStartGeneration, completedGeneration: generation) {
            pendingStartGeneration = nil
            let watchdog = recordStartWatchdog
            recordStartWatchdog = nil
            watchdog?.cancel()
        }

        guard recordingGeneration == generation, recordingSlot == slotId else {
            // 打ち切ったあとにブロックが解けて遅れて届いた完了。ここで UI を触ると
            // 待機に戻したピルに古い録音の通知が出る
            ActionLog.shared.write("audio", "遅れて届いた録音開始完了を破棄 gen=\(generation)")
            // 短いタップでは開始の完了より先に離鍵して録音セッションが畳まれている。失敗を黙って
            // 捨てると何も起きないまま終わるので、通知だけは出す（状態には触らない）。
            // 別の録音がもう始まっているときは出さない（通知が録音中の表示を数秒隠してしまう）
            if let failure, recordingSlot == nil, StallPolicy.lateStartFailureNotifies(
                timedOutGeneration: startTimedOutGeneration, failedGeneration: generation) {
                ActionLog.shared.write(
                    "audio", "[録音] gen=\(DiagnosticText.gen(generation)) 開始失敗（離鍵後に判明） 種別=\(failure)")
                hud.notice(failure.noticeText, isError: true)
            }
            return
        }
        guard let failure else { return }
        ActionLog.shared.write(
            "audio",
            "[録音] gen=\(DiagnosticText.gen(generation)) 開始失敗 "
                + "要求→失敗=\(DiagnosticText.ms(from: requestedAt, to: ProcessInfo.processInfo.systemUptime)) "
                + "種別=\(failure)")
        emitTimeline(generation, outcome: DictationTimeline.Outcome.recordStartFailed)
        // ストリーミングセッションも後始末する（残すと次の録音のチャンクが
        // 旧 WS に流れ、別バックエンドの録音に Deepgram の結果が混ざる）
        streamer?.cancel()
        streamer = nil
        recordContext = nil
        recorder.chunkHandler = nil
        recordingSlot = nil
        // 録音中にだけ意味を持つ状態も畳む（abortStalledRecordStart と同じ後始末）。
        // 以前はここが抜けていて、開始に失敗するとメディア音量が下がったまま戻らなかった
        autoEnter = false
        pendingFinishTask?.cancel()
        pendingFinishTask = nil
        pendingDoubleTap = nil
        failsafeTask?.cancel()
        MediaDucker.restore()
        // 世代を進めて、遅れて届くチャンク・進捗を捨てる
        recordingGeneration &+= 1
        emitState()
        hud.notice(failure.noticeText, isError: true)
    }

    /// 録音開始が期限内に返ってこなかった。録音セッションを畳んで待機へ戻す。
    ///
    /// ここでやるのは通知と状態復帰、そしてキューが生き返るのを待つこと
    /// （`waitForAudioQueueRecovery`）。**デバイスの再列挙はしないし、エンジンの作り直しも
    /// ループでは絶対にしない**（HAL をループで叩くと coreaudiod ごと巻き込んで Mac 全体の
    /// オーディオが死ぬ）。ただし ping が 3 秒返らなければ、上限付き（30 分に 3 回）で
    /// アプリを再起動する＝ユーザーが手でやっていたことの自動化。
    private func abortStalledRecordStart(slotId: Int, generation: Int) {
        // 開始完了を受け取っていれば見張りは役目を終えている（＝何もしない）
        guard pendingStartGeneration == generation else { return }
        pendingStartGeneration = nil
        startTimedOutGeneration = generation
        recordStartWatchdog?.cancel()
        recordStartWatchdog = nil

        log.notice("""
            録音開始タイムアウト slot=\(slotId, privacy: .public) \
            上限=\(secText(StallPolicy.recordStartTimeout), privacy: .public)s
            """)
        ActionLog.shared.write(
            "audio",
            "録音開始タイムアウト slot=\(slotId) gen=\(generation) 上限=\(secText(StallPolicy.recordStartTimeout))s"
        )
        // 制御キューが詰まっている。復帰を確認できるまで新しい録音要求を積まない
        audioQueueStalled = true
        waitForAudioQueueRecovery()

        let message = "オーディオシステムが応答しません"
        guard recordingGeneration == generation, recordingSlot == slotId else {
            // 短いタップでは開始完了より先に離鍵が来る＝もう「変換中」に入っている。
            // 音声が入っていないのは確定しているので、上限（60 秒）を待たずに畳む
            abortStalledTranscription(
                generation: generation, timeout: StallPolicy.recordStartTimeout, notice: message)
            return
        }

        emitTimeline(generation, outcome: DictationTimeline.Outcome.recordStartTimeout)
        streamer?.cancel()
        streamer = nil
        recordContext = nil
        recorder.chunkHandler = nil
        recordingSlot = nil
        // 詰まっている start が後から成功すると、誰も止めないままマイクが点きっぱなしになり、
        // 次の押下の start も「録音中」で素通りする。stop を 1 つだけ積んでおく（制御キューは FIFO
        // なので start の直後に走る。音声は捨てる。積むだけで待たない・再試行もしない）
        recorder.stop { _ in }
        autoEnter = false
        pendingFinishTask?.cancel()
        pendingFinishTask = nil
        pendingDoubleTap = nil
        failsafeTask?.cancel()
        // 録音中に下げたメディア音量を戻す（畳む経路では必ず戻す）
        MediaDucker.restore()
        // 世代を進めて、遅れて届く開始完了・チャンク・進捗を全部捨てる
        recordingGeneration &+= 1
        emitState()
        hud.notice(message, isError: true)
    }

    /// 詰まった制御キューへ ping を 1 つ積み、実行されたら詰まり判定を解除する。
    /// ここでは待たない（ping が走るのはキューが動き出したとき＝それが復帰の証拠）。
    ///
    /// ただし ping を積むだけでは**詰まりが解けないと一生返らない**。実際 14 日分のログで
    /// 「オーディオキュー復帰」は一度も出ておらず、ユーザーはアプリを再起動するしかなかった。
    /// そこで返事を待つ見張りを張り、時間内に返らなければアプリを再起動する。
    private func waitForAudioQueueRecovery() {
        recorder.ping { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.audioQueueStalled else { return }
                self.audioQueueRecoveryWatchdog?.cancel()
                self.audioQueueRecoveryWatchdog = nil
                self.audioQueueStalled = false
                log.notice("オーディオキューが復帰しました")
                ActionLog.shared.write("audio", "オーディオキュー復帰")
            }
        }
        audioQueueRecoveryWatchdog?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.audioQueueStalled else { return }
            self.relaunchForStalledAudio()
        }
        audioQueueRecoveryWatchdog = watchdog
        DispatchQueue.main.asyncAfter(
            deadline: .now() + StallPolicy.audioQueueRecoveryTimeout, execute: watchdog
        )
    }

    /// ping が返らない＝制御キューが詰まったまま。アプリを再起動して復帰する（メイン）。
    ///
    /// 作り直しではなく**プロセスの再起動**なのは、詰まっている AVAudioEngine を
    /// プロセス内で始末する手段が無いため（2026-09-22 の実測。詳細は StallPolicy 冒頭）。
    /// 上限に達していたら再起動せず、ユーザーに伝えて待機へ戻る（再起動ループを作らない）。
    private func relaunchForStalledAudio() {
        audioQueueRecoveryWatchdog = nil
        let now = Date.timeIntervalSinceReferenceDate
        var ledger = StallPolicy.prunedRelaunchTimes(Self.stallRelaunchLedger, now: now)
        guard StallPolicy.shouldRelaunchForStall(relaunchTimes: ledger, now: now) else {
            log.warning("オーディオ停止からの自動再起動が上限に達しました")
            ActionLog.shared.write("audio", "自動再起動の上限に達したため再起動しません")
            hud.notice("オーディオが復帰しません。Mac の再起動が必要です", isError: true)
            return
        }

        ledger.append(now)
        Self.stallRelaunchLedger = ledger
        UserDefaults.standard.set(true, forKey: Self.stallRelaunchNoticeKey)
        log.notice("オーディオが応答しないためアプリを再起動します (\(ledger.count) 回目)")
        ActionLog.shared.write("audio", "オーディオが応答しないためアプリを再起動します (\(ledger.count) 回目)")
        ActionLog.shared.flush()
        Self.relaunchProcess()
    }

    /// 自分の代わりを起動してから終了する。
    ///
    /// `NSApp.terminate` は `applicationWillTerminate` を通すので字幕タップ等の後片付けが走るが、
    /// オーディオが詰まっている状況では戻ってこない可能性がある。1 秒で戻らなければ強制終了する
    /// （後片付けより「必ず新しいプロセスに入れ替わる」ことを優先する）。
    private static func relaunchProcess() {
        // 準備済みの更新を抱えたまま `open -n` すると、Sparkle が新しいインスタンスの起動中に .app を
        // 差し替えてしまう。その場合は Sparkle に新版で再起動させる（終了要求も Sparkle が出す）。
        // 終了が戻らないときの強制終了は従来どおり残す（Sparkle の入れ替えはプロセスが消えれば進む）
        if UpdaterController.shared.relaunchIntoPreparedUpdate() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { exit(0) }
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        // 既存の再起動経路（オンボーディングの入力監視）と同じ渡し方に揃える
        proc.arguments = ["-n", Bundle.main.bundlePath]
        try? proc.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { exit(0) }
        NSApp.terminate(nil)
    }

    /// 自動再起動の台帳（プロセスをまたいで数えるので UserDefaults に置く）
    private static let stallRelaunchLedgerKey = "audioStallRelaunchTimes"
    /// 再起動直後に「自動復帰した」と伝えるためのフラグ
    private static let stallRelaunchNoticeKey = "audioStallRelaunchNotice"

    private static var stallRelaunchLedger: [TimeInterval] {
        get { UserDefaults.standard.array(forKey: stallRelaunchLedgerKey) as? [TimeInterval] ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: stallRelaunchLedgerKey) }
    }

    /// 自動再起動で立ち上がったならユーザーに伝える（起動時に 1 度だけ）。
    private func announceStallRelaunchIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Self.stallRelaunchNoticeKey) else { return }
        defaults.removeObject(forKey: Self.stallRelaunchNoticeKey)
        ActionLog.shared.write("audio", "オーディオ停止からの自動再起動で復帰しました")
        hud.notice("オーディオの不調から自動復帰しました")
    }

    /// 待機中に制御キューの生死を確かめ続ける。
    ///
    /// 暴走はホットキーを押す前から始まっている（実例では 30 分前）。気づくのが遅れるほど
    /// CPU 1 コアとメモリを食われ続けるので、待機中も 60 秒ごとに ping を打って早く見つける。
    /// ping は dispatch のブロックを 1 つ積むだけで HAL には触らない（叩き続けない不変条件を守る）。
    private func startAudioQueueHeartbeat() {
        guard audioQueueHeartbeat == nil else { return }
        audioQueueHeartbeat = Timer.scheduledTimer(
            withTimeInterval: StallPolicy.audioQueueHeartbeatInterval, repeats: true
        ) { [weak self] _ in
            DispatchQueue.main.async { self?.pingAudioQueue() }
        }
        // 死活監視は多少遅れても困らないので、他の起床とまとめてもらい CPU を起こす回数を減らす
        audioQueueHeartbeat?.tolerance = StallPolicy.audioQueueHeartbeatInterval * 0.1
    }

    /// 待機中の ping。返事が来なければ詰まり扱いにして再起動経路へ入る。
    private func pingAudioQueue() {
        // 録音中・変換中は触らない（正常に使えている＝詰まっていない）
        guard recordingSlot == nil, !audioQueueStalled else { return }
        var answered = false
        recorder.ping {
            DispatchQueue.main.async { answered = true }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + StallPolicy.audioQueueRecoveryTimeout) {
            [weak self] in
            guard let self, self.recordingSlot == nil, !self.audioQueueStalled else { return }
            guard !answered else {
                self.audioQueueHeartbeatMisses = 0
                return
            }
            // 再起動はユーザーに見えるので、1 回の取りこぼしでは踏み切らない（2 回連続＝約 2 分）
            self.audioQueueHeartbeatMisses += 1
            ActionLog.shared.write(
                "audio", "待機中の ping が返らない (\(self.audioQueueHeartbeatMisses) 回連続)")
            guard self.audioQueueHeartbeatMisses >= 2 else { return }
            log.notice("待機中の ping が連続で返らないためオーディオの詰まりと判断しました")
            self.audioQueueStalled = true
            self.relaunchForStalledAudio()
        }
    }

    /// 文字起こしが返ってこないことを見張り始める（録音停止＝変換中に入った時点で呼ぶ）
    ///
    /// - Parameters:
    ///   - generation: この録音セッションの世代
    ///   - backend: 録音開始時に確定したバックエンド（ローカル認識だけ上限が短い）
    private func startTranscribeWatchdog(generation: Int, backend: Backend?) {
        let timeout = StallPolicy.transcribeTimeout(for: backend)
        transcribeWatchdogs[generation]?.cancel()
        transcribeWatchdogs[generation] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard let self, !Task.isCancelled else { return }
            self.abortStalledTranscription(generation: generation, timeout: timeout)
        }
    }

    /// 文字起こしが期限内に返ってこなかった。変換中を解いて待機へ戻す。
    /// - Parameter notice: HUD に出す文言（録音開始の詰まり由来のときは原因に合わせて差し替える）
    private func abortStalledTranscription(
        generation: Int, timeout: TimeInterval, notice: String = "文字起こしが応答しません"
    ) {
        // 既に完了していれば台帳から消えている（＝二重に片付けない）
        guard let watchdog = transcribeWatchdogs.removeValue(forKey: generation) else { return }
        // 録音開始の詰まりから呼ばれたときは、まだ眠っている見張りをここで解く
        watchdog.cancel()

        log.notice("""
            文字起こしタイムアウト gen=\(generation, privacy: .public) \
            上限=\(secText(timeout), privacy: .public)s
            """)
        ActionLog.shared.write(
            "transcriber", "文字起こしタイムアウト gen=\(generation) 上限=\(secText(timeout))s"
        )

        // 処理タスクへ渡る前に打ち切ったときだけ出る（渡った後はタスク側が「打ち切り」で出す）
        emitTimeline(generation, outcome: DictationTimeline.Outcome.abandonedTimeout)
        // この世代の結果は以後どこに届いても捨てる（貼り付けない・UI を触らない）
        abandonedSessions.abandon(generation)
        outstanding = max(0, outstanding - 1)
        // 詰まったタスクがチェーンの末尾なら鎖を切る。切らないと次以降の録音が
        // 永久に「前のタスク待ち」になって、全部が同じハングに巻き込まれる
        if pipelineTailGeneration == generation {
            pipelineTail = nil
        }
        emitState()
        hud.notice(notice, isError: true)
    }

    /// この世代の結果を今も受け取ってよいか（打ち切り済みなら false＝捨てる）
    private func isAbandoned(_ generation: Int) -> Bool {
        abandonedSessions.contains(generation)
    }

    // MARK: - LLM モデルの自動差し替え

    /// 提供終了で差し替えたモデルを ConfigStore の写しへ反映し、通知を出す
    ///
    /// 正本（UserDefaults）は差し替え時に書き換え済み。整形は録音ごとに `config.formatModel` を
    /// 読むので、写しを直さないと次の録音も古いモデルで失敗する。
    private func applyModelReplacement(_ replacement: LLMModelReplacement) {
        switch replacement.setting {
        case .formatting: config.formatModel = replacement.newModel
        case .dictationGroq: config.translateInputGroqModel = replacement.newModel
        case .captionGroq: config.captionGroqModel = replacement.newModel
        case .captionGemini: config.captionGeminiModel = replacement.newModel
        }
        hud.notice(replacement.noticeText)
    }

    /// 打ち切り済みなら結果を捨てた記録を残して true（呼び出し側は貼り付けずに戻る）。
    /// 整形・翻訳の await の後にも見るため（確定直後だけ見ていると、その後の待ちの間に
    /// 打ち切られた入力が、ユーザーが別の作業を始めた後に貼られていた）
    private func discardIfAbandoned(_ generation: Int) -> Bool {
        guard isAbandoned(generation) else { return false }
        ActionLog.shared.write("app", "打ち切り済みセッションの確定文字を破棄 gen=\(generation)")
        timelines[generation]?.outcome = DictationTimeline.Outcome.abandoned
        return true
    }

    // MARK: - 翻訳して入力

    /// 「翻訳して入力」が ON なら最終テキストを訳す（OFF なら経路に一切触れない）。
    ///
    /// 訳すのは貼り付け直前の 1 回だけ。失敗したら原文をそのまま返す（テキストを失わない）。
    ///
    /// - Parameter text: 整形・数字正規化・ユーザー辞書まで済んだ最終テキスト
    /// - Returns: 貼り付けるテキストと、翻訳にかかった時間（訳さなかったときは nil。計測ログ用）
    private func translateIfEnabled(
        _ text: String, generation: Int, context: RecordContext?
    ) async -> (text: String, ms: Int?) {
        // 訳すかどうか・エンジン・出力言語は録音開始時のスナップショットで決める
        // （貼り付け直前に設定を読むと、録音中の設定変更や 1 回翻訳キーが正しく効かない）
        guard let context, context.translate, !text.isEmpty else { return (text, nil) }
        guard #available(macOS 26.0, *) else { return (text, nil) }

        let translator = dictationTranslator(engine: context.translateEngine, target: context.translateTarget)
        let started = ProcessInfo.processInfo.systemUptime
        let result = await translator.translate(text)
        let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        if result.didTranslate {
            log.info("翻訳して入力: \(context.translateEngine.rawValue, privacy: .public) → \(context.translateTarget, privacy: .public) \(elapsedMs)ms")
        } else {
            // 無言で原文が入ると「翻訳が効いていない」ことに気付けないので必ず知らせる
            log.notice("翻訳して入力に失敗したため原文を入力します: \(result.failureReason ?? "不明", privacy: .public)")
            hud.notice("翻訳できなかったため原文を入力しました", isError: true)
        }
        // 本文は出さない（エンジン・時間・成否だけ）
        ActionLog.shared.write(
            "app",
            "[翻訳] gen=\(DiagnosticText.gen(generation)) engine=\(context.translateEngine.rawValue) "
                + "target=\(context.translateTarget) \(elapsedMs)ms "
                + "結果=\(result.didTranslate ? "ok" : "失敗(\(DiagnosticText.clip(result.failureReason ?? "不明", 80)))")")
        // 翻訳 LLM は記号を足すことがあるので、訳せたときは訳文にも記号の自動削除をかける
        // 撮った画像があるときは訳文に残った `[画像N]` 等の印も避ける（崩れた印は貼る直前に置き直す）
        let hasShots = context.screenshots?.completed.isEmpty == false
        let translated = result.didTranslate
            ? ScreenshotAttach.preservingMarkers(in: result.text, active: hasShots) { segment in
                SymbolFilter.filter(
                    segment, enabled: config.symbolRemovalEnabled, keepGroups: config.symbolKeepGroups,
                    // 辞書置換でわざと入れた記号は訳文でも消さない
                    protect: config.replacements.filter { $0.enabled && !$0.from.isEmpty }.map(\.to))
            }
            : result.text
        return (translated, elapsedMs)
    }

    /// 指定の構成に合う翻訳器を返す（構成が変わらない限り使い回す）。
    /// 話す言語は Apple 翻訳の準備用の見込みにだけ使う（実際の翻訳元は入力から推定する）
    @available(macOS 26.0, *)
    private func dictationTranslator(engine: DictationTranslationEngine, target: String) -> DictationTranslator {
        let source = config.language
        let key = "\(engine.rawValue)/\(source)/\(target)"
        if key == translatorKey, let existing = translatorStorage as? DictationTranslator {
            return existing
        }
        let created = DictationTranslator(
            engine: engine, sourceLanguage: source, targetLanguage: target
        )
        translatorStorage = created
        translatorKey = key
        return created
    }

    /// ライブ（WebSocket）文字起こしのセッションをバックエンドに応じて生成する。
    /// ライブ非対応のバックエンド（groq / elevenlabs / openai / azureMAI）は nil＝REST 経路で処理する。
    /// 生成しただけでは接続しない（呼び出し側が start() の成否でフォールバックを判断する）。
    private static func makeLiveTranscriber(
        backend: Backend, model: String, language: String, prompt: String, terms: [String]
    ) -> (any LiveTranscribing)? {
        switch backend {
        case .deepgram:
            return StreamingTranscriber(model: model, language: language)
        case .openaiLive:
            return OpenAILiveTranscriber(model: model, language: language)
        case .soniox:
            return SonioxLiveTranscriber(model: model, language: language, prompt: prompt, terms: terms)
        case .appleLocal:
            // オンデバイス（SpeechAnalyzer）。macOS 26 未満では選択肢に出ないが、
            // 旧 OS に保存値が残っていた場合は nil＝REST 経路でエラー文言を出す。
            guard #available(macOS 26.0, *) else { return nil }
            return LocalSpeechTranscriber(language: language)
        case .groq, .elevenlabs, .openai, .azureMAI:
            return nil
        }
    }

    private func finishRecording(quietIfNoSpeech: Bool = false, trimTrailingSec: TimeInterval = 0) {
        guard recordingSlot != nil else { return }
        // 保留（2 打目待ち）から抜ける。保険タイマーや toggle 経由でここに来たときも
        // 保留を残さない（残すと次の押下が「2 打目」として扱われる）
        pendingFinishTask?.cancel()
        pendingFinishTask = nil
        pendingDoubleTap = nil
        // 停止の操作音・メディア音量の復元（撃ちっぱなし）。
        // restore は無条件で呼ぶ（録音中に設定を OFF にしても、下げた音量を確実に戻すため）。
        if config.soundEffectsEnabled { SoundFX.shared.play(.stop) }
        MediaDucker.restore()
        let useAutoEnter = autoEnter
        // 確定待ちはパイプライン側で行う。chunkHandler はここでは外さない（外すと stop 内の
        // フラッシュ＝離鍵直前の声がストリームに届かず、最後の 2〜3 文字が欠ける）。
        // 録音部が末尾まで送ってから外す。activeStreamer は stop の完了まで下のクロージャが保持する
        let activeStreamer = streamer
        let context = recordContext  // 録音開始時に確定した処理コンテキスト
        if let session = context?.screenshots {
            // 撮影キーを押したまま確定した 1 枚は撮らない。印の位置の割合の分母（ライブ文字・録音の長さ）を
            // ピルが変換中に変わってライブ文字が消える前に控える
            session.cancelArmed()
            session.finalLiveText = hud.model.liveText
            session.recordingSeconds = ProcessInfo.processInfo.systemUptime - recordingStartedAt
        }
        streamer = nil
        recordContext = nil
        recordingSlot = nil
        autoEnter = false
        failsafeTask?.cancel()
        outstanding += 1
        emitState()

        // 「変換中」に入った時点から見張る。停止コールバックが返らない（キューの詰まり）でも、
        // 文字起こしの確定が来ない（ローカル認識の finalization ハング）でも、ここが最後の砦
        let generation = recordingGeneration
        startTranscribeWatchdog(generation: generation, backend: context?.transcriber?.backend)
        // 離鍵を経ない確定（保険タイマー・デバイス変化）は、ここを離鍵の代わりの起点にする
        let stoppedAt = ProcessInfo.processInfo.systemUptime
        if timelines[generation] != nil, timelines[generation]?.releasedAt == nil {
            timelines[generation]?.releasedAt = stoppedAt
        }
        // 実際に録音を止めた時刻。短いタップは 2 打目待ちのぶん離鍵より遅れるので、待ちと処理を分けて見る
        timelines[generation]?.stoppedAt = stoppedAt

        recorder.stopWithStats { [weak self] samples, recordingStats in
            // audio キューから呼ばれる。メインへホップしてタスク起動
            let kept = trimTrailing(samples, seconds: trimTrailingSec)
            DispatchQueue.main.async {
                self?.noteRecordingStats(recordingStats, keptSamples: kept.count, generation: generation)
                self?.processAudio(kept, context: context, generation: generation,
                                   autoEnter: useAutoEnter, streamer: activeStreamer,
                                   quietIfNoSpeech: quietIfNoSpeech)
            }
            // 認識の開始を待たせないよう、メインへの引き渡し後に末尾を切る前の配列をそのまま渡す
            if let backend = context?.recordingSaveBackend {
                RecentRecordingStore.shared.save(samples, backend: backend)
            }
        }
    }

    // MARK: - 文字起こしパイプライン

    private func processAudio(
        _ samples: [Float], context: RecordContext?, generation: Int, autoEnter: Bool,
        streamer: (any LiveTranscribing)?, quietIfNoSpeech: Bool = false
    ) {
        // ウォッチドッグが打ち切ったあとに、ブロックが解けて遅れて届いた音声。
        // 既に待機へ戻して通知も出しているので、ここから先には一切進めない
        guard !isAbandoned(generation) else {
            ActionLog.shared.write("app", "打ち切り済みセッションの音声を破棄 gen=\(generation)")
            emitTimeline(generation, outcome: DictationTimeline.Outcome.abandoned)
            streamer?.cancel()
            taskFinished(generation: generation)
            return
        }
        // ライブ設定でなく録音開始時の snapshot だけを使う
        // （滞留中に設定が変わっても別プロバイダーへ送らないため）
        guard let context, let transcriber = context.transcriber else {
            emitTimeline(generation, outcome: DictationTimeline.Outcome.noContext)
            streamer?.cancel()
            taskFinished(generation: generation)
            return
        }
        // 計測は辞書に残したまま処理タスクが更新する。前のタスク待ちや処理中にウォッチドッグが
        // 打ち切った場合も、辞書に残っていればそちらが `[計測]` を出せる
        timelines[generation]?.autoEnter = autoEnter
        let vadEnabled = context.vadEnabled
        let splitEnabled = context.splitEnabled
        let delayMs = context.autoEnterDelayMs
        let formatEnabled = context.formatEnabled
        let formatPrompt = context.formatPrompt
        let formatModel = context.formatModel
        let formatPresetId = context.formatPresetId
        let serverFormatEligible = context.serverFormatEligible

        // 直前のタスク完了を待ってから処理する（録音順のテキスト挿入を保証）
        let previous = pipelineTail
        pipelineTailGeneration = generation
        pipelineTail = Task {
            await previous?.value
            defer { taskFinished(generation: generation) }
            // [計測] この録音の 1 行サマリ（ログ専用。return のどの経路でも必ず出る。打ち切り済みなら出さない）
            defer { emitTimeline(generation, outcome: nil) }
            // 前のタスクを待っている間に打ち切られていたら、ここから先へ進まない
            guard !isAbandoned(generation) else {
                timelines[generation]?.outcome = DictationTimeline.Outcome.abandoned
                return
            }

            // --- ストリーミング経路: ライブ（Soniox / OpenAI ライブ / ローカル）の確定テキストを受け取って貼り付け ---
            if let streamer {
                let streamStart = ProcessInfo.processInfo.systemUptime
                ActionLog.shared.write(
                    "transcriber",
                    "文字起こし要求 経路=streaming backend=\(transcriber.backend.rawValue) "
                        + "model=\(transcriber.model) 音声=\(secText(Double(samples.count) / AudioRecorder.sampleRate))s"
                )
                var streamed = await streamer.finish()
                // 終わり方（Soniox だけが区別する。他のライブ型は unknown＝従来どおりの扱い）
                let ending = streamer.ending
                let finalizedAt = ProcessInfo.processInfo.systemUptime
                timelines[generation]?.finalizedAt = finalizedAt
                timelines[generation]?.sttMs = Int((finalizedAt - streamStart) * 1000)
                // ライブ経路で終わった前提で streaming にしておき、REST / 再送へ実際に回るときだけ下で上書きする
                // （確定が空でも正常終了ならライブで終わっている）
                timelines[generation]?.route = DictationTimeline.route(
                    backend: transcriber.backend, hadStreamer: true, streamedText: true)
                // Deepgram / OpenAI ライブは動作上の ending を持たないので、ログ用の終わり方で補う
                timelines[generation]?.ending = ending == .unknown
                    ? (streamer.sessionLog?.endingLabel ?? ending.logLabel) : ending.logLabel
                ActionLog.shared.write(
                    "transcriber",
                    "文字起こし応答 経路=streaming \(streamed.count) 文字 "
                        + "\(Int((ProcessInfo.processInfo.systemUptime - streamStart) * 1000))ms"
                        + " 終わり方=\(ending.logLabel)"
                )
                // 確定待ちの最中に打ち切られていたら貼り付けない（今回の障害の実経路）
                guard !isAbandoned(generation) else {
                    ActionLog.shared.write("app", "打ち切り済みセッションの確定文字を破棄 gen=\(generation)")
                    timelines[generation]?.outcome = DictationTimeline.Outcome.abandoned
                    return
                }
                // Soniox の接続が途中で切れると、取れているのは切れるまでの前半だけ。録音全体を新しい
                // セッションへ流し直して後半も救う（既存の REST 救済と同じ再送）。再送が失敗・空なら
                // ライブで取れた分をそのまま使う（喋った内容を捨てない）
                var replayedAfterFailure = false
                if Transcriber.shouldReplayAfterLiveFailure(
                    backend: transcriber.backend, ending: ending, streamedIsEmpty: streamed.isEmpty) {
                    ActionLog.shared.write("transcriber", "ライブが途中で切れたため録音全体を再送 取れた分=\(streamed.count) 文字")
                    // 再送もタイムアウト・失敗で途中までしか取れないことがある。終わり方を受け取り、
                    // 正常に終わらなかった再送でライブ分より短い文に置き換えない
                    var replayEnding = LiveEnding.unknown
                    let replayed = try? await transcriber.transcribe(
                        samples: samples, onReplayEnding: { replayEnding = $0 })
                    let resolved = Transcriber.resolveReplay(
                        live: streamed, replayed: replayed, replayCompleted: replayEnding == .completed)
                    streamed = resolved.text
                    replayedAfterFailure = resolved.isComplete
                    if discardIfAbandoned(generation) { return }
                }
                if !streamed.isEmpty {
                    // 撮った画像があれば、撮影の終わりを待ってから整形・翻訳の前に `[画像N]` を入れる
                    let shots = await settledScreenshots(
                        context.screenshots, generation: generation, backend: transcriber.backend)
                    if discardIfAbandoned(generation) { return }
                    // 履歴に残す認識の原文（`[画像N]` の印を入れる前・整形などの前）
                    let rawTranscript = streamed
                    if let shots { streamed = shots.insertMarkers(into: streamed) }
                    // 整形が有効なら貼り付け前に LLM で整形（失敗時は原文が返る）
                    let streamFmtStart = ProcessInfo.processInfo.systemUptime
                    let formatted = formatEnabled
                        ? await formatter.format(
                            streamed, prompt: formatPrompt, model: formatModel, presetId: formatPresetId,
                            generation: generation)
                        : streamed
                    if formatEnabled {
                        timelines[generation]?.formatMs = Int((ProcessInfo.processInfo.systemUptime - streamFmtStart) * 1000)
                    }
                    // 数字表記を半角アラビア数字へ正規化してからユーザー辞書置換を適用
                    // （全角→半角・連続漢数字→算用数字。置換はその後＝正規化後テキストに効かせる）
                    // 記号の自動削除は数字の正規化の後・辞書置換の前（辞書でわざと入れた記号を消さないため）
                    // 撮った画像があるときは `[画像N]` の角かっこを消さないよう、印を避けて加工する
                    let corrected = config.applyReplacements(ScreenshotAttach.preservingMarkers(
                        in: formatted, active: shots != nil) { segment in
                        SymbolFilter.filter(
                            NumeralNormalizer.normalize(
                                segment,
                                enabled: config.numeralNormalizeEnabled,
                                convertCounter: config.numeralConvertCounter,
                                protectWords: Set(config.numeralProtectWords)
                            ),
                            enabled: config.symbolRemovalEnabled, keepGroups: config.symbolKeepGroups)
                    })
                    // 「翻訳して入力」が ON なら、この最終テキストを 1 回だけ訳す
                    // （正規化・ユーザー辞書は原文の誤認識を直すためのものなので、翻訳より前に効かせる）
                    let (output, streamTranslateMs) = await self.translateIfEnabled(corrected, generation: generation, context: context)
                    timelines[generation]?.translateMs = streamTranslateMs
                    // 整形・翻訳を待っている間に打ち切られていたら貼り付けない（打ち切った入力が後から入るのを防ぐ）
                    if discardIfAbandoned(generation) { return }
                    let (streamResult, target) = await pasteOutput(
                        output, raw: rawTranscript, screenshots: shots, generation: generation)
                    // 記号の自動削除で文が空になり画像も無い。何も貼っていないので Enter も集計もしない
                    if streamResult == .nothingToPaste { return }
                    // 貼れなかったときは結果をクリップボードに残してある（通知は pasteOutput が出す）。
                    // 入っていないのに Enter を送ると入力欄の別の内容を送信しかねないので、auto_enter も送らない
                    if streamResult == .pasted {
                        // 接続がエラー・切断で途中で壊れたときは、入ったのが途中までかもしれないと知らせる
                        // （喋った分は捨てずに貼る）。タイムアウトは確定待ちが長引いただけなので知らせない
                        // 録音全体の再送で救えたとき（再送が正常に終わったとき）は全文が入っているので知らせない
                        if case .failed(let failure) = ending, failure != .timeout, !replayedAfterFailure,
                           !isAbandoned(generation) {
                            hud.notice("接続が途中で切れたため、途中までの入力です", isError: true)
                        }
                        if autoEnter {
                            try? await Task.sleep(for: .milliseconds(max(0, delayMs)))
                            // 待っている間に打ち切られていたら Enter は送らない（別の入力欄で送信しかねない）
                            if !isAbandoned(generation), !(await Paster.pressEnter(logGeneration: generation)) {
                                hud.notice(Self.enterFailedNotice, isError: true)
                            }
                        }
                    }
                    // 実績の集計（JSON 書き出しを含む）は貼り付けに関係しないので、貼り付け・Enter の後に回す
                    stats.recordSession(
                        characters: output.count,
                        recordingSeconds: Double(samples.count) / AudioRecorder.sampleRate,
                        appBundleID: target.bundleID, appName: target.name
                    )
                    return
                }
                // サーバーが最後まで処理して空＝本当に無言（咳・短いタップ）。REST へ回すと Soniox は
                // 録音の再送になり、空振りのたびに通信と待ち時間を足すので、ここで静かに終える
                if ending == .completed {
                    ActionLog.shared.write("transcriber", "ライブの確定が空（正常終了）のため入力なし")
                    timelines[generation]?.outcome = DictationTimeline.Outcome.liveEmptyCompleted
                    await pasteScreenshotsOnly(context: context, generation: generation, autoEnter: autoEnter, delayMs: delayMs)
                    return
                }
                // 確定が空（接続失敗・無音など）→ 取得済みバッファで REST にフォールバック
                // （Soniox は Transcriber が録音全体を新しいセッションへ流し直して救う）
                log.info("ストリーミング結果が空のため REST にフォールバックします")
            }

            // --- REST 経路（従来の 正規化 → VAD → API → 貼り付け）---
            // [計測] 録音停止→貼付までを段階別に刻む。release と main の速度差の在り処を実測するため。
            // 即時入力=Deepgram はストリーミング経路（上）を通り、ここは普通入力=Groq プロキシ・
            // ハンズフリー=EL プロキシ、およびストリーミング確定が空だった時のフォールバックが通る。
            let restT0 = ProcessInfo.processInfo.systemUptime
            let duration = Double(samples.count) / AudioRecorder.sampleRate
            // ライブを張っていない録音は最初から REST 系。ライブから回ってきた録音は、実際に送る直前で決める
            if streamer == nil {
                timelines[generation]?.route = DictationTimeline.route(
                    backend: transcriber.backend, hadStreamer: false, streamedText: false)
            }
            guard duration >= kMinAudioSec else {
                log.info("録音が短すぎるためスキップ (\(String(format: "%.2f", duration))s)")
                timelines[generation]?.outcome = DictationTimeline.Outcome.tooShort
                await pasteScreenshotsOnly(context: context, generation: generation, autoEnter: autoEnter, delayMs: delayMs)
                return
            }

            // 1+2. 正規化と VAD（CPU 処理はメインスレッド外で実行される）
            guard let audio = await Self.prepareAudio(samples, vadEnabled: vadEnabled) else {
                log.info("発話が検出されなかったためスキップ")
                timelines[generation]?.outcome = DictationTimeline.Outcome.noSpeech
                // 誤タップ由来（ダブルタップ待ちの期限切れ）の無音は通知しない。
                // 打ち切り済みなら、待機に戻したピルに古い通知を出さない
                if !quietIfNoSpeech, !isAbandoned(generation) {
                    hud.notice("音声が検出されませんでした")
                }
                await pasteScreenshotsOnly(context: context, generation: generation, autoEnter: autoEnter, delayMs: delayMs)
                return
            }
            let vadMs = Int((ProcessInfo.processInfo.systemUptime - restT0) * 1000)
            timelines[generation]?.vadMs = vadMs

            // 3. API 文字起こし（長文は無音区間で分割し並列送信して待ち時間を短縮）。
            // 単発送信かつサーバー統合整形が使えるときは、STT と整形を 1 リクエストで済ませる
            // （didServerFormat=true で返る）。分割送信のときは各セグメント整形なし→結合後にクライアント整形。
            let sttStart = ProcessInfo.processInfo.systemUptime
            var text: String
            let didServerFormat: Bool
            // ここで REST（Soniox は録音全体の再送）へ実際に送ることが確定する
            timelines[generation]?.route = DictationTimeline.route(
                backend: transcriber.backend, hadStreamer: streamer != nil, streamedText: false)
            ActionLog.shared.write(
                "transcriber",
                "文字起こし要求 経路=rest backend=\(transcriber.backend.rawValue) "
                    + "model=\(transcriber.model) 音声=\(secText(Double(audio.count) / AudioRecorder.sampleRate))s"
            )
            do {
                (text, didServerFormat) = try await Self.transcribeWithOptionalSplit(
                    audio, transcriber: transcriber, splitEnabled: splitEnabled,
                    serverFormat: serverFormatEligible, presetId: formatPresetId
                )
            } catch let error as TranscriptionError {
                log.error("文字起こし失敗: \(error.message, privacy: .public)")
                // 応答本文（detail）は原因の切り分け用。HUD には出さず、この行にだけ残す
                ActionLog.shared.write(
                    "transcriber",
                    "文字起こしエラー: \(error.message)" + (error.detail.map { " 応答=\($0)" } ?? ""))
                timelines[generation]?.outcome = DictationTimeline.Outcome.transcribeFailed
                if !isAbandoned(generation) {
                    // 応答本文は message から外したので、通知文はそのまま [HUD] 行に出してよい
                    hud.notice(error.message, isError: true)
                    // HUD の通知はクリックを透過するので、入力先（設定 › API キー）は別途開いて案内する。
                    // 開くのは起動中 1 回だけ（失敗のたびに設定画面が前面に出て入力中のアプリから
                    // フォーカスを奪わないように。2 回目以降は上の HUD 通知だけ）
                    if error.needsApiKey, apiKeyPrompt.shouldAutoOpenSettings() { onNeedsApiKey?() }
                }
                return
            } catch {
                log.error("文字起こしで予期しないエラー: \(error.localizedDescription)")
                ActionLog.shared.write("transcriber", "文字起こしエラー(想定外): \(error.localizedDescription)")
                timelines[generation]?.outcome = DictationTimeline.Outcome.transcribeFailed
                if !isAbandoned(generation) { hud.notice("文字起こしに失敗しました", isError: true) }
                return
            }
            let sttMs = Int((ProcessInfo.processInfo.systemUptime - sttStart) * 1000)
            ActionLog.shared.write("transcriber", "文字起こし応答 経路=rest \(text.count) 文字 \(sttMs)ms")
            timelines[generation]?.sttMs = sttMs
            timelines[generation]?.finalizedAt = ProcessInfo.processInfo.systemUptime
            // 応答を待っている間に打ち切られていたら貼り付けない
            guard !isAbandoned(generation) else {
                ActionLog.shared.write("app", "打ち切り済みセッションの確定文字を破棄 gen=\(generation)")
                timelines[generation]?.outcome = DictationTimeline.Outcome.abandoned
                return
            }
            guard !text.isEmpty else {
                log.info("文字起こし結果が空でした")
                timelines[generation]?.outcome = DictationTimeline.Outcome.emptyResult
                await pasteScreenshotsOnly(context: context, generation: generation, autoEnter: autoEnter, delayMs: delayMs)
                return
            }
            // 撮った画像があれば、撮影の終わりを待ってから整形・翻訳の前に `[画像N]` を入れる
            let shots = await settledScreenshots(
                context.screenshots, generation: generation, backend: transcriber.backend)
            if discardIfAbandoned(generation) { return }
            // 履歴に残す認識の原文（`[画像N]` の印を入れる前・クライアント整形などの前）
            let rawTranscript = text
            if let shots { text = shots.insertMarkers(into: text) }

            // 4. テキスト貼り付け（+ ダブルタップ時は Enter 自動送信）
            // 整形: サーバー統合済み（didServerFormat）なら再整形しない。サーバーが整形失敗
            // （formatted:false）でも text に STT 原文が入って返るため、ここで再整形すると同じ
            // Groq 障害で二度失敗するだけ＋遅延増になる。よってクライアント側の再整形はしない。
            // 統合でなく整形 ON のときだけ貼り付け前に LLM 整形する（失敗時は原文が返る）。
            let fmtStart = ProcessInfo.processInfo.systemUptime
            let formatted: String
            if didServerFormat {
                formatted = text
            } else if formatEnabled {
                formatted = await formatter.format(
                    text, prompt: formatPrompt, model: formatModel, presetId: formatPresetId, generation: generation)
            } else {
                formatted = text
            }
            let fmtMs = Int((ProcessInfo.processInfo.systemUptime - fmtStart) * 1000)
            if !didServerFormat && formatEnabled { timelines[generation]?.formatMs = fmtMs }
            // 数字表記を半角アラビア数字へ正規化してからユーザー辞書置換を適用
            // （全角→半角・連続漢数字→算用数字。置換はその後＝正規化後テキストに効かせる）
            // 記号の自動削除は数字の正規化の後・辞書置換の前（辞書でわざと入れた記号を消さないため）
            // 撮った画像があるときは `[画像N]` の角かっこを消さないよう、印を避けて加工する
            let corrected = config.applyReplacements(ScreenshotAttach.preservingMarkers(
                in: formatted, active: shots != nil) { segment in
                SymbolFilter.filter(
                    NumeralNormalizer.normalize(
                        segment,
                        enabled: config.numeralNormalizeEnabled,
                        convertCounter: config.numeralConvertCounter,
                        protectWords: Set(config.numeralProtectWords)
                    ),
                    enabled: config.symbolRemovalEnabled, keepGroups: config.symbolKeepGroups)
            })
            // 「翻訳して入力」が ON なら、この最終テキストを 1 回だけ訳す（OFF なら素通り）
            let (output, restTranslateMs) = await self.translateIfEnabled(corrected, generation: generation, context: context)
            timelines[generation]?.translateMs = restTranslateMs
            // 整形・翻訳を待っている間に打ち切られていたら貼り付けない（打ち切った入力が後から入るのを防ぐ）
            if discardIfAbandoned(generation) { return }
            let (restResult, target) = await pasteOutput(
                output, raw: rawTranscript, screenshots: shots, generation: generation)
            // 記号の自動削除で文が空になり画像も無い。何も貼っていないので Enter も集計もしない
            if restResult == .nothingToPaste { return }
            let pasted = restResult == .pasted
            let pasteMs = timelines[generation]?.pasteMs ?? 0
            let totalMs = Int((ProcessInfo.processInfo.systemUptime - restT0) * 1000)
            // 統合時は整形を STT と一緒に済ませたことが分かるよう「整形 サーバー統合」と表記する
            let fmtDesc = didServerFormat
                ? "整形 サーバー統合" : (context.formatSkippedForAI ? "整形 省略(AI 宛て)" : "整形 \(fmtMs)")
            log.info("[計測] \(transcriber.backend.label, privacy: .public) 録音停止→貼付 総計\(totalMs)ms（VAD \(vadMs) / 文字起こし \(sttMs) / \(fmtDesc, privacy: .public) / 貼付 \(pasteMs)）")
            // 入っていないのに Enter を送ると入力欄の別の内容を送信しかねないので、貼れたときだけ送る
            if autoEnter, pasted {
                try? await Task.sleep(for: .milliseconds(max(0, delayMs)))
                // 待っている間に打ち切られていたら Enter は送らない（別の入力欄で送信しかねない）
                if !isAbandoned(generation), !(await Paster.pressEnter(logGeneration: generation)) {
                    hud.notice(Self.enterFailedNotice, isError: true)
                }
            }
            // 実績の集計（JSON 書き出しを含む）は貼り付けに関係しないので、貼り付け・Enter の後に回す
            stats.recordSession(characters: output.count, recordingSeconds: duration,
                                appBundleID: target.bundleID, appName: target.name)
        }
    }

    /// 音量正規化 → 発話判定 → 無音トリミング。
    /// 発話が検出されなければ nil を返す。
    /// nonisolated async のため CPU 処理はメインスレッド外で実行される
    nonisolated private static func prepareAudio(
        _ samples: [Float], vadEnabled: Bool
    ) async -> [Float]? {
        // 音量正規化（ゲイン上限 +20dB。ノイズ増幅による幻覚を防ぐ）
        var audio = VoiceActivity.normalize(samples)

        guard vadEnabled else { return audio }

        // 発話がなければ API に送らない（幻覚と無駄コストの防止）
        guard await VoiceActivity.hasSpeech(audio) else { return nil }

        // 前後の無音トリミング + 発話間の長い無音の圧縮。
        // 音声が短くなるほどアップロードと API 処理が速くなる（語頭・語尾の余白と
        // 0.5 秒のポーズは保持するため精度には影響しない）
        if let condensed = VoiceActivity.condense(audio) {
            let cutSec = Double(audio.count - condensed.count) / AudioRecorder.sampleRate
            if cutSec > 0.1 {
                log.info("無音圧縮: \(String(format: "%.1f", cutSec))s 削減")
            }
            audio = condensed
        }
        return audio
    }

    /// 文字起こし（分割並列送信オプション付き）。戻り値は (テキスト, サーバー統合整形したか)。
    /// 分割有効かつ長文なら無音区間で分割して並列送信し、結合テキストを返す（各セグメントは
    /// 整形なしで送るため didServerFormat=false＝呼び出し側が結合後にクライアント整形する）。
    /// 分割送信が失敗（一部セグメントのエラー・429 等）したら全体 1 本送信に自動フォールバックする。
    /// 単発送信（分割しない/分割失敗フォールバック）では serverFormat をそのまま transcribe へ渡し、
    /// その値を didServerFormat として返す（serverFormat は groq プロキシ経路でのみ実効＝呼び出し側で
    /// ログイン済み groq に限定済みなので、true なら必ず整形まで済んだテキストが返る）。
    nonisolated private static func transcribeWithOptionalSplit(
        _ samples: [Float], transcriber: Transcriber, splitEnabled: Bool, serverFormat: Bool,
        presetId: String = "standard"
    ) async throws -> (text: String, didServerFormat: Bool) {
        if splitEnabled {
            let segments = VoiceActivity.segment(samples)
            if segments.count >= 2 {
                log.info("長文を \(segments.count) 分割して並列送信します")
                do {
                    // 分割送信は各セグメント整形なし。結合後にクライアント整形するため didServerFormat=false
                    return (try await Self.transcribeParallel(segments, transcriber: transcriber), false)
                } catch {
                    // 部分欠落を防ぐため、分割送信に失敗したら全体 1 本送信に切り替える
                    log.warning("分割送信に失敗したため全体送信にフォールバックします: \(error.localizedDescription)")
                }
            }
        }
        return (try await transcriber.transcribe(samples: samples, serverFormat: serverFormat, presetId: presetId), serverFormat)
    }

    /// 各セグメントを並列に文字起こしし、index 昇順に結合する（同時数は URLSession が制限）
    nonisolated private static func transcribeParallel(
        _ segments: [[Float]], transcriber: Transcriber
    ) async throws -> String {
        var results = [String](repeating: "", count: segments.count)
        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for (i, seg) in segments.enumerated() {
                group.addTask { (i, try await transcriber.transcribe(samples: seg)) }
            }
            for try await (i, text) in group {
                results[i] = text
            }
        }
        return VoiceActivity.joinSegments(results)
    }

    private func taskFinished(generation: Int) {
        // 期限内に終わったので見張りを解く
        transcribeWatchdogs.removeValue(forKey: generation)?.cancel()
        // ウォッチドッグが先に片付けた世代は、変換中カウントも既に減らしてある。
        // ここで二重に減らすと「録音していないのに待機へ戻らない」状態になる
        if abandonedSessions.consume(generation) {
            ActionLog.shared.write("app", "打ち切り済みセッションの完了を破棄 gen=\(generation)")
            return
        }
        outstanding -= 1
        emitState()
        // 録音 1 回ごとに残量表示を静かに更新する（消費はサーバーが原子的に行うので、
        // アプリは最新の残量を取り直して「使うたびに残り回数が即減って見える」を担保する）。
        // クリティカルパス外（貼り付け後）。有料・未ログインは内部で no-op になる。
        LoginCoordinator.shared.refreshEntitlementQuiet()

        // 次録音の開始遅延を減らすため、文字起こし完了直後に次回トークンを先読みする
        // （連続ディクテーション時の 2 回目以降のサーバー往復をクリティカルパスから外す）。
        // 段階3: 有料も無料も再利用可トークンを先取りしてキャッシュ（TTL 内の次録音は往復ゼロ）。
        // 先読みは無料枠を消費しない（消費は録音成立後の非同期 confirm で数える）。
        // warm ループと同じ 360s 閾値で「満了のはるか手前でだけ差し替える」先読み扱いにする。
        if BackendClient.isLoggedIn, config.streamingEnabled,
           config.slot(1).backend == .deepgram || config.slot(2).backend == .deepgram {
            Task { _ = try? await BackendClient.fetchEphemeralToken(minRemaining: BackendClient.warmMinRemaining) }
        }
    }

    // MARK: - 状態計算（単一の発信点）

    private func emitState() {
        let newState: AppState
        if recordingSlot != nil {
            newState = .recording(autoEnter: autoEnter, handsFree: recordingEffectiveMode == .toggle)
        } else if outstanding > 0 {
            newState = .transcribing
        } else {
            newState = .idle
        }
        if newState != state {
            state = newState
            hud.update(for: newState)
        }
    }

    // MARK: - 設定反映

    /// ハンズフリーで内部利用する ElevenLabs のモデル。ElevenLabs の既定が scribe_v2 に変わっても
    /// ここは長時間録音で実績のある scribe_v1 に固定する（2026-10-01）
    static let handsfreeELModel = "scribe_v1"

    /// ハンズフリー用の ElevenLabs キーを裏で一度読んでキャッシュに載せる。
    /// 録音開始の判定（`Keychain.isApiKeyKnown`）はキャッシュしか見ないので、起動直後の
    /// 1 回目のハンズフリーから差し替えが効くよう先読みしておく（Keychain・子プロセスはメイン外で）
    private static func warmHandsfreeELKey() {
        Task.detached(priority: .utility) { _ = Keychain.apiKey(for: .elevenlabs) }
    }

    /// ライブ文字起こしの開始時に Keychain の API キーを同期参照するバックエンドか
    private static func liveBackendUsesApiKey(_ backend: Backend) -> Bool {
        switch backend {
        case .deepgram:
            return EmbeddedKeys.isPersonal || !EmbeddedKeys.isDist
        case .openaiLive, .soniox:
            return !EmbeddedKeys.isDist
        case .appleLocal, .groq, .elevenlabs, .openai, .azureMAI:
            return false
        }
    }

    /// ライブ文字起こし用の API キーを裏で一度読んでキャッシュに載せる。
    /// 押下の経路（`stream.start()`）で `/usr/bin/security` 子プロセスを起動させないための先読み
    private static func warmLiveApiKey(for backend: Backend) {
        Task.detached(priority: .utility) { _ = Keychain.apiKey(for: backend) }
    }

    /// 認識エンジンへ渡す単語リスト（辞書の変換先）。
    /// 設定のスイッチがオフのとき・渡せないエンジンのときは空＝今までと同じ内容を送る
    private func hintTerms(for backend: Backend) -> [String] {
        guard config.recognitionHintsEnabled, RecognitionHints.supports(backend) else { return [] }
        return RecognitionHints.terms(from: config.replacements)
    }

    private func rebuildTranscribers() {
        var liveKeysToWarm: Set<Backend> = []
        for slotId in [1, 2] {
            let slot = config.slot(slotId)
            let existing = transcribers[slotId]
            let terms = hintTerms(for: slot.backend)
            if existing?.backend != slot.backend, Self.liveBackendUsesApiKey(slot.backend) {
                liveKeysToWarm.insert(slot.backend)
            }
            // 設定が変わっていなければそのまま使う（URLSession の接続を維持）。
            // 変わったときは書き換えずに新しく作る。録音中・処理中の録音は開始時の Transcriber を
            // 握っているので、書き換えると進行中の録音にまで新しいモデル・言語・プロンプトが効いてしまう
            if let existing, existing.hasSameConfig(
                backend: slot.backend, model: slot.model, language: config.language, prompt: slot.prompt,
                terms: terms) {
                continue
            } else {
                transcribers[slotId] = Transcriber(
                    backend: slot.backend,
                    model: slot.model,
                    language: config.language,
                    prompt: slot.prompt,
                    terms: terms
                )
            }
        }
        // 使用中スロットのライブ文字起こし用キーを裏で先読みし、押下時に子プロセスが走らないようにする
        if config.streamingEnabled {
            for backend in liveKeysToWarm {
                Self.warmLiveApiKey(for: backend)
            }
        }
        // ハンズフリー(toggle 実効)で groq スロットが使われるときに差し替える EL(scribe_v1) を常設する。
        // 言語変更でも作り直されるよう、スロット transcriber と同じ再構築フローに乗せる（backend/model は固定）。
        if [1, 2].contains(where: { config.slot($0).backend == .groq }) {
            Self.warmHandsfreeELKey()
        }
        if let existing = handsfreeTranscriber, existing.hasSameConfig(
            backend: .elevenlabs, model: Self.handsfreeELModel, language: config.language, prompt: "") {
            // 変化なし（上のスロットと同じく、変わったときは書き換えずに作り直す）
        } else {
            handsfreeTranscriber = Transcriber(
                backend: .elevenlabs,
                model: Self.handsfreeELModel,
                language: config.language,
                prompt: ""
            )
        }
    }

    // MARK: - 権限確認

    private func checkPermissions(micGranted: Bool, tapCreated: Bool, showAlert: Bool = true) {
        let axTrusted = AXIsProcessTrusted()
        Paster.axTrustedCache = axTrusted

        var problems: [String] = []
        if !tapCreated {
            problems.append("「入力監視」が許可されていません（録音キーが反応しません）")
        }
        if !axTrusted {
            problems.append("「アクセシビリティ」が許可されていません（テキスト貼り付けができません）")
        }
        if !micGranted {
            problems.append("「マイク」が許可されていません（録音できません）")
        }
        guard !problems.isEmpty else { return }
        // オンボーディング完了直後は権限案内を済ませているため、NSAlert を二重に出さない
        // （不足はログにだけ残す）
        guard showAlert else {
            log.warning("権限不足（オンボーディング後のためアラートは抑止）: \(problems.joined(separator: " / "), privacy: .public)")
            return
        }

        let alert = NSAlert()
        alert.messageText = "voicekey に権限が必要です"
        alert.informativeText = problems.joined(separator: "\n")
            + "\n\nシステム設定で許可した後、voicekey を再起動してください。"
        alert.addButton(withTitle: "システム設定を開く")
        alert.addButton(withTitle: "後で")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            let pane = !tapCreated
                ? "Privacy_ListenEvent"
                : (!axTrusted ? "Privacy_Accessibility" : "Privacy_Microphone")
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}
