//
//  DictionarySuggestionTests.swift
//  「AI に提案をもらう」の依頼文の組み立て（raw の有無・文字数の上限・辞書が空・改行の扱い）の単体テスト
//

import XCTest
@testable import voicekey

final class DictionarySuggestionTests: XCTestCase {

    private func item(_ text: String, raw: String? = nil) -> HistoryItem {
        HistoryItem(id: UUID(), text: text, date: Date(), device: "mac",
                    appBundleID: nil, appName: nil, characters: text.count, raw: raw)
    }

    /// raw があれば「認識／入力」の 2 行、無ければ 1 行。番号は新しい順に 1 から
    func testEntryFormatsWithAndWithoutRaw() {
        let result = DictionarySuggestion.build(
            history: [item("voicekey を使う", raw: "ボイスキーを使う"), item("こんにちは")],
            rules: [])
        XCTAssertEqual(result.includedCount, 2)
        XCTAssertTrue(result.text.hasSuffix("""
            履歴（新しい順）:
            1. 認識: ボイスキーを使う
               入力: voicekey を使う
            2. こんにちは
            """))
    }

    /// 依頼文の固定部分と、辞書の差し込み（有効な行だけ・空なら「（まだありません）」）
    func testTemplateAndDictionary() {
        let empty = DictionarySuggestion.build(history: [item("a")], rules: [
            ReplacementRule(from: "無効", to: "x", enabled: false),
        ])
        XCTAssertTrue(empty.text.hasPrefix(
            "これは音声入力アプリ voicekey の入力履歴です。音声認識の聞き間違いを見つけて、"))
        XCTAssertTrue(empty.text.contains("答えの形（この形だけで答える。1 行に 1 件。補足は「#」で始まる行に書く）:\n聞き取られた表記 → 直したい表記\n\n"))
        XCTAssertTrue(empty.text.contains("いまの辞書:\n（まだありません）\n\n履歴（新しい順）:\n1. a"))
        XCTAssertFalse(empty.text.contains("{辞書}"))
        XCTAssertFalse(empty.text.contains("{履歴}"))

        let filled = DictionarySuggestion.build(history: [item("a")], rules: [
            ReplacementRule(from: "ボイスキー", to: "voicekey"),
            ReplacementRule(from: "無効", to: "x", enabled: false),
            ReplacementRule(from: "えーと", to: ""),
        ])
        XCTAssertTrue(filled.text.contains("いまの辞書:\nボイスキー → voicekey\nえーと → \n\n履歴"))
    }

    /// 本文中の改行は空白 1 つにする（続いた改行もまとめる）
    func testNewlinesBecomeSingleSpace() {
        let result = DictionarySuggestion.build(
            history: [item("一行目\n\n二行目\r\n三行目", raw: "いち\nに")], rules: [])
        XCTAssertTrue(result.text.hasSuffix("1. 認識: いち に\n   入力: 一行目 二行目 三行目"))
    }

    /// 上限を超えないよう新しい方から入るだけ入れ、入らない件から先（古い件）は入れない
    func testLimitKeepsNewestWholeEntries() {
        let base = DictionarySuggestion.build(history: [], rules: [])
        XCTAssertEqual(base.includedCount, 0)
        // 「1. 」＋10 文字＝13 文字、2 件目からは改行 1 文字＋13 文字
        let history = (0..<5).map { item(String(repeating: "\($0)", count: 10)) }
        let limit = base.text.count + 13 + 14 + 5   // 2 件と少しだけ入る
        let result = DictionarySuggestion.build(history: history, rules: [], limit: limit)
        XCTAssertEqual(result.includedCount, 2)
        XCTAssertLessThanOrEqual(result.text.count, limit)
        XCTAssertTrue(result.text.hasSuffix("1. 0000000000\n2. 1111111111"))

        // 途中の 1 件が入らなければ、その後の短い件も入れない
        let mixed = [item("短い"), item(String(repeating: "長", count: 100)), item("短い")]
        let cut = DictionarySuggestion.build(history: mixed, rules: [], limit: base.text.count + 20)
        XCTAssertEqual(cut.includedCount, 1)

        // 既定の上限は 30,000 文字
        let many = (0..<400).map { _ in item(String(repeating: "あ", count: 100)) }
        let full = DictionarySuggestion.build(history: many, rules: [])
        XCTAssertLessThanOrEqual(full.text.count, 30_000)
        XCTAssertLessThan(full.includedCount, 400)
        XCTAssertGreaterThan(full.includedCount, 250)
    }

    /// 画面のメッセージ（固定文言）
    func testMessages() {
        XCTAssertEqual(DictionarySuggestion.copiedMessage(count: 12),
                       "履歴 12 件をコピーしました。Claude や ChatGPT に貼り、返ってきた答えを「取り込み」に貼ってください。")
        XCTAssertEqual(DictionarySuggestion.emptyMessage,
                       "履歴がまだありません。音声入力をしばらく使ってから試してください。")
    }
}
