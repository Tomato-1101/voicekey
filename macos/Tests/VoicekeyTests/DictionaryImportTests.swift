//
//  DictionaryImportTests.swift
//  辞書の取り込み（パーサ・突き合わせ・適用）・書き出しの往復・ファイル読み込み・URL 解析の単体テスト
//
//  本番の UserDefaults・クリップボードには触らない（純ロジックだけを検証する。ファイルは一時ディレクトリ）。
//

import XCTest
@testable import voicekey

final class DictionaryImportTests: XCTestCase {

    private typealias Entry = DictionaryImport.Entry

    // MARK: - パーサ

    /// 4 種の矢印とタブを区切りに読み、区切りの前後の空白を取る
    func testParsesAllSeparators() {
        let result = DictionaryImport.parse("""
            ボイスキー → voicekey
            クロード->Claude
            ジェミニ => Gemini
            ソニオックス⇒Soniox
            グロック\tGroq
            """)
        XCTAssertEqual(result.entries, [
            Entry(from: "ボイスキー", to: "voicekey"),
            Entry(from: "クロード", to: "Claude"),
            Entry(from: "ジェミニ", to: "Gemini"),
            Entry(from: "ソニオックス", to: "Soniox"),
            Entry(from: "グロック", to: "Groq"),
        ])
        XCTAssertEqual(result.unreadableLines, 0)
    }

    /// 区切りは最初に現れたものだけを使う（to の中の矢印は残る）
    func testUsesFirstSeparator() {
        let result = DictionaryImport.parse("エー => ビー → シー")
        XCTAssertEqual(result.entries, [Entry(from: "エー", to: "ビー → シー")])
    }

    /// 空行・# の行・表の罫線・コードフェンスは無視（読めなかった行にも数えない）
    func testIgnoresBlankCommentRuleAndFenceLines() {
        let result = DictionaryImport.parse("""

            # 補足: 自信があるものだけ
            ```
            ```text
            |---|---|
            | :--- | ---: |
            ボイスキー → voicekey
            ```
            """)
        XCTAssertEqual(result.entries, [Entry(from: "ボイスキー", to: "voicekey")])
        XCTAssertEqual(result.unreadableLines, 0)
    }

    /// 行頭の飾り（- * ・ • と 1. 1) の番号）を取る
    func testStripsLeadingDecorations() {
        let result = DictionaryImport.parse("""
            - あいうえお → A
            * かきくけこ → B
            ・さしすせそ → C
            • たちつてと → D
            1. なにぬねの → E
            2) はひふへほ → F
            - 3. まみむめも → G
            """)
        XCTAssertEqual(result.entries.map(\.from), ["あいうえお", "かきくけこ", "さしすせそ", "たちつてと", "なにぬねの", "はひふへほ", "まみむめも"])
        XCTAssertEqual(result.entries.map(\.to), ["A", "B", "C", "D", "E", "F", "G"])
    }

    /// from / to を囲む ` " ' 「」 『』 ** を 1 重だけ取る
    func testStripsOneLayerOfQuotes() {
        let result = DictionaryImport.parse("""
            `ボイスキー` → `voicekey`
            "クロード" → "Claude"
            'ジェミニ' → 'Gemini'
            「ソニオックス」 → 『Soniox』
            **グロック** → **Groq**
            「「二重」」 → x
            """)
        XCTAssertEqual(result.entries, [
            Entry(from: "ボイスキー", to: "voicekey"),
            Entry(from: "クロード", to: "Claude"),
            Entry(from: "ジェミニ", to: "Gemini"),
            Entry(from: "ソニオックス", to: "Soniox"),
            Entry(from: "グロック", to: "Groq"),
            Entry(from: "「二重」", to: "x"),
        ])
    }

    /// Markdown の表（2 セル）を読み、見出し行は読み飛ばす。3 セルの行は読めなかった行
    func testParsesMarkdownTable() {
        let result = DictionaryImport.parse("""
            | 聞き取られた表記 | 直したい表記 |
            |---|---|
            | ボイスキー | voicekey |
            | `クロード` | Claude |
            | FROM | TO |
            | 誤 | 正 |
            | a | b | c |
            """)
        XCTAssertEqual(result.entries, [
            Entry(from: "ボイスキー", to: "voicekey"),
            Entry(from: "クロード", to: "Claude"),
        ])
        XCTAssertEqual(result.unreadableLines, 1)
    }

    /// 区切りが無い行・from が空の行は読めなかった行として数える。to は空でもよい
    func testCountsUnreadableAndAllowsEmptyTo() {
        let result = DictionaryImport.parse("""
            区切りの無い行
            → 変換先だけ
            えーと →
            """)
        XCTAssertEqual(result.entries, [Entry(from: "えーと", to: "")])
        XCTAssertEqual(result.unreadableLines, 2)
    }

    /// 同じ from が複数あれば後の行を採用する
    func testLaterDuplicateWins() {
        let result = DictionaryImport.parse("ボイスキー → voice key\r\nボイスキー → voicekey")
        XCTAssertEqual(result.entries, [Entry(from: "ボイスキー", to: "voicekey")])
    }

    // MARK: - 突き合わせ

    /// 新規・上書き・登録済み・同じ文字の 4 状態と、既定のチェック・注記
    func testCandidateStatuses() {
        let existing = [
            ReplacementRule(from: "クロード", to: "Claud"),
            ReplacementRule(from: "ジェミニ", to: "Gemini"),
        ]
        let entries = [
            Entry(from: "ボイスキー", to: "voicekey"),
            Entry(from: "クロード", to: "Claude"),
            Entry(from: "ジェミニ", to: "Gemini"),
            Entry(from: "Groq", to: "Groq"),
        ]
        let candidates = DictionaryImport.candidates(for: entries, existing: existing)
        XCTAssertEqual(candidates.map(\.status), [
            .new, .overwrite(current: "Claud"), .registered, .sameText,
        ])
        XCTAssertEqual(candidates.map(\.isSelectedByDefault), [true, true, false, false])
        XCTAssertEqual(candidates.map(\.isSelectable), [true, true, false, false])
        XCTAssertEqual(candidates.map(\.note), [
            nil,
            "いまは「Claud」に置き換えています。取り込むと上書きします。",
            "登録済みです。",
            "変換元と変換先が同じです。",
        ])
    }

    /// 2 文字以下（書記素で数える）の新規・上書きは既定 OFF＋注記。選ぶことはできる
    func testShortWordsAreOffByDefault() {
        let entries = [
            Entry(from: "えー", to: ""),
            Entry(from: "👨‍👩‍👧‍👦あ", to: "x"),   // 絵文字の家族は 1 文字に数える
            Entry(from: "三文字", to: "y"),
        ]
        let candidates = DictionaryImport.candidates(for: entries, existing: [])
        XCTAssertEqual(candidates.map(\.isShort), [true, true, false])
        XCTAssertEqual(candidates.map(\.isSelectedByDefault), [false, false, true])
        XCTAssertTrue(candidates[0].isSelectable)
        XCTAssertEqual(candidates[0].note, "短い語です。別の言葉の一部まで置き換えることがあります。")
        XCTAssertNil(candidates[2].note)
    }

    /// 適用: 新規は末尾に有効で足し、上書きは既存行の to を置き換えて有効にする（順番・id は保つ）
    func testApplyAddsAndOverwrites() {
        let kept = ReplacementRule(from: "ジェミニ", to: "Gemini")
        let old = ReplacementRule(from: "クロード", to: "Claud", enabled: false)
        let candidates = DictionaryImport.candidates(
            for: [Entry(from: "クロード", to: "Claude"), Entry(from: "ボイスキー", to: "voicekey"),
                  Entry(from: "ジェミニ", to: "Gemini")],
            existing: [kept, old])
        let result = DictionaryImport.apply(candidates, to: [kept, old])
        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(result[0], kept)
        XCTAssertEqual(result[1].id, old.id)
        XCTAssertEqual(result[1].to, "Claude")
        XCTAssertTrue(result[1].enabled)
        XCTAssertEqual(result[2].from, "ボイスキー")
        XCTAssertEqual(result[2].to, "voicekey")
        XCTAssertTrue(result[2].enabled)
    }

    /// 集計の固定文言
    func testSummaryText() {
        XCTAssertEqual(DictionaryImport.summary(candidateCount: 5, selectedCount: 3, unreadableLines: 1),
                       "候補 5 件（選択 3 件）・読めなかった行 1 行")
    }

    // MARK: - 書き出し

    /// 先頭の見出し・登録順・無効の行は `# ` 付き
    func testExportFormat() {
        let text = DictionaryImport.export([
            ReplacementRule(from: "ボイスキー", to: "voicekey"),
            ReplacementRule(from: "クロード", to: "Claude", enabled: false),
            ReplacementRule(from: "", to: "空の行は書かない"),
            ReplacementRule(from: "えーと", to: ""),
        ])
        XCTAssertEqual(text, """
            # voicekey ユーザー辞書（聞き取られた表記 → 直したい表記）
            ボイスキー → voicekey
            # クロード → Claude
            えーと → \("")

            """)
    }

    /// 書き出したものをそのまま取り込みに貼って読める（有効な行が全部戻り、無効の行とヘッダは無視）
    func testExportImportRoundTrip() {
        let rules = [
            ReplacementRule(from: "ボイスキー", to: "voicekey"),
            ReplacementRule(from: "クロード", to: "Claude", enabled: false),
            ReplacementRule(from: "「かっこ」", to: "かっこ"),
            ReplacementRule(from: "えーと", to: ""),
            ReplacementRule(from: "ジェミニ", to: "Gemini 3"),
        ]
        let result = DictionaryImport.parse(DictionaryImport.export(rules))
        XCTAssertEqual(result.unreadableLines, 0)
        // 「」で囲んだ from は 1 重外れるのが取り込みの規則（そのまま往復しない唯一の形）
        XCTAssertEqual(result.entries, [
            Entry(from: "ボイスキー", to: "voicekey"),
            Entry(from: "かっこ", to: "かっこ"),
            Entry(from: "えーと", to: ""),
            Entry(from: "ジェミニ", to: "Gemini 3"),
        ])
        // 同じ辞書へ取り込み直すと、有効な行は全部「登録済み」になる
        let candidates = DictionaryImport.candidates(
            for: result.entries.filter { $0.from != "かっこ" }, existing: rules)
        XCTAssertTrue(candidates.allSatisfy { $0.status == .registered })
    }

    // MARK: - ファイル読み込み

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicekey-dictionary-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// UTF-8 の通常ファイルだけ読む（BOM は取る）。フォルダ・1MB 超・UTF-8 でないものは読まない
    func testReadText() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ok = dir.appendingPathComponent("dict.txt")
        try Data(("\u{FEFF}ボイスキー → voicekey\n").utf8).write(to: ok)
        XCTAssertEqual(try DictionaryImport.readText(at: ok).get(), "ボイスキー → voicekey\n")

        XCTAssertEqual(DictionaryImport.readText(at: dir), .failure(.notRegularFile))
        XCTAssertEqual(DictionaryImport.readText(at: dir.appendingPathComponent("none.txt")),
                       .failure(.notRegularFile))

        let big = dir.appendingPathComponent("big.txt")
        try Data(repeating: 0x61, count: DictionaryImport.maxFileBytes + 1).write(to: big)
        XCTAssertEqual(DictionaryImport.readText(at: big), .failure(.tooLarge))

        let binary = dir.appendingPathComponent("bin.txt")
        try Data([0xFF, 0xFE, 0x00, 0xD8]).write(to: binary)
        XCTAssertEqual(DictionaryImport.readText(at: binary), .failure(.notUTF8))
    }

    // MARK: - URL の解析

    /// voicekey://dictionary-import?path=<絶対パス> だけを受け、パスをデコードして返す
    func testURLParsing() {
        func path(_ string: String) -> String? {
            URL(string: string).flatMap(DictionaryImportURL.filePath(from:))
        }
        XCTAssertEqual(path("voicekey://dictionary-import?path=%2Ftmp%2F%E8%BE%9E%E6%9B%B8.txt"), "/tmp/辞書.txt")
        XCTAssertEqual(path("VOICEKEY://Dictionary-Import/?path=/tmp/a.txt"), "/tmp/a.txt")
        XCTAssertEqual(path("voicekey://dictionary-import?path=/tmp/x/../a.txt"), "/tmp/a.txt")
        // ログイン用など別の URL・別のスキーム・相対パス・path 無し・path が 2 つは受けない
        XCTAssertNil(path("voicekey://auth/callback?code=abc"))
        XCTAssertNil(path("https://dictionary-import?path=/tmp/a.txt"))
        XCTAssertNil(path("voicekey://dictionary-import?path=tmp/a.txt"))
        XCTAssertNil(path("voicekey://dictionary-import"))
        XCTAssertNil(path("voicekey://dictionary-import?path="))
        XCTAssertNil(path("voicekey://dictionary-import?path=/a&path=/b"))
        XCTAssertNil(path("voicekey://dictionary-import/other?path=/tmp/a.txt"))
    }

    /// AI が復唱した書式の見本行は候補にしない（読めなかった行にも数えない）
    func testFormatExampleLineIsSkipped() {
        let result = DictionaryImport.parse("聞き取られた表記 → 直したい表記\n- 変換元 -> 変換先\nボイスキー → voicekey")
        XCTAssertEqual(result.entries, [DictionaryImport.Entry(from: "ボイスキー", to: "voicekey")])
        XCTAssertEqual(result.unreadableLines, 0)
    }
}
