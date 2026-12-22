//
//  UISnapshotTestMode.swift
//  メインウィンドウ（ホーム＋全設定タブ）を画面に出さずに PNG へ書き出す撮影ハーネス（CLI モード）
//
//  デザイン確認のたびに実ウィンドウを開いてスクリーンショットを撮ると、ユーザーの画面を奪う
//  （前面に出る・Dock にアイコンが出る）。ここでは画面外に置いた「表示しない」ウィンドウに
//  MainWindowView を載せ、cacheDisplay でビットマップへ描いて書き出すだけにする。
//
//  使い方:
//    dist/voicekey.app/Contents/MacOS/voicekey --ui-snapshot <出力ディレクトリ> [--appearance light|dark] [--log-file <path>]
//  出力: <home|タブ名>-<幅>x<高さ>-<light|dark>.png（760x600 と 1100x760 の 2 通り）
//  --api-usage-sample を付けると API 料金の欄を見本データで撮り、縦長の 760x1500 も足す。
//  --meeting-sample を付けると「議事録・会議」だけを、見本の状態（空・記録中・要約あり・エラー）ごとに撮る
//  （meeting-<状態>-<幅>x<高さ>-<light|dark>.png。ページ全体が入る縦長の 760x1900 も足す）。macOS 26 以降。
//  --side-notch-sample を付けるとサイドノッチの履歴パネルを見本データで撮る（side-notch-<外観>.png）。
//  --hud-screenshot-sample を付けると録音中のピルにスクリーンショット枚数のバッジを出した見本を撮る（hud-screenshot-<外観>.png）。
//  --dictionary-import-sample を付けると辞書の取り込みシートを見本の文で撮る（dictionary-import-<外観>.png）。
//  最終行の [VERDICT] status=ok files=<数> を判定に使う。
//
//  AppController を作らない＝ホットキー監視・録音・マイク・文字起こし・履歴同期の通信を一切起動しない。
//  設定・履歴・実績は実データを読むだけで書き換えず、「前回の画面」の保存もしない。
//  ガラス効果（NSVisualEffectView / glassEffect）は画面外の描画では写らない（レイアウト確認用）ので、
//  読みやすさのためにウィンドウ背景色の上へ重ねて書き出す。
//

import AppKit
import SwiftUI

@MainActor
enum UISnapshotTestMode {

    /// 撮影サイズ（既定＝最小の 760×600 と、広げたときの伸び方を見る 1100×760）
    private static let sizes: [NSSize] = [
        NSSize(width: 760, height: 600),
        NSSize(width: 1100, height: 760),
    ]

    /// 描画前にメインループを回す時間。onAppear で @State を埋めるタブ（マイク一覧・キーの状態など）の
    /// 反映を待つため
    private static let settleSeconds: TimeInterval = 0.4

    /// ファイル名に使う英字のタブ名（日本語のタブ名はファイル名に向かないため。未知のタグは tab<番号>）
    private static let tabSlugs: [Int: String] = [
        0: "general", 1: "slot1", 2: "slot2", 8: "dictionary", 9: "caption",
        10: "translate-input", 11: "meeting", 6: "account", 7: "about", 5: "api-keys",
        12: "prompt", 13: "input-basics",
    ]

    /// 標準出力と --log-file の両方へ書く（字幕側の writer は macOS 26 限定なので使わない）
    private static var logHandle: FileHandle?

    /// 引数を見てハーネスを実行する
    /// - Returns: ハーネスとして実行した（＝通常のアプリ起動をしない）なら true（実際には exit で終わる）
    static func runIfRequested() -> Bool {
        let arguments = CommandLine.arguments
        guard arguments.contains("--ui-snapshot") else { return false }

        if let path = optionValue("--log-file", in: arguments) {
            FileManager.default.createFile(atPath: path, contents: nil)
            logHandle = FileHandle(forWritingAtPath: path)
        }
        guard let outputPath = optionValue("--ui-snapshot", in: arguments) else {
            emit("[ERROR] 出力ディレクトリを指定してください: --ui-snapshot <dir>")
            finish(written: 0, failed: 1)
        }
        let appearanceName = optionValue("--appearance", in: arguments) ?? "light"
        guard appearanceName == "light" || appearanceName == "dark" else {
            emit("[ERROR] --appearance は light か dark を指定してください: \(appearanceName)")
            finish(written: 0, failed: 1)
        }
        let outputDir = URL(fileURLWithPath: outputPath, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        } catch {
            emit("[ERROR] 出力ディレクトリを作れませんでした: \(error.localizedDescription)")
            finish(written: 0, failed: 1)
        }

        // Dock にもメニューバーにも出さない（ユーザーの画面に一切現れないようにする）
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let appearance = NSAppearance(named: appearanceName == "dark" ? .darkAqua : .aqua)
        app.appearance = appearance

        // View が依存するストア（読むだけ）。HistorySync は自動スケジュールを切り、applyConfig も呼ばない
        // ＝同期の通信も共有トークンの Keychain 読み出しも起きない
        let config = ConfigStore()
        let history = HistoryStore()
        let historySync = HistorySync(
            history: history,
            configuration: { .init(enabled: false, url: "") },
            automaticScheduling: false
        )
        let stats = StatsStore()

        // --api-usage-sample: API 料金の欄を見本の数値で撮る（一時ディレクトリのストアに差し替える＝
        // 本人の api-usage.json は読みも書きもしない）。欄はホームの下の方なので縦長の 1 枚も足す
        var sizes = Self.sizes
        if arguments.contains("--api-usage-sample") {
            ApiUsageStore.shared = makeSampleApiUsage()
            sizes.append(NSSize(width: 760, height: 1500))
            // 表示モードは本人の設定（UserDefaults の実体）に触れず、メモリ上の引数ドメインだけで上書きする
            setApiCostMode("list")
        }

        var screens: [(name: String, showingSettings: Bool, tab: Int)] = [("home", false, 0)]
        for id in MainWindowView.settingsTabIDs {
            screens.append((tabSlugs[id] ?? "tab\(id)", true, id))
        }
        // --meeting-sample: 議事録・会議のページだけを、見本の状態ごとに撮る（本人の議事録フォルダは読まない）
        var meetingScenarios: [String] = []
        if arguments.contains("--meeting-sample") {
            guard #available(macOS 26.0, *) else {
                emit("[ERROR] --meeting-sample は macOS 26 以降で使えます")
                finish(written: 0, failed: 1)
            }
            meetingScenarios = MeetingSnapshotScenario.allCases.map(\.rawValue)
            screens = meetingScenarios.map { ("meeting-\($0)", true, 11) }
            // 最小・広げたとき・ページ全体（欄ごとの高さを状態どうしで見比べる）
            sizes = [NSSize(width: 760, height: 600), NSSize(width: 1100, height: 760), NSSize(width: 760, height: 1900)]
        }
        emit("[INFO] ui-snapshot 開始 appearance=\(appearanceName) screens=\(screens.map(\.name).joined(separator: ",")) personal=\(EmbeddedKeys.isPersonal)")

        // 「実際に払った分」モードの見た目は、料金欄のある縦長のホームだけを追加で 1 枚撮る
        var jobs: [(screen: (name: String, showingSettings: Bool, tab: Int), size: NSSize, paidMode: Bool)] = []
        for size in sizes {
            for screen in screens { jobs.append((screen, size, false)) }
        }
        if arguments.contains("--api-usage-sample") {
            jobs.append((("home-paid", false, 0), NSSize(width: 760, height: 1500), true))
        }

        var written = 0
        var failed = 0
        for job in jobs {
            let screen = job.screen
            let size = job.size
            if job.paidMode { setApiCostMode("paid") }
            if #available(macOS 26.0, *), screen.name.hasPrefix("meeting-"),
               let scenario = MeetingSnapshotScenario(rawValue: String(screen.name.dropFirst("meeting-".count))) {
                MeetBotSettingsTab.prepareSnapshot(scenario)
            }
            // 保存先なしのモデル＝タブを切り替えてもユーザーの「前回の画面」を書き換えない
            let model = MainWindowModel(showingSettings: screen.showingSettings, settingsTab: screen.tab)
            let view = MainWindowView(
                config: config,
                history: history,
                historySync: historySync,
                stats: stats,
                updater: UpdaterController.shared,
                model: model,
                controller: nil
            )
            .tint(Brand.signal)
            let fileName = "\(screen.name)-\(Int(size.width))x\(Int(size.height))-\(appearanceName).png"
            let fileURL = outputDir.appendingPathComponent(fileName)
            guard let png = render(view, size: size, appearance: appearance) else {
                emit("[FAIL] 描画できませんでした: \(fileName)")
                failed += 1
                continue
            }
            do {
                try png.write(to: fileURL, options: .atomic)
                emit("[FILE] \(fileURL.path)")
                written += 1
            } catch {
                emit("[FAIL] 書き込めませんでした: \(fileName) \(error.localizedDescription)")
                failed += 1
            }
        }
        // --side-notch-sample: サイドノッチの履歴パネルを見本データで撮る（一時ディレクトリと専用ペーストボード＝
        // 本人の履歴・クリップボードは読みも書きもしない）
        if arguments.contains("--side-notch-sample") {
            let fileName = "side-notch-\(appearanceName).png"
            let fileURL = outputDir.appendingPathComponent(fileName)
            if let png = render(makeSampleSideNotch(), size: NSSize(
                width: SideNotchHistoryView.panelWidth + 24, height: SideNotchHistoryView.panelHeight + 24),
                appearance: appearance),
               (try? png.write(to: fileURL, options: .atomic)) != nil {
                emit("[FILE] \(fileURL.path)")
                written += 1
            } else {
                emit("[FAIL] 描画できませんでした: \(fileName)")
                failed += 1
            }
        }
        // --hud-screenshot-sample: 録音中のピルにスクリーンショットの枚数バッジ（2 枚）を出した見本を撮る
        if arguments.contains("--hud-screenshot-sample") {
            let fileName = "hud-screenshot-\(appearanceName).png"
            let fileURL = outputDir.appendingPathComponent(fileName)
            let hudModel = HudModel()
            // 撮影するとハンズフリーに切り替わるので、その見た目で撮る
            hudModel.mode = .recording(autoEnter: false, handsFree: true)
            hudModel.levels = (0..<HudView.barCount).map { Float(abs(sin(Double($0) * 0.7))) * 0.8 }
            hudModel.screenshotCount = 2
            // パネルの高さちょうどだとカプセルの下端が切れて写るので、下に余白を足して撮る
            if let png = render(HudView(model: hudModel).padding(.bottom, 24),
                                size: NSSize(width: HudView.width, height: HudView.height + 24),
                                appearance: appearance),
               (try? png.write(to: fileURL, options: .atomic)) != nil {
                emit("[FILE] \(fileURL.path)")
                written += 1
            } else {
                emit("[FAIL] 描画できませんでした: \(fileName)")
                failed += 1
            }
        }
        // --dictionary-import-sample: 辞書の取り込みシートを、AI の答えを貼った見本の状態で撮る
        // （シートは画面外のウィンドウに出せないので単体で描く。辞書は読むだけで書き換えない）
        if arguments.contains("--dictionary-import-sample") {
            let sample = """
                # よくある聞き間違いの候補
                聞き取られた表記 → 直したい表記
                - ボイスキー → voicekey
                - 「クロードコード」->「Claude Code」
                1. そにおっくす => Soniox
                | ぐろっく | Groq |
                キー → Key
                同じ → 同じ
                これは区切りの無い行
                """
            let fileName = "dictionary-import-\(appearanceName).png"
            let fileURL = outputDir.appendingPathComponent(fileName)
            if let png = render(DictionaryImportSheet(config: config, initialText: sample) {}.tint(Brand.signal),
                                size: NSSize(width: 580, height: 600), appearance: appearance),
               (try? png.write(to: fileURL, options: .atomic)) != nil {
                emit("[FILE] \(fileURL.path)")
                written += 1
            } else {
                emit("[FAIL] 描画できませんでした: \(fileName)")
                failed += 1
            }
        }
        finish(written: written, failed: failed)
    }

    /// サイドノッチの見本（音声入力 3 件とクリップボード 3 件を交互の時刻で混ぜる）
    private static func makeSampleSideNotch() -> some View {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicekey-ui-snapshot-side-notch-\(UUID().uuidString)", isDirectory: true)
        let history = HistoryStore(directory: dir)
        let pasteboard = NSPasteboard(name: .init("voicekey-ui-snapshot-\(UUID().uuidString)"))
        let clipboard = ClipboardHistoryStore(pasteboard: pasteboard, directory: dir)
        clipboard.start()
        let voice = ["明日の打ち合わせは 10 時からに変更になりました。", "了解です、資料はこちらで用意します。", "今週中に見積もりを送ります。"]
        let clips = ["https://github.com/Tomato-1101/voicekey", "git push origin main", "〒150-0001 東京都渋谷区神宮前"]
        for (v, c) in zip(voice, clips).reversed() {
            history.add(v, appBundleID: "com.apple.Notes", appName: "メモ")
            pasteboard.clearContents()
            pasteboard.setString(c, forType: .string)
            clipboard.checkNow()
        }
        // スクショの行（Mac でコピーした画像と、Windows から届いた画像・文字）
        let shot = NSImage(size: NSSize(width: 640, height: 360), flipped: false) { rect in
            NSGradient(starting: .systemTeal, ending: .systemIndigo)?.draw(in: rect, angle: 30)
            NSColor.white.setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 60, dy: 50), xRadius: 14, yRadius: 14).fill()
            return true
        }
        if let tiff = shot.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            for (offset, device) in [(0.0, nil), (-1.0, "windows")] as [(Double, String?)] {
                let id = UUID()
                guard let image = ClipboardHistoryStore.storeImage(
                    png + Data(count: device == nil ? 0 : 1), id: id, in: clipboard.imagesDirectory) else { continue }
                clipboard.mergeRemote([ClipboardItem(
                    id: id, text: "", date: Date().addingTimeInterval(offset),
                    appBundleID: device == nil ? "com.apple.finder" : nil, appName: nil, image: image, device: device)])
            }
        }
        clipboard.mergeRemote([ClipboardItem(
            id: UUID(), text: "https://example.com/from-windows", date: Date().addingTimeInterval(-2),
            appBundleID: nil, appName: nil, device: "windows")])
        return SideNotchHistoryView(history: history, clipboard: clipboard, onOpenHome: {}, onClose: {})
            .tint(Brand.signal)
    }

    /// 料金の表示モードを、本人の UserDefaults を書き換えずにこのプロセスだけで上書きする（引数ドメイン）
    private static func setApiCostMode(_ raw: String) {
        UserDefaults.standard.setVolatileDomain(
            [ApiCostMode.defaultsKey: raw], forName: UserDefaults.argumentDomain)
    }

    /// API 料金の欄の見本データ（直近 30 日に数種類の API を散らす。単価未確認のモデル・Groq の推定行・
    /// 無料枠の行（実払いモードで「無料枠」になる Groq / ElevenLabs）・有料の推定行も混ぜる）
    private static func makeSampleApiUsage() -> ApiUsageStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicekey-ui-snapshot-api-usage-\(UUID().uuidString)", isDirectory: true)
        let store = ApiUsageStore(directory: dir)
        let cal = Calendar.current
        for offset in 0..<30 where offset % 3 != 2 {
            guard let date = cal.date(byAdding: .day, value: -offset, to: Date()) else { continue }
            store.recordAudio(provider: .soniox, model: "stt-rt-v5", seconds: Double(300 + offset * 41), date: date)
            if offset % 4 == 0 {
                store.recordAudio(provider: .openai, model: "gpt-live-transcribe", seconds: Double(120 + offset * 9), date: date)
            }
            store.recordAudio(provider: .groq, model: "whisper-large-v3-turbo", seconds: 4, date: date)
            store.recordTokens(provider: .groq, model: "openai/gpt-oss-20b", purpose: .translation,
                               inputTokens: 1_800 + offset * 30, outputTokens: 600, date: date)
            store.recordTokens(provider: .groq, model: LLMModelCatalog.recommendedGroq, purpose: .formatting,
                               inputTokens: 2_400, outputTokens: 900, date: date)
        }
        // 無料枠の見え方（実払いモードで「無料枠」になる）を撮るため ElevenLabs の実測も 1 行
        store.recordAudio(provider: .elevenlabs, model: "scribe_v2", seconds: 240)
        store.flush()

        // 計測開始前の推定行（estimated）。保存ファイルを作り直して読み込ませる＝本番と同じ読み込み経路
        var data = store.snapshot
        func estimatedRow(_ provider: ApiProvider, _ model: String, requests: Int, seconds: Double) -> ApiUsageEntry {
            var e = ApiUsageEntry(provider: provider.rawValue, model: model, purpose: ApiUsagePurpose.transcription.rawValue)
            e.requests = requests
            e.audioSeconds = seconds
            e.billedAudioSeconds = max(seconds, Double(requests) * (provider == .groq ? 10 : 0))
            e.estimated = true
            return e
        }
        for offset in 1...12 {
            guard let date = cal.date(byAdding: .day, value: -offset, to: Date()) else { continue }
            let key = ApiUsageStore.dayString(date)
            data.days[key, default: []].append(estimatedRow(.soniox, "stt-rt-v5", requests: 14, seconds: Double(500 + offset * 37)))
            if offset % 3 == 0 {
                data.days[key, default: []].append(estimatedRow(.openai, "gpt-live-transcribe", requests: 6, seconds: Double(200 + offset * 11)))
            }
        }
        for offset in 20...30 {
            guard let date = cal.date(byAdding: .day, value: -offset, to: Date()) else { continue }
            data.days[ApiUsageStore.dayString(date), default: []]
                .append(estimatedRow(.groq, "whisper-large-v3-turbo", requests: 18, seconds: Double(150 + offset * 5)))
        }
        data.backfillVersion = ApiUsageBackfill.version
        if let raw = try? JSONEncoder().encode(data) {
            try? raw.write(to: dir.appendingPathComponent("api-usage.json"), options: .atomic)
        }
        return ApiUsageStore(directory: dir)
    }

    /// View を画面外のウィンドウで描き、PNG データにする
    private static func render<V: View>(_ view: V, size: NSSize, appearance: NSAppearance?) -> Data? {
        let hosting = NSHostingView(rootView: view)
        // 画面外に置き、orderFront しない（＝ユーザーの画面に一切出ない）。SwiftUI に外観と
        // ウィンドウ環境（タイトルバー下まで広げる等）を与えるためだけに使う
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        GlassWindow.applyFrostedChrome(to: window)
        window.contentView = hosting
        hosting.frame = NSRect(origin: .zero, size: size)
        defer { window.contentView = nil }

        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(settleSeconds))
        hosting.layoutSubtreeIfNeeded()

        guard let content = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
        hosting.cacheDisplay(in: hosting.bounds, to: content)

        // 透明のままだと文字が読みにくいので、ウィンドウ背景色の上に重ねて不透明にする
        guard let flattened = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: content.pixelsWide,
            pixelsHigh: content.pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        // Retina では画素数がポイントの 2 倍。コンテキストを作る前に size（ポイント）を合わせないと
        // 座標系が画素単位になり、左下 1/4 にしか描かれない
        flattened.size = content.size
        guard let context = NSGraphicsContext(bitmapImageRep: flattened) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let rect = NSRect(origin: .zero, size: content.size)
        (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            rect.fill()
        }
        content.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        return flattened.representation(using: .png, properties: [:])
    }

    /// 1 行出力する（標準出力＋ --log-file）
    private static func emit(_ line: String) {
        print(line)
        fflush(stdout)
        if let data = (line + "\n").data(using: .utf8) {
            try? logHandle?.write(contentsOf: data)
        }
    }

    /// 判定行を出して終了する
    private static func finish(written: Int, failed: Int) -> Never {
        let ok = failed == 0 && written > 0
        emit("[VERDICT] status=\(ok ? "ok" : "failed") files=\(written)")
        try? logHandle?.close()
        exit(ok ? 0 : 1)
    }

    /// 指定オプションの直後の値を取り出す（CaptionTestMode と同じ規則）
    private static func optionValue(_ name: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        let value = arguments[index + 1]
        return value.hasPrefix("--") ? nil : value
    }
}
