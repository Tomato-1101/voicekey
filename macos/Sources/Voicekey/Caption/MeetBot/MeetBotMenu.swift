/// メニューバーの「Meet 議事録ボット」サブメニュー
///
/// 入口は「会議に参加…」の 1 つだけ。URL を貼って参加させると、あとはボットが会議に入り
/// 字幕を議事録へ書き続ける。状態（承認待ち・記録中・行数）はここと親項目の見出しに出す。
/// 細かい設定とログイン状態の確認は設定の「Google Meet」にまとめてある。
import AppKit
import Foundation

/// ボットの操作メニュー
@available(macOS 26.0, *)
@MainActor
final class MeetBotMenuController: NSObject, NSMenuDelegate {

    private weak var controller: AppController?

    /// 設定の「Google Meet」を開く
    private let openSettings: () -> Void

    /// 親項目の見出し（動作中は状態を後ろに付ける）
    private static let baseTitle = "Meet 議事録ボット"

    /// メニューバーに差し込む親項目
    let menuItem: NSMenuItem

    private var stateObserver: NSObjectProtocol?

    init(controller: AppController, openSettings: @escaping () -> Void) {
        self.controller = controller
        self.openSettings = openSettings
        self.menuItem = NSMenuItem(title: Self.baseTitle, action: nil, keyEquivalent: "")
        super.init()

        let submenu = NSMenu()
        submenu.delegate = self
        menuItem.submenu = submenu

        // メニューを開かなくても「いま会議に入っている」が見えるよう、親項目の見出しに状態を出す。
        // ボット本体は遅延生成なので、通知で受けて生成を強制しない。
        stateObserver = NotificationCenter.default.addObserver(
            forName: MeetBotService.stateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let bot = note.object as? MeetBotService else { return }
                self?.updateTitle(bot.state)
            }
        }
    }

    /// 親項目の見出しを状態に合わせる
    private func updateTitle(_ state: MeetBotState) {
        switch state {
        case .recording: menuItem.title = "\(Self.baseTitle)（参加中）"
        case .waitingForApproval: menuItem.title = "\(Self.baseTitle)（承認待ち）"
        case .launching, .joining: menuItem.title = "\(Self.baseTitle)（準備中）"
        case .idle, .ended, .failed: menuItem.title = Self.baseTitle
        }
    }

    // MARK: - NSMenuDelegate

    /// 開くたびに状態を作り直す
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard MeetBotService.isAvailable else {
            // Chrome が無くても項目自体は残し、何が足りないかを見せる（消すと機能の存在に気づけない）
            let item = NSMenuItem(title: "Google Chrome が必要です", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            addTranscriptItems(to: menu)
            return
        }
        guard let bot = controller?.meetBot else { return }

        let state = NSMenuItem(title: bot.statusLine, action: nil, keyEquivalent: "")
        state.isEnabled = false
        menu.addItem(state)
        // ゲストで入れなかったときは、ログインすれば入れる見込みがあることを添える（項目は下にある）
        if !bot.state.isActive, bot.lastFailure?.suggestsLogin == true {
            let hint = NSMenuItem(title: "Google にログインすると参加できる場合があります",
                                  action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }
        let source = NSMenuItem(
            title: "文字起こし: \(CaptionSettings.meetTranscriptSource.summary)", action: nil, keyEquivalent: ""
        )
        source.isEnabled = false
        menu.addItem(source)
        menu.addItem(.separator())

        if bot.state.isActive {
            let leave = NSMenuItem(title: "会議から退出", action: #selector(leaveMeeting), keyEquivalent: "")
            leave.target = self
            menu.addItem(leave)
        } else {
            let join = NSMenuItem(title: "会議に参加…", action: #selector(joinMeeting), keyEquivalent: "")
            join.target = self
            menu.addItem(join)
            // 新しい会議を作ってボットを入れる。URL はコピーされ、ブラウザでも開く
            let start = NSMenuItem(title: "会議を始める", action: #selector(startMeeting), keyEquivalent: "")
            start.target = self
            menu.addItem(start)
        }

        menu.addItem(.separator())

        // 文字起こしの取り方（Meet の字幕 / 端末内認識）。参加中は変えられない。
        let sourceItem = NSMenuItem(title: "文字起こしの方法", action: nil, keyEquivalent: "")
        let sourceMenu = NSMenu()
        for source in MeetTranscriptSource.allCases {
            let item = NSMenuItem(title: source.displayName, action: #selector(selectSource(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = source.rawValue
            item.state = CaptionSettings.meetTranscriptSource == source ? .on : .off
            item.isEnabled = !bot.state.isActive
            sourceMenu.addItem(item)
        }
        sourceItem.submenu = sourceMenu
        menu.addItem(sourceItem)

        // 録音して文字起こしするときのエンジン（設定の「Google Meet」ページと同じ一覧）
        let recognition = CaptionSettings.meetRecognition
        let recognitionItem = NSMenuItem(title: "文字起こしエンジン", action: nil, keyEquivalent: "")
        let recognitionMenu = NSMenu()
        for group in EngineModelCatalog.groups(current: recognition) {
            if let title = group.title {
                recognitionMenu.addItem(.sectionHeader(title: title))
            }
            for option in group.options {
                let item = NSMenuItem(title: option.label, action: #selector(selectRecognition(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = [option.id.backend.rawValue, option.id.model]
                item.state = option.id == recognition ? .on : .off
                item.isEnabled = !bot.state.isActive
                recognitionMenu.addItem(item)
            }
        }
        recognitionItem.submenu = recognitionMenu
        // 録音を選んでいないときは効かない設定なので、押せなくしておく
        recognitionItem.isEnabled = CaptionSettings.meetTranscriptSource == .localSpeech
        menu.addItem(recognitionItem)

        let login = NSMenuItem(
            title: "ボット用ブラウザで Google にログイン…", action: #selector(openLogin), keyEquivalent: ""
        )
        login.target = self
        login.isEnabled = !bot.state.isActive
        menu.addItem(login)

        addTranscriptItems(to: menu)
    }

    /// 議事録を開く項目と設定への導線を足す
    private func addTranscriptItems(to menu: NSMenu) {
        menu.addItem(.separator())
        let latest = NSMenuItem(title: "最新の議事録を開く", action: #selector(openLatestTranscript), keyEquivalent: "")
        latest.target = self
        latest.isEnabled = TranscriptRecorder.latestFile() != nil
        menu.addItem(latest)

        let openFolder = NSMenuItem(title: "議事録フォルダを開く", action: #selector(openTranscripts), keyEquivalent: "")
        openFolder.target = self
        menu.addItem(openFolder)

        let settings = NSMenuItem(title: "Google Meet の設定…", action: #selector(openMeetSettings), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)
    }

    // MARK: - アクション

    /// URL を尋ねて会議に参加させる
    @objc private func joinMeeting() {
        guard let bot = controller?.meetBot else { return }
        // ログインは必須ではない（未ログインならゲストとして参加をリクエストする）
        guard let url = Self.askMeetingURL() else { return }
        bot.join(urlString: url)
    }

    @objc private func startMeeting() {
        controller?.meetBot.startNewMeeting()
    }

    @objc private func leaveMeeting() {
        controller?.meetBot.leave()
    }

    /// 文字起こしの取り方を選ぶ（次に参加したときから効く）
    @objc private func selectSource(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let source = MeetTranscriptSource(rawValue: raw) else { return }
        CaptionSettings.meetTranscriptSource = source
    }

    /// 文字起こしエンジンを選ぶ（次に参加したときから効く）
    @objc private func selectRecognition(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2,
              let backend = Backend(rawValue: pair[0]) else { return }
        CaptionSettings.meetRecognition = EngineModelChoice(backend: backend, model: pair[1])
    }

    @objc private func openLogin() {
        controller?.meetBot.showLoginWindow()
    }

    @objc private func openTranscripts() {
        let directory = TranscriptRecorder.directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }

    @objc private func openLatestTranscript() {
        guard let file = TranscriptRecorder.latestFile() else { return }
        NSWorkspace.shared.open(file)
    }

    @objc private func openMeetSettings() {
        openSettings()
    }

    // MARK: - 入力ダイアログ

    /// 会議 URL を尋ねる
    ///
    /// クリップボードに Meet の URL が入っていれば初期値に入れる（会議 URL は直前にコピーして
    /// いることがほとんどなので、貼り付ける手間を省く）。
    ///
    /// - Returns: 入力された URL（キャンセルなら nil）
    private static func askMeetingURL() -> String? {
        let alert = NSAlert()
        alert.messageText = "会議に参加"
        alert.informativeText = "Google Meet の URL を入れてください。ボットが裏で会議に入り、"
            + "発言を議事録として保存します。ボットはマイクとカメラをオフにして入ります。"
            + "ボット用ブラウザが Google にログインしていなければ、ゲスト「\(MeetBotService.botDisplayName)」として"
            + "参加をリクエストします（主催者の承認が要ります）。"
        alert.addButton(withTitle: "参加")
        alert.addButton(withTitle: "キャンセル")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "https://meet.google.com/abc-defg-hij"
        if let clipboard = NSPasteboard.general.string(forType: .string),
           MeetBotService.normalizedMeetURL(clipboard) != nil {
            field.stringValue = clipboard.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        alert.accessoryView = field
        // 開いた直後に入力できるようにフォーカスを当てる
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
