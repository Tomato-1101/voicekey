//
//  DictionarySuggestion.swift
//  「AI に提案をもらう」の依頼文を組み立てる（UI から独立した純関数）
//
//  2026-11-29 本人指示。音声入力の履歴（認識の原文つき）と今の辞書を 1 つの依頼文にまとめて
//  クリップボードへ写し、利用者が Claude や ChatGPT に貼って聞き間違いの候補を出してもらう。
//  voicekey 自身は AI を呼ばない（課金・送信先を利用者が選べるようにするため）。
//  答えは「聞き取られた表記 → 直したい表記」の形で返るので、そのまま「取り込み」に貼れる。
//  依頼文は Windows 版と一字一句同じ（仕様書が正本）。
//

import Foundation

enum DictionarySuggestion {

    /// 依頼文全体の上限（文字数）。AI のチャット欄に貼れる長さに収める
    static let maxCharacters = 30_000

    /// 依頼文のひな形（`{辞書}` `{履歴}` を差し込む）
    static let template = """
        これは音声入力アプリ voicekey の入力履歴です。音声認識の聞き間違いを見つけて、ユーザー辞書（置き換えルール）に足すとよい候補を提案してください。

        やること:
        - 履歴を読み、文脈から聞き間違い・誤変換だと判断できる語を探す（固有名詞・製品名・専門用語・人名・英単語がカタカナや別の漢字になったもの など）
        - 同じ間違いが 2 回以上出ているもの、または 1 回でも明らかなものだけを挙げる。自信が無いものは挙げない
        - 「聞き取られた表記」には、履歴に実際に出てくる文字列をそのまま使う
        - 置き換えは部分一致で行われる。別の言葉の一部に当たらないよう、「聞き取られた表記」は 3 文字以上で、その間違いにしか出てこない長さにする
        - すでに辞書にあるものは挙げない
        - 「認識」と「入力」が両方ある項目は、「認識」が音声認識そのまま、「入力」が整形したあと実際に入力された文

        答えの形（この形だけで答える。1 行に 1 件。補足は「#」で始まる行に書く）:
        聞き取られた表記 → 直したい表記

        いまの辞書:
        {辞書}

        履歴（新しい順）:
        {履歴}
        """

    /// 組み立てた依頼文と、実際に入れた履歴の件数
    struct Result: Equatable {
        let text: String
        let includedCount: Int
    }

    /// 依頼文を組み立てる
    ///
    /// - Parameters:
    ///   - history: 自端末の履歴（新しい順。他端末から同期で受けた分は渡さない）
    ///   - rules: 今の辞書（有効な行だけ載せる）
    ///   - limit: 依頼文全体の上限（文字数）。新しい方から入るだけ入れ、入らない件から先は入れない
    static func build(history: [HistoryItem], rules: [ReplacementRule], limit: Int = maxCharacters) -> Result {
        let dictionaryLines = rules
            .filter { $0.enabled && !$0.from.isEmpty }
            .map { "\($0.from) → \($0.to)" }
        let dictionary = dictionaryLines.isEmpty ? "（まだありません）" : dictionaryLines.joined(separator: "\n")
        let base = template.replacingOccurrences(of: "{辞書}", with: dictionary)

        var entries: [String] = []
        // 履歴を入れていない状態の長さ（`{履歴}` の 6 文字は差し込みで消える）
        var length = base.count - "{履歴}".count
        for item in history {
            let number = entries.count + 1
            let entry: String
            if let raw = item.raw, !raw.isEmpty {
                entry = "\(number). 認識: \(oneLine(raw))\n   入力: \(oneLine(item.text))"
            } else {
                entry = "\(number). \(oneLine(item.text))"
            }
            // 2 件目からは前の件との改行 1 文字も数える
            let added = entry.count + (entries.isEmpty ? 0 : 1)
            // 1 件を途中で切らない。入らない件が出たら、そこから先（より古い件）は入れない
            guard length + added <= limit else { break }
            entries.append(entry)
            length += added
        }
        let text = base.replacingOccurrences(of: "{履歴}", with: entries.joined(separator: "\n"))
        return Result(text: text, includedCount: entries.count)
    }

    /// 本文中の改行を空白 1 つにする（続いた改行・空行も 1 つにまとめる）
    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    /// コピーできたときのメッセージ（固定文言）
    static func copiedMessage(count: Int) -> String {
        "履歴 \(count) 件をコピーしました。Claude や ChatGPT に貼り、返ってきた答えを「取り込み」に貼ってください。"
    }

    /// 履歴が無いときのメッセージ（固定文言）
    static let emptyMessage = "履歴がまだありません。音声入力をしばらく使ってから試してください。"

    /// ボタンの近くに常に出す説明（固定文言）
    static let caption = "音声入力の履歴をまとめてコピーします。AI に貼ると、よくある聞き間違いを辞書の形で提案してくれます。履歴の中身がその AI に送られます。"
}
