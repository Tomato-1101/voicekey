//
//  DictionaryImport.swift
//  ユーザー辞書（置き換えルール）の取り込み・突き合わせ・書き出し（UI から独立した純ロジック）
//
//  2026-11-29 本人指示。AI に出させた「聞き取られた表記 → 直したい表記」の答えをそのまま貼って
//  辞書へ入れられるようにする。AI の答えは箇条書き・番号・表・かぎかっこ・コードフェンスなど
//  飾りが付きがちなので、飾りを取ってから読む。文言と規則は Windows 版と同じ（仕様書が正本）。
//  画面（`UI/DictionaryImportSheet.swift`）はここの結果を表示するだけにして、規則はテストで固定する。
//

import Foundation

enum DictionaryImport {

    // MARK: - 取り込みの書式（パーサ）

    /// 取り込む候補 1 件（from → to）
    struct Entry: Equatable {
        var from: String
        var to: String
    }

    /// 貼り付けた文を読んだ結果
    struct ParseResult: Equatable {
        /// 読めた候補（同じ from は後の行で置き換え済み）
        var entries: [Entry]
        /// 読めなかった行の数（区切りが無い・from が空。捨てて件数だけ返す）
        var unreadableLines: Int
    }

    /// 区切り記号（行の中で最初に現れたものを使う。タブも区切り）
    private static let separators = ["→", "->", "=>", "⇒", "\t"]

    /// 表の見出し行とみなすセルの語（大小無視。どちらかのセルが一致したら見出し）
    private static let headerWords: Set<String> = [
        "聞き取られた表記", "直したい表記", "変換元", "変換先", "from", "to", "誤", "正",
    ]

    /// 全体を囲む記号の組（1 重だけ取る。最初に一致した組だけを外す）
    private static let quotePairs: [(String, String)] = [
        ("**", "**"), ("`", "`"), ("\"", "\""), ("'", "'"), ("「", "」"), ("『", "』"),
    ]

    /// 貼り付けた文（またはファイルの中身）を 1 行 1 件として読む
    static func parse(_ text: String) -> ParseResult {
        // 同じ from の前の行を捨てるため、捨てた位置は nil にしておき最後に詰める
        var entries: [Entry?] = []
        // from → entries の中の位置。行ごとに配列を探し直すと行数の 2 乗の時間がかかり、
        // 1MB・十数万行の文を貼ると画面が固まる（読み直しは 1 文字打つたびに走る）
        var position: [String: Int] = [:]
        var unreadable = 0
        // 貼り付けた文の先頭に BOM が付いていることがある（1 行目の from に混ざるので取る。Windows 版と同じ）
        let body = text.drop { $0 == "\u{FEFF}" }
        // `\r\n` も 1 文字の改行として扱われる（Character.isNewline）
        for rawLine in body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if isIgnorable(line) { continue }
            let parsed: Entry?
            if line.hasPrefix("|") {
                // Markdown の表の行。見出し行は読み飛ばす（読めなかった行には数えない）
                switch parseTableRow(line) {
                case .header: continue
                case .entry(let entry): parsed = entry
                case .unreadable: parsed = nil
                }
            } else {
                parsed = parseArrowLine(stripDecoration(line))
                // AI は答えの冒頭に書式の見本「聞き取られた表記 → 直したい表記」を復唱しがち。
                // 両側とも見出し語の行は候補にしない（読めなかった行にも数えない）
                if let entry = parsed,
                   headerWords.contains(entry.from.lowercased()), headerWords.contains(entry.to.lowercased()) {
                    continue
                }
            }
            guard let entry = parsed, !entry.from.isEmpty else {
                unreadable += 1
                continue
            }
            // 同じ from が複数あれば後の行を採用する（前の行は捨て、並びも後の行の位置にする）
            if let old = position[entry.from] { entries[old] = nil }
            position[entry.from] = entries.count
            entries.append(entry)
        }
        return ParseResult(entries: entries.compactMap { $0 }, unreadableLines: unreadable)
    }

    /// 読み飛ばす行か（空行・`#` で始まる行・表の罫線だけの行・コードフェンスだけの行）
    private static func isIgnorable(_ line: String) -> Bool {
        if line.isEmpty || line.hasPrefix("#") { return true }
        // コードフェンス。AI は ```text のように言語名を付けがちなので、英数字の言語名までは同じ扱いにする。
        // 中にフェンスを含む文を包むときは ```` のように 4 個以上になるので、3 個以上を同じ扱いにする
        if line.range(of: #"^`{3,}[A-Za-z0-9_+\-]*$"#, options: .regularExpression) != nil { return true }
        // 表の罫線（|---|:---:| など）。`-` を含み、`|` `-` `:` 空白だけでできている行
        if line.contains("-"), line.contains("|"),
           line.allSatisfy({ $0 == "|" || $0 == "-" || $0 == ":" || $0 == " " || $0 == "\t" }) {
            return true
        }
        return false
    }

    /// 行頭の飾り（`- ` `* ` `・` `• ` と `1. ` `1) ` の番号）を取る
    private static func stripDecoration(_ line: String) -> String {
        var s = line
        if let r = s.range(of: #"^(?:[-*•]\s+|・\s*)"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        if let r = s.range(of: #"^\d+[.)]\s+"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        return s
    }

    /// `from → to` の形の行を読む（区切りが無ければ nil）
    private static func parseArrowLine(_ line: String) -> Entry? {
        var best: Range<String.Index>?
        for sep in separators {
            if let r = line.range(of: sep), best == nil || r.lowerBound < best!.lowerBound {
                best = r
            }
        }
        guard let sep = best else { return nil }
        return Entry(from: clean(String(line[..<sep.lowerBound])), to: clean(String(line[sep.upperBound...])))
    }

    /// 表の行を読んだ結果
    private enum TableRow {
        case header
        case entry(Entry)
        case unreadable
    }

    /// `| ボイスキー | voicekey |` を読む（セルがちょうど 2 つのときだけ候補）
    private static func parseTableRow(_ line: String) -> TableRow {
        var cells = line.split(separator: "|", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
        // 行頭の `|` の手前と、行末の `|` の後ろにできる空のセルを落とす
        if cells.first?.isEmpty == true { cells.removeFirst() }
        if line.hasSuffix("|"), cells.last?.isEmpty == true { cells.removeLast() }
        guard cells.count == 2 else { return .unreadable }
        let from = clean(cells[0])
        let to = clean(cells[1])
        if headerWords.contains(from.lowercased()) || headerWords.contains(to.lowercased()) {
            return .header
        }
        return .entry(Entry(from: from, to: to))
    }

    /// 前後の空白を取り、全体を囲む記号を 1 重だけ取る
    private static func clean(_ value: String) -> String {
        let s = value.trimmingCharacters(in: .whitespaces)
        for (open, close) in quotePairs where s.count >= open.count + close.count
            && s.hasPrefix(open) && s.hasSuffix(close) {
            return String(s.dropFirst(open.count).dropLast(close.count)).trimmingCharacters(in: .whitespaces)
        }
        return s
    }

    // MARK: - 既存の辞書との突き合わせ

    /// 候補の状態
    enum Status: Equatable {
        /// 同じ from が辞書に無い
        case new
        /// 同じ from があり to が違う（今の to を持つ）
        case overwrite(current: String)
        /// 同じ from・同じ to がある
        case registered
        /// from と to が同じ
        case sameText
    }

    /// 画面に出す候補 1 件
    struct Candidate: Identifiable, Equatable {
        /// from は候補の中で重ならない（パーサが後の行で置き換え済み）ので ID に使う
        var id: String { entry.from }
        let entry: Entry
        let status: Status
        /// 2 文字以下の語（別の言葉の一部まで置き換えやすい）
        let isShort: Bool

        /// 選べるか（登録済み・同じ文字は選べない）
        var isSelectable: Bool {
            switch status {
            case .new, .overwrite: return true
            case .registered, .sameText: return false
            }
        }

        /// 既定でチェックを入れるか（短い語は選べるが既定は OFF）
        var isSelectedByDefault: Bool { isSelectable && !isShort }

        /// 一覧に出す注記（固定文言。無ければ nil。上書きかつ短い語は 2 つを続けて出す）
        var note: String? {
            var notes: [String] = []
            switch status {
            case .new: break
            case .overwrite(let current):
                notes.append("いまは「\(current)」に置き換えています。取り込むと上書きします。")
            case .registered: notes.append("登録済みです。")
            case .sameText: notes.append("変換元と変換先が同じです。")
            }
            if isSelectable, isShort {
                notes.append("短い語です。別の言葉の一部まで置き換えることがあります。")
            }
            return notes.isEmpty ? nil : notes.joined(separator: " ")
        }
    }

    /// 短い語とみなす長さ（書記素＝見た目の 1 文字で数える）
    static let shortWordMaxLength = 2

    /// 読めた候補を今の辞書と突き合わせて状態を付ける
    static func candidates(for entries: [Entry], existing: [ReplacementRule]) -> [Candidate] {
        let current = firstRuleIndex(existing)
        return entries.map { entry in
            let status: Status
            if entry.from == entry.to {
                status = .sameText
            } else if let index = current[entry.from] {
                let rule = existing[index]
                status = rule.to == entry.to ? .registered : .overwrite(current: rule.to)
            } else {
                status = .new
            }
            // Swift の String.count は書記素の数
            return Candidate(entry: entry, status: status, isShort: entry.from.count <= shortWordMaxLength)
        }
    }

    /// from → 辞書の中で最初に出てくる行の位置（重複していれば上の行＝先に当たる行）。
    /// 照合は文字どおり（前後の空白も含める）。置き換えの本体（`applyReplacements`）が from をそのまま探すので、
    /// 「 foo 」の行と「foo」の候補は別のルール（空白を無視して合わせると、取り込んだ語が効かない行を上書きする）。
    /// Windows 版も文字どおりに照合する。候補ごとに配列を探し直さないよう、表にして引く
    private static func firstRuleIndex(_ rules: [ReplacementRule]) -> [String: Int] {
        var index: [String: Int] = [:]
        for (i, rule) in rules.enumerated() where index[rule.from] == nil {
            index[rule.from] = i
        }
        return index
    }

    /// 選んだ候補を辞書へ入れた結果を返す（新規は末尾に有効で足す・上書きは既存行の to を置き換えて有効にする）
    static func apply(_ selected: [Candidate], to rules: [ReplacementRule]) -> [ReplacementRule] {
        var result = rules
        var index = firstRuleIndex(result)
        for candidate in selected where candidate.isSelectable {
            let from = candidate.entry.from
            if let i = index[from] {
                result[i].to = candidate.entry.to
                result[i].enabled = true
            } else {
                index[from] = result.count
                result.append(ReplacementRule(from: from, to: candidate.entry.to, enabled: true))
            }
        }
        return result
    }

    /// 一覧の下の集計（固定文言）
    static func summary(candidateCount: Int, selectedCount: Int, unreadableLines: Int) -> String {
        "候補 \(candidateCount) 件（選択 \(selectedCount) 件）・読めなかった行 \(unreadableLines) 行"
    }

    // MARK: - 書き出し

    /// 書き出しの先頭行
    static let exportHeader = "# voicekey ユーザー辞書（聞き取られた表記 → 直したい表記）"
    /// 保存の既定ファイル名
    static let exportFileName = "voicekey-dictionary.txt"

    /// 辞書を取り込みと同じ書式の文にする（登録順・無効の行は行頭に `# `）。from が空の行は書かない
    static func export(_ rules: [ReplacementRule]) -> String {
        var lines = [exportHeader]
        for rule in rules where !rule.from.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let line = "\(rule.from) → \(rule.to)"
            lines.append(rule.enabled ? line : "# " + line)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 書き出しに入る件数（from が空の行は書かないので数えない）
    static func exportCount(_ rules: [ReplacementRule]) -> Int {
        rules.filter { !$0.from.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
    }

    /// 書き出しをコピーしたときのメッセージ（固定文言）
    static func exportCopiedMessage(count: Int) -> String { "辞書 \(count) 件をコピーしました。" }
    /// 書き出しを保存したときのメッセージ（固定文言）
    static func exportSavedMessage(count: Int) -> String { "辞書 \(count) 件を保存しました。" }
    /// 書き出しの保存に失敗したときのメッセージ（固定文言）
    static let exportFailedMessage = "保存できませんでした。保存先を変えて試してください。"
    /// ファイルを読めなかったときのメッセージ（固定文言。Windows 版と同じ文。細かい理由は行動ログに出す）
    static let readFailedMessage = "読めませんでした（UTF-8 のテキストで 1MB 以下のファイルだけ読めます）。"
    /// 変換先が空の候補（その語を消すルール）の見せ方（Windows 版と同じ）
    static let emptyTargetLabel = "（消す）"

    // MARK: - ファイルを読む

    /// 読み込むファイルの上限（1MB。辞書としては十分大きく、誤って巨大なファイルを開いても固まらない）
    static let maxFileBytes = 1_000_000

    /// ファイルを読めなかった理由（行動ログに 1 行だけ出す。本文は出さない）
    enum ReadError: Error, Equatable {
        case notRegularFile
        case tooLarge
        case notUTF8
        case unreadable

        /// ログ用の短い理由
        var reason: String {
            switch self {
            case .notRegularFile: return "ファイルではありません"
            case .tooLarge: return "1MB を超えています"
            case .notUTF8: return "UTF-8 のテキストではありません"
            case .unreadable: return "開けません"
            }
        }
    }

    /// 取り込み用にテキストファイルを読む（通常ファイル・1MB 以下・UTF-8 のときだけ）
    static func readText(at url: URL) -> Result<String, ReadError> {
        // シンボリックリンクは指す先で判定する（指す先が通常ファイルなら読む）
        let resolved = url.resolvingSymlinksInPath()
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else { return .failure(.notRegularFile) }
        if let size = values.fileSize, size > maxFileBytes { return .failure(.tooLarge) }
        // 上限 + 1 バイトまでしか読まない。サイズが取れない・読んでいる間に伸びるファイルでも、
        // メモリに載せる量が上限で止まる（全部読んでから大きさを見ると、その前に載せてしまう）
        guard let handle = try? FileHandle(forReadingFrom: resolved) else { return .failure(.unreadable) }
        defer { try? handle.close() }
        let data: Data
        do {
            // 空のファイルは nil が返る（読めなかったのとは別）
            data = try handle.read(upToCount: maxFileBytes + 1) ?? Data()
        } catch {
            return .failure(.unreadable)
        }
        guard data.count <= maxFileBytes else { return .failure(.tooLarge) }
        guard let text = String(data: data, encoding: .utf8) else { return .failure(.notUTF8) }
        // 先頭の BOM は 1 行目の from に混ざるので取る
        return .success(text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text)
    }
}

/// `voicekey://dictionary-import?path=<絶対パス>` の解析（AI エージェントが作ったファイルを取り込み画面に出す・Mac のみ）
///
/// ログイン用の `voicekey://auth...` とは host で分ける（LoginCoordinator の経路は変えない）。
enum DictionaryImportURL {
    static let scheme = "voicekey"
    static let host = "dictionary-import"

    /// 辞書取り込みの URL なら、読むファイルの絶対パス（整えたもの）を返す。違う URL・不正なら nil
    static func filePath(from url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == scheme,
              components.host?.lowercased() == host,
              components.path.isEmpty || components.path == "/" else { return nil }
        // path は 1 つだけ受ける（複数あるとどれを読むか曖昧）
        let paths = (components.queryItems ?? []).filter { $0.name == "path" }
        guard paths.count == 1, let path = paths[0].value, path.hasPrefix("/"),
              !path.contains("\u{0}") else { return nil }
        return (path as NSString).standardizingPath
    }
}
