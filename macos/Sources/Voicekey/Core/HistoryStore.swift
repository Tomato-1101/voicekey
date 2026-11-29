//
//  HistoryStore.swift
//  音声入力履歴の保持と永続化
//
//  文字起こし（整形後）のテキストを新しい順に最大 limit 件（既定 200・設定で変更可）保持し、設定・ホーム・
//  サイドノッチから再コピー/再貼り付けできるようにする。各エントリには貼り付け先
//  アプリ（bundleID・名前）と文字数のメタデータを持たせる。
//  アプリを再起動しても残るよう Application Support に JSON で保存する。
//

import Foundation
import os.log

private let log = Logger(subsystem: "com.voicekey.app", category: "history")

/// 音声入力 1 回分の履歴エントリ。
/// appBundleID / appName は貼り付け先アプリ（旧データには無いので Optional）、
/// device は作成元（旧データの nil は自端末扱い）、
/// characters は出力文字数（旧データには無いので読み込み時に text から補完する）。
struct HistoryItem: Codable, Identifiable, Equatable {
    let id: UUID
    let text: String
    let date: Date
    let device: String?
    let appBundleID: String?
    let appName: String?
    let characters: Int
    /// 音声認識そのままの文（整形・数字の正規化・記号削除・辞書置換・翻訳の前）。
    /// 「AI に提案をもらう」で聞き間違いを探す材料にする。`text` と同じなら持たない（nil＝キーごと保存しない）。
    /// 画面には出さず、同期（HistorySync）にも送らない（`CloudItem.init(item:)` は写さない）
    var raw: String? = nil
}

extension HistoryItem {
    /// 旧 JSON（appBundleID / appName / characters が無い形式）からも読めるよう
    /// 全項目を decodeIfPresent で読む。本体宣言内に書くと memberwise init が消えるため extension に置く。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date()
        device = try c.decodeIfPresent(String.self, forKey: .device)
        appBundleID = try c.decodeIfPresent(String.self, forKey: .appBundleID)
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        // 旧データは文字数を持たないので text の文字数で補完する
        let decodedText = text
        characters = try c.decodeIfPresent(Int.self, forKey: .characters) ?? decodedText.count
        // 旧データには無い（nil のまま）
        raw = try c.decodeIfPresent(String.self, forKey: .raw)
    }
}

/// 音声入力履歴のストア。
/// 追加・消去のたびに自動保存される（設定 UI が @Published を購読して即時反映）。
@MainActor
final class HistoryStore: ObservableObject {

    /// 保持する最大件数（超過分は古いものから捨てる）。設定で変えられ、下げたら即座に切り詰めて保存する
    var limit: Int {
        didSet {
            guard limit != oldValue else { return }
            if items.count > limit {
                items.removeLast(items.count - limit)
                save()
            } else {
                // 増やしたときもクラウド分を含む表示用一覧の上限が変わるので作り直す
                recomputeAllItems()
            }
        }
    }

    /// 履歴（新しい順）
    @Published private(set) var items: [HistoryItem] = [] {
        didSet { recomputeAllItems() }
    }
    /// 同期サーバーから受信した他端末由来の履歴
    @Published private(set) var cloudItems: [HistoryItem] = [] {
        didSet { recomputeAllItems() }
    }

    /// ローカルを優先してクラウド履歴を重ねた表示用一覧（日時降順・最大 limit 件）。
    /// アクセスのたびに sort/filter するのは重いので、items/cloudItems の didSet でだけ再計算する。
    @Published private(set) var allItems: [HistoryItem] = []

    private func recomputeAllItems() {
        let localIDs = Set(items.map(\.id))
        let remote = cloudItems.filter { !localIDs.contains($0.id) && $0.device != "mac" }
        allItems = Array((items + remote).sorted { $0.date > $1.date }.prefix(limit))
    }

    /// 追加完了通知。同期クライアントはここから非同期キューへ積むだけにする。
    var onAdd: ((HistoryItem) -> Void)?

    private let fileURL: URL
    /// 壊れたファイルを退避できなかった（＝元ファイルが残っている）ので保存しない
    private var saveBlocked = false

    /// - Parameter directory: 保存先ディレクトリ（テスト時に一時ディレクトリを注入する）。
    ///   nil なら本番の ~/Library/Application Support/voicekey を使う。
    /// - Parameter limit: 保持する最大件数
    init(directory: URL? = nil, limit: Int = 200) {
        self.limit = limit
        let dir = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("voicekey", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("history.json")
        let loaded = Self.load(from: fileURL, limit: limit)
        items = loaded.items
        saveBlocked = loaded.saveBlocked
        // 自身の init 内の代入では didSet が走らないため、表示用一覧をここで一度作る
        recomputeAllItems()
    }

    /// 保存済み JSON を読み込む。新形式（構造体配列）を第一に試し、読めなければ
    /// 旧・単純な文字列配列としても試す。どちらでも読めなければ空で開始（クラッシュしない）。
    private static func load(from fileURL: URL, limit: Int) -> (items: [HistoryItem], saveBlocked: Bool) {
        // 空で始めてよいのはファイルが無いときだけ。あるのに読めない（権限・一時的な I/O エラー）ときに
        // 空のまま保存すると中身を上書きして消すので、退避もせず保存だけ止める
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return ([], false) }
        guard let data = try? Data(contentsOf: fileURL) else {
            log.error("履歴ファイルを読めないため、上書きしないよう保存を止めます")
            return ([], true)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // 新形式（[HistoryItem]）。HistoryItem.init(from:) が旧「id/text/date のみ」も吸収する
        if let loaded = try? decoder.decode([HistoryItem].self, from: data) {
            return (Array(loaded.prefix(limit)), false)
        }
        // さらに古い「文字列配列」形式のフォールバック（Windows 版由来の互換）
        if let strings = try? decoder.decode([String].self, from: data) {
            let items = strings.prefix(limit).map {
                HistoryItem(id: UUID(), text: $0, date: Date(),
                            device: nil, appBundleID: nil, appName: nil, characters: $0.count)
            }
            return (Array(items), false)
        }
        // どちらでも読めない＝壊れている。空で開始すると次の保存で元の履歴を上書きして消すので退避する。
        // 退避できなければ元ファイルを守るため、このあと保存しない
        let moved = CorruptFileQuarantine.quarantine(fileURL, label: "履歴ファイル")
        return ([], moved == nil)
    }

    /// 履歴に 1 件追加する（空テキストは無視）。貼り付け先アプリのメタデータを付ける。
    /// - Parameter raw: 音声認識そのままの文。`text` と同じ・空なら持たない
    func add(_ text: String, raw: String? = nil, appBundleID: String? = nil, appName: String? = nil) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let keptRaw = (raw?.isEmpty ?? true) || raw == text ? nil : raw
        let item = HistoryItem(
            id: UUID(), text: text, date: Date(),
            device: "mac", appBundleID: appBundleID, appName: appName, characters: text.count,
            raw: keptRaw
        )
        items.insert(item, at: 0)
        if items.count > limit {
            items.removeLast(items.count - limit)
        }
        save()
        onAdd?(item)
    }

    /// 同期クライアントが受信キャッシュを差し替える。
    func setCloudItems(_ newItems: [HistoryItem]) {
        cloudItems = newItems
    }

    private func save() {
        guard !saveBlocked else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(items)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            log.error("履歴の保存に失敗: \(error.localizedDescription)")
        }
    }
}
