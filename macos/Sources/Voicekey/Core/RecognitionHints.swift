//
//  RecognitionHints.swift
//  辞書の「直したい表記」を、認識エンジンへ先に渡す単語リストにする
//
//  辞書の置き換えは、聞き間違えた後で文字を直す仕組み。こちらはその手前で、変換先の言葉を
//  ヒントとして渡し、エンジンが最初からその言葉として聞き取りやすくする（2026-12-01 本人指示）。
//  渡せるのは Soniox（context.terms）・OpenAI（gpt-transcribe の keywords[]）・Groq（prompt）だけ。
//  通信の往復は増えない。Soniox と OpenAI は渡した言葉の分だけ料金がかかるので、
//  設定のスイッチは既定でオフにしてある（オンにするのは本人）。
//  規則は Windows 版 recognition_hints.py と同じ（片方だけ変えない）。
//

import Foundation

enum RecognitionHints {
    /// 1 語の長さの上限。文や長い言い回しはヒントに向かない（Soniox の文書も文を入れないよう書いている）
    static let maxTermLength = 40
    /// Groq の prompt の上限（UTF-8 のバイト数）。1 バイトでも超えると HTTP 400 で認識ごと失敗する
    /// （2026-12-01 実測。896 は通り 897 は「prompt length must be 896 characters or fewer」）
    static let groqPromptByteLimit = 896
    /// Soniox の context は 8,000 トークンまで（超えると invalid_request で認識ごと失敗する）。
    /// 1 トークンは 1 バイト以上なので、スロットのプロンプトと合わせたバイト数で余裕を持って止める
    static let sonioxContextByteLimit = 6000
    /// OpenAI の keywords[] に入れる合計の上限（UTF-8 のバイト数）。件数・長さの上限は公式の文書に
    /// 書かれていない（2026-12-01 確認）ので、料金と失敗を避けるため控えめに止める
    static let openAIKeywordByteLimit = 2000
    /// 1 語ごとに上乗せして数えるバイト数（Soniox・OpenAI）。送るときは語のほかに区切りや欄の分が付くので、
    /// 1〜2 文字の短い語が大量に並んでも件数が膨らんで上限を超えないようにする
    static let perTermOverheadBytes = 4

    /// 単語リストを渡せるエンジンか
    static func supports(_ backend: Backend) -> Bool {
        backend == .soniox || backend == .groq || backend == .openai
    }

    /// Soniox の context.terms に入れる言葉（スロットのプロンプトと合わせて上限に収まる分だけ）
    static func sonioxTerms(_ terms: [String], prompt: String) -> [String] {
        fitting(terms, byteBudget: sonioxContextByteLimit - prompt.utf8.count, separatorBytes: perTermOverheadBytes)
    }

    /// OpenAI（gpt-transcribe）の keywords[] に入れる言葉
    static func openAIKeywords(_ terms: [String]) -> [String] {
        fitting(terms, byteBudget: openAIKeywordByteLimit, separatorBytes: perTermOverheadBytes)
    }

    /// 辞書から、エンジンへ渡す言葉を取り出す（有効な行の変換先。上から順・重複なし）
    static func terms(from rules: [ReplacementRule]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        // 置き換えの本体（ConfigStore.applyReplacements）と同じ条件の行だけを使う
        for rule in rules where rule.enabled && !rule.from.isEmpty {
            let term = rule.to.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isUsable(term), seen.insert(term).inserted else { continue }
            result.append(term)
        }
        return result
    }

    /// ヒントとして渡してよい言葉か。
    /// 空（その語を消す行）・長い文・文字を含まないもの（数字や記号だけ）・アドレスの類は渡さない。
    /// 改行やタブなどの制御文字を含む言葉も渡さない（エンジンが要求ごと拒否すると認識そのものが失敗する）
    static func isUsable(_ term: String) -> Bool {
        guard !term.isEmpty, term.count <= maxTermLength else { return false }
        guard term.contains(where: \.isLetter) else { return false }
        guard !term.contains(where: \.isNewline) else { return false }
        guard !term.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return false }
        return !term.contains("@") && !term.contains("://") && !term.contains("<") && !term.contains(">")
    }

    /// 上から順に、合計が上限に収まるところまでを返す（1 語ごとに区切りのぶんも数える）
    static func fitting(_ terms: [String], byteBudget: Int, separatorBytes: Int = 0) -> [String] {
        var used = 0
        var result: [String] = []
        for term in terms {
            let cost = term.utf8.count + (result.isEmpty ? 0 : separatorBytes)
            if used + cost > byteBudget { break }
            used += cost
            result.append(term)
        }
        return result
    }

    /// 文の後ろに言葉を「、」区切りで足す。合計が上限を超える手前で止める（1 語も入らなければ元の文のまま）
    static func appending(_ terms: [String], to base: String, byteLimit: Int) -> String {
        let lead = base.isEmpty ? "" : " "
        let separator = "、"
        let budget = byteLimit - base.utf8.count - lead.utf8.count
        let fitted = fitting(terms, byteBudget: budget, separatorBytes: separator.utf8.count)
        return fitted.isEmpty ? base : base + lead + fitted.joined(separator: separator)
    }

    /// 上限のバイト数に収まるよう、文字の切れ目で後ろを切る
    static func truncated(_ text: String, byteLimit: Int) -> String {
        guard text.utf8.count > byteLimit else { return text }
        var result = ""
        var used = 0
        for character in text {
            let size = String(character).utf8.count
            if used + size > byteLimit { break }
            used += size
            result.append(character)
        }
        return result
    }
}
