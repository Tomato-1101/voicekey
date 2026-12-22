//
//  SideNotch.swift
//  画面左端のサイドノッチ（履歴スリット → クリックで履歴パネル）
//
//  方針:
//  - 常駐スリット: 画面左端・垂直中央に非アクティベーティングの細いバー（黒基調＋うっすら外枠）。
//    ホバーで少し太くなり、録音中はアクセント色のグローで点灯する。config.sideNotchEnabled で表示切替。
//  - クリックで履歴パネル（glass 島）が左端から出る。上部に検索フィールド、行クリックでコピー、
//    下部に「ホームを開く」。外側クリック or スリット再クリックで閉じる（全消去はホーム側だけに置く）。
//  - 履歴パネルには音声入力の履歴とクリップボードの履歴を出す。「すべて / 音声入力 / クリップボード」で
//    絞り込め、「すべて」は両方を日時の新しい順に混ぜて 1 本のリストにする。
//  - クリック透過の完全禁止（v3.2）: macOS は「透明ピクセル」のクリックを下のアプリへ通してしまう。
//    スリット・履歴パネルとも、可視要素の外側まで含めてパネル全域に極薄の実体塗りを敷き、透明ピクセルを残さない。
//  - フォーカス制御: スリットは非キーのまま。履歴パネルは検索フィールドへキー入力を届けるため
//    canBecomeKey=true の NSPanel サブクラスで makeKey するが、.nonactivatingPanel は維持してアプリ全体は
//    前面化しない（音声入力の入力先アプリを奪わない）。描画更新は軽い処理だけで録音パイプラインに干渉しない。
//

import AppKit
import Combine
import SwiftUI

// MARK: - スリット本体（常駐の細いバー）

/// 画面左端に常駐する細いスリット（NSView）。
/// 非キーのパネルでもホバー拡大が効くよう、SwiftUI の .onHover ではなく
/// NSTrackingArea（.activeAlways）で入退室を検出する。描画は CALayer 1 枚で軽く行う。
@MainActor
final class SideNotchSlitView: NSView {

    /// クリック時のコールバック（履歴パネルの開閉トグル）
    var onClick: () -> Void = {}

    /// スリットの高さ（バー本体）
    static let slitHeight: CGFloat = 96
    /// 通常時の幅
    static let normalWidth: CGFloat = 2
    /// ホバー時の幅
    static let hoverWidth: CGFloat = 10

    /// アクセント色のバー（角丸は右側のみ）
    private let bar = CALayer()
    private var trackingArea: NSTrackingArea?
    private var hovering = false
    private var recording = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false           // 録音中グローがバーの外へ滲めるように
        // クリック透過防止（v3.2）: 可視バーは細いが、パネル全域を極薄で塗って透明ピクセルを消す。
        // これで 2px バーの外側（ホバー拡大の余白）をクリックしても下のアプリへ抜けない。
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.02).cgColor
        bar.masksToBounds = false
        // 右側 2 隅だけ角丸（左端は画面の縁にぴったり付く）
        bar.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        layer?.addSublayer(bar)
        layoutBar(animated: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は未使用") }

    override func layout() {
        super.layout()
        layoutBar(animated: false)
    }

    /// ホバー / 録音状態に応じてバーの幅・色・グローを更新する（軽量）
    private func layoutBar(animated: Bool) {
        let w = hovering ? Self.hoverWidth : Self.normalWidth
        let h = Self.slitHeight
        let y = (bounds.height - h) / 2
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated { CATransaction.setAnimationDuration(0.15) }
        bar.frame = NSRect(x: 0, y: y, width: w, height: h)  // 左端に密着
        bar.cornerRadius = min(w, 4)
        // 黒基調（v3.2）＋うっすら外枠で輪郭を出す
        bar.backgroundColor = barFillColor()
        bar.borderWidth = 0.75
        bar.borderColor = barBorderColor()
        if recording {
            // 録音中は灯りの色（signal）のソフトグローで「点灯」を表す（バーの基調は黒のまま）
            bar.shadowColor = Brand.NS.signal.cgColor
            bar.shadowOpacity = 0.9
            bar.shadowRadius = 4
            bar.shadowOffset = .zero
        } else {
            bar.shadowOpacity = 0
        }
        CATransaction.commit()
    }

    /// バーの塗り（黒基調。録音中・ホバーで不透明度だけ上げ、色味は黒のまま保つ）
    private func barFillColor() -> CGColor {
        let alpha: CGFloat = recording ? 0.92 : (hovering ? 0.85 : 0.7)
        return NSColor.black.withAlphaComponent(alpha).cgColor
    }

    /// バーの外枠（通常は薄グレーの細線で輪郭。録音中だけアクセント寄りに点灯させる）
    private func barBorderColor() -> CGColor {
        if recording {
            return Brand.NS.signal.withAlphaComponent(0.9).cgColor
        }
        let alpha: CGFloat = hovering ? 0.4 : 0.28
        return NSColor.white.withAlphaComponent(alpha).cgColor
    }

    /// 録音状態を反映する（AppState 連動。値が変わったときだけ再描画）
    func setRecording(_ value: Bool) {
        guard recording != value else { return }
        recording = value
        layoutBar(animated: true)
    }

    // MARK: マウス処理

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        // .activeAlways: パネルが非キーでもホバー入退室を受け取る
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        layoutBar(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        layoutBar(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        onClick()
    }

    /// 非キーのパネルでも 1 クリック目からクリックを受ける
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - 履歴パネル本体（検索フィールドへキー入力を届けるためのサブクラス）

/// 履歴パネル用の NSPanel。ボーダーレスパネルは既定で canBecomeKey=false のため検索フィールドに
/// 入力できない。canBecomeKey=true を返してキーウィンドウになれるようにするが、styleMask の
/// .nonactivatingPanel は維持するのでアプリ全体はアクティベートされない（前面アプリ＝音声入力の
/// 入力先は奪わない）。
@MainActor
final class SideNotchHistoryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - 履歴パネルのホスティングビュー（非キーでもボタンを 1 クリックで押せるように）

/// NSHostingView のサブクラス。非アクティベーティング＝非キーのパネル上でも、
/// 履歴行や下部ボタンが 1 クリック目から反応するよう acceptsFirstMouse を返す。
@MainActor
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - 履歴パネルの行の種類

/// 履歴パネルの 1 行。音声入力とクリップボードを 1 本のリストに混ぜて並べるための共通化
enum SideNotchEntry: Identifiable {
    case voice(HistoryItem)
    case clip(ClipboardItem)

    var id: UUID {
        switch self {
        case .voice(let item): return item.id
        case .clip(let item): return item.id
        }
    }
    var date: Date {
        switch self {
        case .voice(let item): return item.date
        case .clip(let item): return item.date
        }
    }
    /// コピーする本文（全文）
    var text: String {
        switch self {
        case .voice(let item): return item.text
        case .clip(let item): return item.text
        }
    }
    var appBundleID: String? {
        switch self {
        case .voice(let item): return item.appBundleID
        case .clip(let item): return item.appBundleID
        }
    }
    var appName: String? {
        switch self {
        case .voice(let item): return item.appName
        case .clip(let item): return item.appName
        }
    }
    var image: ClipboardImage? {
        if case .clip(let item) = self { return item.image }
        return nil
    }
}

/// 履歴パネルの絞り込み
enum SideNotchFilter: Hashable {
    case all, voice, clipboard
}

/// 画像の行に出す縮小版。枠の大きさは読み込み前後で変えない（一覧がずれないように）。
/// 原寸のスクショをそのまま描くと重いので、裏で縮小した物だけを持つ。
private struct ClipboardThumbnail: View {
    let url: URL
    @State private var thumbnail: NSImage?

    private static let height: CGFloat = 72
    private static let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 60
        return cache
    }()

    var body: some View {
        ZStack(alignment: .leading) {
            if let image = thumbnail ?? Self.cache.object(forKey: url as NSURL) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            }
        }
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .leading)
        .task(id: url) {
            guard Self.cache.object(forKey: url as NSURL) == nil else { return }
            let url = url
            let image = await Task.detached(priority: .userInitiated) { Self.makeThumbnail(url) }.value
            guard let image else { return }
            Self.cache.setObject(image, forKey: url as NSURL)
            thumbnail = image
        }
    }

    private nonisolated static func makeThumbnail(_ url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 520,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }
}

// MARK: - 履歴パネルの中身（SwiftUI）

/// サイドノッチから開く履歴リスト。HomeView の履歴行と同等（アプリアイコン・2 行省略・相対時刻）
/// だが、幅の狭いパネル向けに自己完結した簡潔なレイアウトにしている（無理な共通化はしない）。
struct SideNotchHistoryView: View {
    @ObservedObject var history: HistoryStore
    @ObservedObject var clipboard: ClipboardHistoryStore
    /// 「ホームを開く」= パネルを閉じてホームを開く
    let onOpenHome: () -> Void
    /// ヘッダの × でパネルを閉じる
    let onClose: () -> Void

    /// 直近にコピーした行に「コピーしました」を一時表示する
    @State private var copiedId: UUID?
    /// 検索クエリ（部分一致・大文字小文字無視・アプリ名も対象）
    @State private var query: String = ""
    /// 絞り込み（パネルは閉じるたびに作り直すので、開くたびに「すべて」へ戻る）
    @State private var filter: SideNotchFilter = .all
    /// 検索フィールドのフォーカス（開いた直後に自動でフォーカスして即入力できるようにする）
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    static let panelWidth: CGFloat = 320
    static let panelHeight: CGFloat = 440

    /// 絞り込みとクエリで選んだ行（空クエリなら全件）。テキストとアプリ名の両方を大文字小文字無視で部分一致。
    /// 「すべて」は音声入力とクリップボードを日時の新しい順に混ぜる。
    private var filteredItems: [SideNotchEntry] {
        let voice = filter == .clipboard ? [] : history.allItems.map(SideNotchEntry.voice)
        let clips = filter == .voice ? [] : clipboard.items.map(SideNotchEntry.clip)
        let entries = filter == .all ? (voice + clips).sorted { $0.date > $1.date } : voice + clips
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return entries }
        return entries.filter { entry in
            entry.text.localizedCaseInsensitiveContains(q)
                || (entry.image != nil && "画像".contains(q))
                || (entry.appName?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        // クリック透過防止（v3.2）: 島の影ぶんの余白まで含めてパネル全域を極薄で塗り、
        // 透明ピクセルを残さない（透明部分をクリックすると下のアプリへ抜けてしまうため）。
        ZStack {
            Color.black.opacity(0.02)
            VStack(alignment: .leading, spacing: 0) {
                header
                searchField
                filterPicker
                Divider().opacity(0.5)
                if filteredItems.isEmpty {
                    emptyState
                } else {
                    list
                }
                Divider().opacity(0.5)
                footer
            }
            .frame(width: Self.panelWidth, height: Self.panelHeight)
            .glassIsland(cornerRadius: 18)  // 浮遊するガラス島（HUD と同系の質感）
            .padding(12)                    // 島の影が出る余白（パネルは一回り大きい）
        }
        .onAppear { searchFocused = true }  // 開いた直後に検索フィールドへフォーカス
    }

    // MARK: ヘッダ

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("履歴").font(.system(size: 14, weight: .semibold))
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("閉じる")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    // MARK: 検索フィールド

    /// 履歴上部の検索フィールド。非キーだと入力できないため、パネル側で makeKey している
    /// （canBecomeKey=true / .nonactivatingPanel 維持でアプリ全体はアクティベートしない）。
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextField("履歴を検索", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($searchFocused)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("検索をクリア")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    // MARK: 絞り込み

    private var filterPicker: some View {
        Picker("", selection: $filter) {
            Text("すべて").tag(SideNotchFilter.all)
            Text("音声入力").tag(SideNotchFilter.voice)
            Text("クリップボード").tag(SideNotchFilter.clipboard)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    // MARK: リスト

    private var list: some View {
        ScrollView {
            // 履歴は音声入力とクリップボードで数百〜数千行あるため VStack だと全行を即描画してしまう。
            // LazyVStack にして画面に入った分だけ描画・アイコン解決するようにする。
            LazyVStack(spacing: 0) {
                let items = filteredItems
                ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                    row(entry)
                    if index < items.count - 1 {
                        Divider().padding(.leading, 42).opacity(0.5)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    /// 履歴 1 行（アプリアイコン＋テキスト 2 行＋種類＋相対時刻。クリックでコピー）
    private func row(_ entry: SideNotchEntry) -> some View {
        Button {
            copy(entry)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Self.appIconView(bundleID: entry.appBundleID, size: 22)
                VStack(alignment: .leading, spacing: 3) {
                    if let url = imageURL(entry) { ClipboardThumbnail(url: url) }
                    Text(displayText(entry))
                        .font(.system(size: 12))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        // 音声入力かクリップボードかを小さな印で見分けられるようにする
                        Image(systemName: kindSymbol(entry))
                            .font(.caption2).foregroundStyle(.secondary)
                        Text(Self.relativeFormatter.localizedString(for: entry.date, relativeTo: Date()))
                            .font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        if copiedId == entry.id {
                            Label("コピーしました", systemImage: "checkmark.circle.fill")
                                .font(.caption2).foregroundStyle(.green)
                        } else {
                            Image(systemName: "doc.on.doc")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())  // 行全体をクリック領域にする
        }
        .buttonStyle(.plain)
    }

    private func displayText(_ entry: SideNotchEntry) -> String {
        switch entry {
        case .voice(let item):
            return item.device != nil && item.device != "mac" ? "[Windows] \(item.text)" : item.text
        case .clip(let item):
            let origin = item.device == nil ? "" : "[Windows] "
            if let image = item.image { return "\(origin)画像 \(image.width)×\(image.height)" }
            // 巨大なテキストで描画が重くならないよう先頭だけ出す（コピーは全文）。2 行表示なので改行は詰める
            return origin + String(item.text.prefix(500))
                .components(separatedBy: .newlines)
                .joined(separator: " ")
        }
    }

    private func kindSymbol(_ entry: SideNotchEntry) -> String {
        switch entry {
        case .voice: return "mic"
        case .clip(let item): return item.image == nil ? "doc.on.clipboard" : "photo"
        }
    }

    private func imageURL(_ entry: SideNotchEntry) -> URL? {
        guard case .clip(let item) = entry else { return nil }
        return clipboard.imageURL(for: item)
    }

    // MARK: フッタ

    private var footer: some View {
        HStack {
            Button {
                onOpenHome()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "house")
                    Text("ホームを開く").font(.system(size: 12))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("ホーム画面を開く")

            Spacer()
            // 全消去ボタンはここには置かない（v3.2）。履歴の全削除はホーム画面の「最近の履歴」からのみ行う。
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    // MARK: 空状態

    private var emptyState: some View {
        VStack {
            Spacer()
            // 検索中でヒット無しか、そもそも履歴が空かでメッセージを出し分ける
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("「\(query)」に一致する履歴はありません。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                Text(emptyMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                // クリップボードを含む絞り込みで記録が OFF なら、空の理由を 1 行添える
                if filter != .voice, !clipboard.isRunning {
                    Text("クリップボードの履歴は記録しない設定になっています。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
    }

    /// 絞り込みごとの空状態の文言
    private var emptyMessage: String {
        switch filter {
        case .all: return "音声入力やコピーをすると、ここに履歴が残ります。\nクリックでコピーできます。"
        case .voice: return "音声入力すると、ここに履歴が残ります。\nクリックでコピーできます。"
        case .clipboard: return "コピーすると、ここに履歴が残ります。\nクリックでコピーできます。"
        }
    }

    // MARK: 動作

    /// 履歴テキストをクリップボードへコピーし、その行に一時フィードバックを出す。
    /// NSPasteboard 経由なのでフォーカスを奪わない（前面アプリの入力状態を壊さない）。
    private func copy(_ entry: SideNotchEntry) {
        let pasteboard = NSPasteboard.general
        if let url = imageURL(entry) {
            // 読めなければ、いまのクリップボードを消さずに何もしない
            guard let png = try? Data(contentsOf: url) else { return }
            pasteboard.clearContents()
            pasteboard.setData(png, forType: .png)
        } else {
            pasteboard.clearContents()
            pasteboard.setString(entry.text, forType: .string)
        }
        // パネルからのコピーをクリップボード履歴に記録し直さない（並びが変わったり重複したりしないように）
        pasteboard.setData(Data(), forType: ClipboardHistoryStore.transientType)
        copiedId = entry.id
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedId == entry.id { copiedId = nil }
        }
    }

    // MARK: 共通ヘルパ（HomeView と同方針・この画面に閉じて持つ）

    /// bundleID からアプリアイコンを描画する（解決できなければ汎用アイコン）
    @ViewBuilder
    static func appIconView(bundleID: String?, size: CGFloat) -> some View {
        if let icon = appIcon(bundleID: bundleID) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
        } else {
            Image(systemName: "app.dashed")
                .font(.system(size: size * 0.8))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
        }
    }

    /// bundleID → アイコンの解決結果キャッシュ（未解決も含めて保持し、同じ bundleID を
    /// 何度も LaunchServices / ディスクへ問い合わせない）。SwiftUI の描画はメインスレッドのみなのでロック不要。
    private static var appIconCache: [String: NSImage?] = [:]

    /// bundleID から実行ファイルのアイコンを解決する（未インストール等で見つからなければ nil）
    private static func appIcon(bundleID: String?) -> NSImage? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        if let cached = appIconCache[bundleID] { return cached }
        let icon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
        appIconCache[bundleID] = icon
        return icon
    }

    /// 相対時刻フォーマッタ（「3 分前」等・日本語短縮表記）
    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.unitsStyle = .short
        return f
    }()
}

// MARK: - サイドノッチの常駐コントローラ

/// スリット（常駐パネル）と履歴パネルの生成・配置・状態連動を管理する。
/// StatusItemController が所有し、AppState の録音状態と config.sideNotchEnabled を橋渡しする。
@MainActor
final class SideNotchController {

    private let history: HistoryStore
    private let clipboard: ClipboardHistoryStore
    private let config: ConfigStore
    /// 「ホームを開く」で呼ぶ（StatusItemController.showHome）
    private let onOpenHome: () -> Void
    private let onRequestFetch: () -> Void

    /// 常駐スリットのパネル（幅は狭いが、ホバー / クリックを受けるため mouse は透過しない）
    private var slitPanel: NSPanel?
    private var slitView: SideNotchSlitView?
    /// クリックで開く履歴パネル
    private var historyPanel: NSPanel?
    /// 履歴パネル外のクリックで閉じるためのグローバル監視（開いている間だけ張る）
    private var outsideClickMonitor: Any?

    private var cancellables: Set<AnyCancellable> = []

    /// スリットパネルのサイズ（バー本体＋ホバー拡大＋録音グローの余白を含む）
    private static let slitPanelWidth: CGFloat = 12
    private static let slitPanelHeight: CGFloat = SideNotchSlitView.slitHeight + 16

    init(
        history: HistoryStore,
        clipboard: ClipboardHistoryStore,
        config: ConfigStore,
        onOpenHome: @escaping () -> Void,
        onRequestFetch: @escaping () -> Void = {}
    ) {
        self.history = history
        self.clipboard = clipboard
        self.config = config
        self.onOpenHome = onOpenHome
        self.onRequestFetch = onRequestFetch

        // 表示トグルの購読。@Published は購読時に現在値を即時に流すため、初期表示もここで決まる。
        config.$sideNotchEnabled
            .sink { [weak self] enabled in self?.applyEnabled(enabled) }
            .store(in: &cancellables)

        // 画面構成が変わったら位置を再計算する（解像度変更・外部ディスプレイ着脱）
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.repositionAll() }
        }
    }

    // MARK: 録音状態の反映

    /// AppState の録音状態をスリットの点灯に反映する（StatusItemController から呼ぶ）
    func setRecording(_ recording: Bool) {
        slitView?.setRecording(recording)
    }

    // MARK: 表示切替

    /// 表示トグルの反映。ON でスリットを出し、OFF で履歴パネルごと隠す。
    private func applyEnabled(_ enabled: Bool) {
        if enabled {
            showSlit()
        } else {
            closeHistory()
            slitPanel?.orderOut(nil)
        }
    }

    /// スリットを表示する（無ければ生成）。フォーカスは奪わない。
    private func showSlit() {
        if slitPanel == nil { makeSlitPanel() }
        positionSlit()
        slitPanel?.orderFrontRegardless()
    }

    private func makeSlitPanel() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.slitPanelWidth, height: Self.slitPanelHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false   // クリック透過防止（v3.2）: スリットはマウスイベントを必ず受ける
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let view = SideNotchSlitView(
            frame: NSRect(x: 0, y: 0, width: Self.slitPanelWidth, height: Self.slitPanelHeight)
        )
        view.onClick = { [weak self] in self?.toggleHistory() }
        panel.contentView = view
        slitPanel = panel
        slitView = view
    }

    /// スリットを画面左端・垂直中央へ置く
    private func positionSlit() {
        guard let slitPanel, let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let x = visible.minX
        let y = visible.midY - Self.slitPanelHeight / 2
        slitPanel.setFrame(
            NSRect(x: x, y: y, width: Self.slitPanelWidth, height: Self.slitPanelHeight),
            display: true
        )
    }

    // MARK: 履歴パネルの開閉

    /// スリットクリックで開閉をトグルする
    private func toggleHistory() {
        if historyPanel?.isVisible == true {
            closeHistory()
        } else {
            openHistory()
        }
    }

    /// 履歴パネルを開く（デバッグ用にも公開）。makeKey せず前面のフォーカスを奪わない。
    func openHistory() {
        guard config.sideNotchEnabled else { return }
        onRequestFetch()
        if historyPanel == nil { makeHistoryPanel() }
        positionHistory()
        historyPanel?.orderFrontRegardless()
        // 検索フィールドへキー入力を届けるためキーウィンドウにする（.nonactivatingPanel なのでアプリは前面化しない）
        historyPanel?.makeKey()
        // 開いている間だけ、他アプリのクリックで閉じるグローバル監視を張る
        if outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.closeHistory() }
            }
        }
    }

    /// 履歴パネルを閉じる（グローバル監視も外す）。
    /// 次に開くとき検索クエリを初期化し検索フィールドへ再フォーカスできるよう、パネルは破棄して作り直す。
    func closeHistory() {
        historyPanel?.orderOut(nil)
        historyPanel = nil
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    private func makeHistoryPanel() {
        // パネルはガラス島の影ぶんだけ内容より一回り大きい（padding 12 × 2）
        let width = SideNotchHistoryView.panelWidth + 24
        let height = SideNotchHistoryView.panelHeight + 24
        // canBecomeKey=true のサブクラスにして検索フィールドへ入力できるようにする（.nonactivatingPanel は維持）
        let panel = SideNotchHistoryPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear            // 背後のデスクトップ/他アプリをガラスがサンプルできる
        panel.hasShadow = false                   // 影は glassIsland 側で描く
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false          // クリック透過防止（v3.2）: パネルはマウスイベントを必ず受ける
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let view = FirstMouseHostingView(
            rootView: SideNotchHistoryView(
                history: history,
                clipboard: clipboard,
                onOpenHome: { [weak self] in
                    // ホームを開く前にパネルを閉じる（重ならないように）
                    self?.closeHistory()
                    self?.onOpenHome()
                },
                onClose: { [weak self] in self?.closeHistory() }
            )
            .tint(Brand.signal)  // システムのアクセントではなくブランドの灯り
        )
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        panel.contentView = view
        historyPanel = panel
    }

    /// 履歴パネルをスリットの右隣・垂直中央へ置く（画面外へはみ出さないよう clamp）
    private func positionHistory() {
        guard let historyPanel, let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = historyPanel.frame.size
        let x = visible.minX  // 島は padding ぶん内側に浮くので、スリットのすぐ右に見える
        let unclampedY = visible.midY - size.height / 2
        let y = min(max(unclampedY, visible.minY), visible.maxY - size.height)
        historyPanel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }

    // MARK: 位置の再計算

    /// 画面構成変更時にスリットと（開いていれば）履歴パネルを置き直す
    private func repositionAll() {
        if slitPanel?.isVisible == true { positionSlit() }
        if historyPanel?.isVisible == true { positionHistory() }
    }
}
