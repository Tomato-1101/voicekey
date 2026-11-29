//
//  HistoryStoreTests.swift
//  履歴ストアの旧形式互換読み込み・200 件上限・メタデータ保持の単体テスト
//
//  実ユーザーの履歴ファイルに触れないよう、一時ディレクトリを注入して検証する
//  （HistoryStore(directory:) はテスト用の保存先注入）。
//

import XCTest
@testable import voicekey

@MainActor
final class HistoryStoreTests: XCTestCase {

    /// テスト用の一時ディレクトリを作る
    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicekey-history-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 一時ディレクトリに history.json を書く
    private func write(_ json: String, to dir: URL) {
        try! Data(json.utf8).write(to: dir.appendingPathComponent("history.json"))
    }

    // 旧形式（id/text/date のみ・メタデータ無し）を読み、欠損フィールドを補完する
    func testLoadsLegacyEntryFormat() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        write(#"[{"id":"11111111-1111-1111-1111-111111111111","text":"こんにちは","date":"2026-07-01T00:00:00Z"}]"#, to: dir)

        let store = HistoryStore(directory: dir)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.items[0].text, "こんにちは")
        XCTAssertNil(store.items[0].appBundleID)   // 旧データはアプリ情報を持たない
        XCTAssertNil(store.items[0].appName)
        XCTAssertNil(store.items[0].device)  // device 無しの旧 JSON は自端末扱い
        XCTAssertEqual(store.items[0].characters, 5)  // text の文字数で補完される
    }

    // さらに古い「文字列配列」形式も読める（Windows 版由来の互換）
    func testLoadsLegacyStringArrayFormat() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        write(#"["one","two","three"]"#, to: dir)

        let store = HistoryStore(directory: dir)
        XCTAssertEqual(store.items.count, 3)
        XCTAssertEqual(store.items[0].text, "one")
        XCTAssertEqual(store.items[0].characters, 3)
        XCTAssertNil(store.items[0].appBundleID)
    }

    // 新形式（メタデータ付き）を完全に読める
    func testLoadsNewFormatWithMetadata() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        write(#"[{"id":"11111111-1111-1111-1111-111111111111","text":"hi","date":"2026-07-01T00:00:00Z","appBundleID":"com.apple.Safari","appName":"Safari","characters":2}]"#, to: dir)

        let store = HistoryStore(directory: dir)
        XCTAssertEqual(store.items[0].appBundleID, "com.apple.Safari")
        XCTAssertEqual(store.items[0].appName, "Safari")
        XCTAssertEqual(store.items[0].characters, 2)
    }

    // 壊れた JSON はクラッシュせず空で開始する
    func testCorruptFileStartsEmpty() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        write("{ これは壊れた JSON", to: dir)

        let store = HistoryStore(directory: dir)
        XCTAssertTrue(store.items.isEmpty)
    }

    // 保存ファイルが無くてもクラッシュせず空で開始する
    func testMissingFileStartsEmpty() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = HistoryStore(directory: dir)
        XCTAssertTrue(store.items.isEmpty)
    }

    // ファイルがあるのに読めないときは、空で始めても上書きしない（再起動で読めるようになれば残っている）
    func testUnreadableFileIsNotOverwritten() throws {
        let dir = makeTempDir()
        let path = dir.appendingPathComponent("history.json").path
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            try? FileManager.default.removeItem(at: dir)
        }
        let original = #"[{"id":"00000000-0000-0000-0000-000000000001","text":"残す","date":"2026-01-01T00:00:00Z"}]"#
        write(original, to: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)

        let store = HistoryStore(directory: dir)
        XCTAssertTrue(store.items.isEmpty)
        store.add("新しい入力")

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), original)
    }

    // add は 200 件を超えたら古いものを捨てる（新しい順を保つ）
    func testAddCapsAt200() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = HistoryStore(directory: dir)
        for i in 0..<205 { store.add("テキスト\(i)") }
        XCTAssertEqual(store.items.count, store.limit)
        XCTAssertEqual(store.limit, 200)
        XCTAssertEqual(store.items.first?.text, "テキスト204")  // 最後に追加したものが先頭
        XCTAssertEqual(store.items.last?.text, "テキスト5")     // 0〜4 は押し出された
    }

    // 200 件を超える保存ファイルは load で 200 件に切り詰める
    func testLoadCapsAt200() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let arr = (0..<250).map { "\"s\($0)\"" }
        write("[" + arr.joined(separator: ",") + "]", to: dir)

        let store = HistoryStore(directory: dir)
        XCTAssertEqual(store.items.count, 200)
    }

    // add のメタデータ（貼り付け先アプリ）が保持される
    func testAddStoresMetadata() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = HistoryStore(directory: dir)
        store.add("hello", appBundleID: "com.apple.dt.Xcode", appName: "Xcode")
        XCTAssertEqual(store.items.first?.appBundleID, "com.apple.dt.Xcode")
        XCTAssertEqual(store.items.first?.appName, "Xcode")
        XCTAssertEqual(store.items.first?.device, "mac")
        XCTAssertEqual(store.items.first?.characters, 5)
    }

    // 空・空白のみのテキストは追加されない
    func testAddIgnoresBlank() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = HistoryStore(directory: dir)
        store.add("   \n ")
        XCTAssertTrue(store.items.isEmpty)
    }

    // limit を下げると即座に切り詰めて保存し、表示用一覧も追従する。読み込みも limit を使う
    func testLimitChangeTrimsAndSaves() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = HistoryStore(directory: dir, limit: 500)
        for i in 0..<300 { store.add("テキスト\(i)") }
        XCTAssertEqual(store.items.count, 300)
        XCTAssertEqual(store.allItems.count, 300)

        store.limit = 50
        XCTAssertEqual(store.items.count, 50)
        XCTAssertEqual(store.allItems.count, 50)
        XCTAssertEqual(store.items.first?.text, "テキスト299")

        XCTAssertEqual(HistoryStore(directory: dir, limit: 500).items.count, 50)
        XCTAssertEqual(HistoryStore(directory: dir, limit: 10).items.count, 10)
    }
    // 認識の原文（raw）は text と違うときだけ保存し、同じ・空なら持たない（キーごと書かない）
    func testRawIsStoredOnlyWhenDifferent() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HistoryStore(directory: dir)
        store.add("同じ", raw: "同じ")
        store.add("空", raw: "")
        store.add("voicekey です", raw: "ボイスキーです")
        XCTAssertEqual(store.items.map(\.raw), ["ボイスキーです", nil, nil])

        let json = try String(contentsOf: dir.appendingPathComponent("history.json"), encoding: .utf8)
        XCTAssertEqual(json.components(separatedBy: "\"raw\"").count - 1, 1)

        // 再起動後も読める
        let reloaded = HistoryStore(directory: dir)
        XCTAssertEqual(reloaded.items.map(\.raw), ["ボイスキーです", nil, nil])
    }

    // raw の無い旧い履歴ファイルもそのまま読める
    func testLegacyFileWithoutRawLoads() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        write(#"[{"id":"11111111-1111-1111-1111-111111111111","text":"hi","date":"2026-07-01T00:00:00Z","device":"mac","characters":2}]"#, to: dir)
        let store = HistoryStore(directory: dir)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertNil(store.items[0].raw)
    }
}
