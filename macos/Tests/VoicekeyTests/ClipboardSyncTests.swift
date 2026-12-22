//
//  ClipboardSyncTests.swift
//  クリップボードの同期（暗号化・送受信・失敗時の挙動）と、画像の履歴の単体テスト
//
//  実通信・ユーザーのクリップボード・実ファイルに触れない（模擬サーバー・専用ペーストボード・一時フォルダ）。
//

import AppKit
import XCTest
@testable import voicekey

/// Worker の代わり（メモリ上の一覧と画像置き場）。sync-worker/src/index.js と同じ約束で動く
private final class FakeWorker: @unchecked Sendable {
    private let lock = NSLock()
    private var _rows: [[String: Any]] = []
    private var _blobs: [String: Data] = [:]
    private var _requests: [String] = []
    private var _failing: [String: Int] = [:]

    var rows: [[String: Any]] { lock.withLock { _rows } }
    var blobs: [String: Data] { lock.withLock { _blobs } }
    var requests: [String] { lock.withLock { _requests } }
    /// "METHOD /path の先頭" → 返す状態（障害の再現）
    var failing: [String: Int] {
        get { lock.withLock { _failing } }
        set { lock.withLock { _failing = newValue } }
    }

    /// 要求を受けた時に行うこと（通信中の操作の再現）。模擬サーバーの中（通信のスレッド）で呼ばれる
    nonisolated(unsafe) var onRequest: ((String) -> Void)?

    func takeBlob(_ id: String) -> Data? { lock.withLock { _blobs.removeValue(forKey: id) } }
    func putBlob(_ id: String, _ data: Data?) { lock.withLock { _blobs[id] = data } }
    func dropBlobs() { lock.withLock { _blobs = [:] } }

    func pushFromWindows(id: String, text: String = "", png: Data? = nil, date: String = "2026-12-22T01:00:00.000Z") {
        let crypto = ClipboardCrypto(token: "test-token")
        let meta = try! JSONSerialization.data(withJSONObject: ["text": text, "date": date, "app_name": "Edge"])
        let blob = png.map { crypto.seal($0, part: .blob, id: id)! }
        lock.withLock {
            _blobs[id] = blob
            _rows.append([
                "seq": _rows.count + 1, "id": id, "device": "windows", "kind": png == nil ? "text" : "image",
                "payload": crypto.seal(meta, part: .meta, id: id)!.base64EncodedString(), "blob_size": blob?.count ?? 0,
            ])
        }
    }

    func handle(_ request: URLRequest, body: Data) -> (Int, Data) {
        lock.withLock {
            let method = request.httpMethod ?? "GET"
            let path = request.url!.path
            _requests.append("\(method) \(path)")
            onRequest?("\(method) \(path)")
            for (key, status) in _failing where "\(method) \(path)".hasPrefix(key) { return (status, Data("{}".utf8)) }
            func json(_ value: Any) -> (Int, Data) { (200, try! JSONSerialization.data(withJSONObject: value)) }
            if path == "/changes" { return json(["history": "", "clipboard": _rows.count]) }
            if path == "/history" { return json(["items": []]) }
            if path.hasPrefix("/clipboard/blob/") {
                let id = request.url!.lastPathComponent
                if method == "PUT" { _blobs[id] = body; return json(["ok": true]) }
                return _blobs[id].map { (200, $0) } ?? (404, Data("{}".utf8))
            }
            if method == "POST" {
                let items = (try! JSONSerialization.jsonObject(with: body) as! [String: Any])["items"] as! [[String: Any]]
                for var item in items { item["seq"] = _rows.count + 1; _rows.append(item) }
                return json(["accepted": items.count])
            }
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            func value(_ name: String) -> String { query.first { $0.name == name }!.value! }
            let rows = _rows.filter { $0["seq"] as! Int > Int(value("after"))! && $0["device"] as! String != value("exclude") }
            let limit = Int(value("limit"))!
            return json(["items": Array(rows.prefix(limit)), "latest": _rows.count, "more": rows.count > limit])
        }
    }
}

/// 1 回だけ true を返す
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func take() -> Bool { lock.withLock { defer { used = true }; return !used } }
}

private final class FakeWorkerProtocol: URLProtocol {
    nonisolated(unsafe) static var worker = FakeWorker()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 65536)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(buffer, count: count) }
        }
        let (status, data) = Self.worker.handle(request, body: body)
        guard status != 0 else {  // 0 は「応答が返らない」
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class ClipboardSyncTests: XCTestCase {

    private var board: NSPasteboard!
    private var dir: URL!
    private var worker: FakeWorker!

    private let idA = "0a0b0c0d000040008000000000000001"  // Windows の id はハイフン無し
    private let idB = "0a0b0c0d000040008000000000000002"

    override func setUp() async throws {
        board = NSPasteboard(name: .init("voicekey-test-\(UUID().uuidString)"))
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("voicekey-clipsync-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        worker = FakeWorker()
        FakeWorkerProtocol.worker = worker
    }

    override func tearDown() async throws {
        board.releaseGlobally()
        try? FileManager.default.removeItem(at: dir)
    }

    private func png(_ color: NSColor = .red, width: Int = 40, height: Int = 20) -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    private func makeStore(limit: Int = 200) -> ClipboardHistoryStore {
        let store = ClipboardHistoryStore(pasteboard: board, directory: dir, limit: limit)
        store.start()
        return store
    }

    private func makeSync(_ store: ClipboardHistoryStore, start: Bool = true) -> ClipboardSync {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeWorkerProtocol.self]
        let sync = ClipboardSync(
            imagesDirectory: store.imagesDirectory, directory: dir, session: URLSession(configuration: configuration),
            uptime: { 100 }
        ) { [weak store] items, saved in MainActor.assumeIsolated { store?.mergeRemote(items, completion: saved) } }
        store.shareSender = { sync.sender() }
        store.onClear = { sync.discardPending() }
        if start {
            sync.setRecording(true)
            sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        }
        return sync
    }

    private func copy(image: Data, type: NSPasteboard.PasteboardType = .png, extra: [NSPasteboard.PasteboardType] = [], to store: ClipboardHistoryStore) {
        board.clearContents()
        board.setData(image, forType: type)
        for e in extra { board.setData(Data(), forType: e) }
        store.checkNow()
        settle(store)
    }

    private func copy(text: String, to store: ClipboardHistoryStore) {
        board.clearContents()
        board.setString(text, forType: .string)
        store.checkNow()
    }

    /// 裏のキュー → メインへの受け渡しが済むまで回す
    private func settle(_ store: ClipboardHistoryStore, _ sync: ClipboardSync? = nil) {
        for _ in 0..<3 {
            store.waitForPendingSaves()
            sync?.waitForIdleForTesting()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private var imageFiles: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("clipboard-images").path)) ?? []
    }

    // MARK: 暗号化

    func testCryptoBindsToRowAndPart() {
        let crypto = ClipboardCrypto(token: "t")
        let sealed = crypto.seal(Data("秘密".utf8), part: .meta, id: "a")!
        XCTAssertEqual(crypto.open(sealed, part: .meta, id: "a"), Data("秘密".utf8))
        XCTAssertNil(crypto.open(sealed, part: .meta, id: "b"))
        XCTAssertNil(crypto.open(sealed, part: .blob, id: "a"))
        XCTAssertNil(ClipboardCrypto(token: "other").open(sealed, part: .meta, id: "a"))
        XCTAssertNil(crypto.open(Data("short".utf8), part: .meta, id: "a"))
    }

    // Windows のテスト（tests/test_clipboard_sync.py の FIXED_VECTOR）と同じ暗号文を読めること
    func testReadsFixedVectorSharedWithWindows() {
        let sealed = Data(base64Encoded: "AAECAwQFBgcICQoLdFsvoAx6ivveCgTtmSMZNuK44SUSfUjHEd+HLiKXyaPvSg==")!
        let plain = ClipboardCrypto(token: "shared-token").open(sealed, part: .meta, id: "id-1")
        XCTAssertEqual(plain.map { String(decoding: $0, as: UTF8.self) }, "両方で読める")
    }

    // MARK: 画像の履歴

    func testRecordsPNGAsIsAndTIFFAsPNG() throws {
        let store = makeStore()
        let data = png()
        copy(image: data, to: store)
        XCTAssertEqual(store.items[0].image?.width, 40)
        XCTAssertEqual(try Data(contentsOf: store.imageURL(for: store.items[0])!), data)
        copy(image: NSBitmapImageRep(data: png(.blue))!.tiffRepresentation!, type: .tiff, to: store)
        XCTAssertEqual(store.items.count, 2)
        XCTAssertTrue(try Data(contentsOf: store.imageURL(for: store.items[0])!).starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

    func testTextWinsOverImageAndMarkedImageIsIgnored() {
        let store = makeStore()
        board.clearContents()
        board.setData(png(), forType: .png)
        board.setString("A1\tB1", forType: .string)
        store.checkNow()
        settle(store)
        XCTAssertEqual(store.items.map(\.text), ["A1\tB1"])
        copy(image: png(), extra: [ClipboardHistoryStore.transientType], to: store)
        copy(image: png(), extra: [ClipboardHistoryStore.remoteClipboardType], to: store)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(imageFiles, [])
    }

    func testSameImageMovesToFrontWithOneFile() {
        let store = makeStore()
        copy(image: png(), to: store)
        copy(text: "間", to: store)
        copy(image: png(), to: store)
        XCTAssertEqual(store.items.map { $0.image != nil }, [true, false])
        XCTAssertEqual(imageFiles.count, 1)
    }

    func testImageCapDropsOldestImagesOnly() {
        let store = makeStore()
        copy(text: "最初", to: store)
        for i in 0..<(ClipboardHistoryStore.maxImages + 3) {
            let id = UUID()
            let image = ClipboardImage(file: "\(i).png", width: 1, height: 1, bytes: 1, hash: "\(i)")
            store.mergeRemote([ClipboardItem(
                id: id, text: "", date: Date().addingTimeInterval(Double(i)), appBundleID: nil, appName: nil, image: image)])
        }
        XCTAssertEqual(store.items.filter { $0.image != nil }.count, ClipboardHistoryStore.maxImages)
        XCTAssertEqual(store.items.last?.text, "最初")
        XCTAssertEqual(store.items.first?.image?.hash, "\(ClipboardHistoryStore.maxImages + 2)")
    }

    func testImageByteCap() {
        let store = makeStore()
        for i in 0..<3 {
            let image = ClipboardImage(
                file: "\(i).png", width: 1, height: 1, bytes: ClipboardHistoryStore.maxImageBytes / 2, hash: "\(i)")
            store.mergeRemote([ClipboardItem(
                id: UUID(), text: "", date: Date().addingTimeInterval(Double(i)), appBundleID: nil, appName: nil, image: image)])
        }
        XCTAssertEqual(store.items.compactMap(\.image?.hash), ["2", "1"])
    }

    /// 1 枚で上限を超える画像が来ても、残っている画像を巻き添えにしない
    func testOneHugeImageDoesNotPushOutTheOthers() {
        let store = makeStore()
        for (i, bytes) in [10, ClipboardHistoryStore.maxImageBytes + 1].enumerated() {
            let image = ClipboardImage(file: "\(i).png", width: 1, height: 1, bytes: bytes, hash: "\(i)")
            store.mergeRemote([ClipboardItem(
                id: UUID(), text: "", date: Date().addingTimeInterval(Double(i)), appBundleID: nil, appName: nil, image: image)])
        }
        XCTAssertEqual(store.items.compactMap(\.image?.hash), ["0"])
    }

    func testClearRestartOrphansAndCorruptFile() throws {
        let store = makeStore()
        copy(image: png(), to: store)
        let images = dir.appendingPathComponent("clipboard-images")
        try Data("x".utf8).write(to: images.appendingPathComponent("orphan.png"))
        let again = makeStore()
        settle(again)
        XCTAssertEqual(again.items.count, 1)
        XCTAssertEqual(imageFiles, [again.items[0].image!.file])

        // 履歴ファイルが壊れているときは画像を消さない
        try Data("{壊れた".utf8).write(to: dir.appendingPathComponent("clipboard-history.json"))
        let broken = makeStore()
        settle(broken)
        XCTAssertEqual(broken.items, [])
        XCTAssertEqual(imageFiles.count, 1)

        XCTAssertTrue(store.clear())
        settle(store)
        XCTAssertEqual(imageFiles, [])
    }

    /// 前の版が保存した JSON（image / device の無い形）を読める
    func testReadsHistoryFromOlderVersion() throws {
        let json = #"[{"id":"\#(UUID().uuidString)","text":"旧","date":"2026-12-01T00:00:00Z","appName":"メモ"}]"#
        try Data(json.utf8).write(to: dir.appendingPathComponent("clipboard-history.json"))
        XCTAssertEqual(makeStore().items.map(\.text), ["旧"])
    }

    // MARK: 送受信

    func testSendsEncryptedTextAndImage() throws {
        let store = makeStore()
        let sync = makeSync(store); defer { sync.shutdown() }
        copy(text: "sk-秘密の鍵", to: store)
        let data = png()
        copy(image: data, to: store)
        settle(store, sync)
        XCTAssertEqual(worker.rows.map { $0["kind"] as! String }, ["text", "image"])
        XCTAssertFalse("\(worker.rows)".contains("秘密"))
        let crypto = ClipboardCrypto(token: "test-token")
        let id = worker.rows[1]["id"] as! String
        XCTAssertEqual(crypto.open(worker.blobs[id]!, part: .blob, id: id), data)
        // 画像の本体が行より先
        let put = worker.requests.firstIndex(of: "PUT /clipboard/blob/\(id)")!
        XCTAssertEqual(worker.requests[put + 1], "POST /clipboard")
    }

    func testReceivesInDateOrderWithoutEcho() throws {
        let store = makeStore()
        copy(text: "この Mac の文", to: store)
        worker.pushFromWindows(id: idA, text: "Windows の文")
        worker.pushFromWindows(id: idB, png: png(.green))
        let sync = makeSync(store); defer { sync.shutdown() }
        settle(store, sync)
        XCTAssertEqual(store.items.map(\.text), ["この Mac の文", "", "Windows の文"])
        XCTAssertEqual(store.items[2].device, "windows")
        XCTAssertEqual(try Data(contentsOf: store.imageURL(for: store.items[1])!), png(.green))
        XCTAssertFalse(worker.requests.contains("POST /clipboard"))
        // 追いついた後の知らせでは通信しない
        let count = worker.requests.count
        sync.serverChanged(latest: 2)
        settle(store, sync)
        XCTAssertEqual(worker.requests.count, count)
    }

    func testReceivesManyPages() {
        for i in 0..<45 {
            worker.pushFromWindows(
                id: String(format: "0a0b0c0d0000400080000000%08d", i), text: "t\(i)",
                date: String(format: "2026-12-22T01:00:%02d.000Z", i))
        }
        let store = makeStore()
        let sync = makeSync(store); defer { sync.shutdown() }
        settle(store, sync)
        XCTAssertEqual(store.items.map(\.text), (0..<45).reversed().map { "t\($0)" })
    }

    func testFailureKeepsPendingBacksOffAndResumesAfterRestart() {
        let store = makeStore()
        let sync = makeSync(store)
        settle(store, sync)
        worker.failing = ["POST /clipboard": 500]
        copy(text: "あ", to: store)
        settle(store, sync)
        let posts = { self.worker.requests.filter { $0 == "POST /clipboard" }.count }
        XCTAssertEqual(posts(), 1)
        // 待ち時間の間は送らないが、受信は進む
        worker.pushFromWindows(id: idA, text: "Windows の文")
        sync.serverChanged(latest: 1)
        settle(store, sync)
        XCTAssertEqual(posts(), 1)
        XCTAssertEqual(store.items.count, 2)
        sync.shutdown()
        worker.failing = [:]
        let again = makeSync(store); defer { again.shutdown() }
        settle(store, again)
        XCTAssertEqual(worker.rows.count, 2)
    }

    func testRejectedAndHugeItemsDoNotBlockTheRest() {
        let store = makeStore()
        let sync = makeSync(store); defer { sync.shutdown() }
        worker.failing = ["PUT /clipboard/blob": 413]
        copy(image: png(), to: store)
        copy(text: String(repeating: "あ", count: 400_000), to: store)
        copy(text: "後ろの文", to: store)
        settle(store, sync)
        XCTAssertEqual(worker.rows.count, 1)
        XCTAssertEqual(store.items.count, 3)
    }

    func testMissingBlobDoesNotBlockAndIsRetriedAfterRestart() {
        worker.pushFromWindows(id: idA, png: png())
        let blob = worker.takeBlob(idA)
        worker.pushFromWindows(id: idB, text: "後ろ")
        let store = makeStore()
        let sync = makeSync(store)
        settle(store, sync)
        XCTAssertEqual(store.items.map(\.text), ["後ろ"])
        sync.shutdown()
        worker.putBlob(idA, blob)
        let again = makeSync(store); defer { again.shutdown() }
        settle(store, again)
        XCTAssertEqual(store.items.count, 2)
    }

    func testMissingBlobIsGivenUp() {
        worker.pushFromWindows(id: idA, png: png())
        worker.dropBlobs()
        let store = makeStore()
        let sync = makeSync(store); defer { sync.shutdown() }
        settle(store, sync)
        for _ in 0..<ClipboardSync.maxBlobTries {
            sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
            settle(store, sync)
        }
        let count = worker.requests.count
        sync.serverChanged(latest: 1)
        settle(store, sync)
        XCTAssertEqual(worker.requests.count, count)
    }

    func testImageRefusalDoesNotBlockText() {
        let store = makeStore()
        let sync = makeSync(store); defer { sync.shutdown() }
        settle(store, sync)
        worker.failing = ["PUT /clipboard/blob": 500]  // KV の 1 日の書き込み上限など
        copy(image: png(), to: store)
        copy(text: "後ろの文", to: store)
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        settle(store, sync)
        XCTAssertEqual(worker.rows.map { $0["kind"] as! String }, ["text"])
    }

    /// 溜まった分を送っている最中に OFF・記録 OFF・消去をしたら、残りは送らない
    func testSwitchingOffMidwayStopsTheRest() {
        let actions: [(String, (ClipboardSync) -> Void)] = [
            ("共有 OFF", { $0.configure(url: nil, token: nil) }),
            ("記録 OFF", { $0.setRecording(false) }),
            ("消去", { _ = $0.discardPending() }),
        ]
        for (name, action) in actions {
            worker = FakeWorker()
            FakeWorkerProtocol.worker = worker
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("clipboard-sync.json"))
            let store = makeStore()
            let sync = makeSync(store); defer { sync.shutdown() }
            settle(store, sync)
            worker.failing = ["POST /clipboard": 500]
            for text in ["\(name) 1", "\(name) 2", "\(name) 3"] { copy(text: text, to: store) }
            settle(store, sync)
            worker.failing = [:]
            let once = Once()
            worker.onRequest = { if $0 == "POST /clipboard", once.take() { action(sync) } }
            sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
            settle(store, sync)
            XCTAssertEqual(worker.rows.count, 1, name)
        }
    }

    func testClearWhileReceivingDoesNotComeBack() {
        worker.pushFromWindows(id: idA, png: png())
        let store = makeStore()
        let sync = makeSync(store, start: false); defer { sync.shutdown() }
        // 本体を受け取っている間に消去が押された（メインへ渡る前）
        worker.onRequest = { if $0.hasPrefix("GET /clipboard/blob") { _ = sync.discardPending() } }
        sync.setRecording(true)
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        settle(store, sync)
        XCTAssertEqual(store.items, [])
    }

    /// 履歴のファイルに書けるまで受信済みにしない（書けないまま終了したら、次の起動でもう一度受け取る）
    func testCursorWaitsForHistoryToBeSaved() throws {
        worker.pushFromWindows(id: idA, text: "あ")
        let store = makeStore()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeWorkerProtocol.self]
        let sync = ClipboardSync(
            imagesDirectory: store.imagesDirectory, directory: dir, session: URLSession(configuration: configuration)
        ) { _, saved in saved(false) }
        sync.setRecording(true)
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        settle(store, sync)
        sync.shutdown()
        XCTAssertEqual(store.items, [])
        let again = makeSync(store); defer { again.shutdown() }
        settle(store, again)
        XCTAssertEqual(store.items.map(\.text), ["あ"])
    }

    /// 1 ページ目の保存だけ失敗したとき、後のページの成功で 1 ページ目を飛ばさない
    func testFailedPageIsNotSkippedByLaterPage() {
        for i in 0..<55 {
            worker.pushFromWindows(
                id: String(format: "0a0b0c0d0000400080000000%08d", i), text: "t\(i)",
                date: String(format: "2026-12-22T01:00:%02d.000Z", i))
        }
        let store = makeStore()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeWorkerProtocol.self]
        let first = Once()
        let sync = ClipboardSync(
            imagesDirectory: store.imagesDirectory, directory: dir, session: URLSession(configuration: configuration)
        ) { _, saved in saved(!first.take()) }
        sync.setRecording(true)
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        settle(store, sync)
        sync.shutdown()
        let again = makeSync(store); defer { again.shutdown() }
        settle(store, again)
        XCTAssertEqual(store.items.count, 55)
    }

    /// 消去の時点で本体が取れていなかった画像も、後から戻ってこない
    func testClearedWaitingImageDoesNotComeBack() {
        worker.pushFromWindows(id: idA, png: png())
        let blob = worker.takeBlob(idA)
        let store = makeStore()
        let sync = makeSync(store, start: false); defer { sync.shutdown() }
        let once = Once()
        worker.onRequest = { if $0.hasPrefix("GET /clipboard/blob"), once.take() { _ = sync.discardPending() } }
        sync.setRecording(true)
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        settle(store, sync)
        worker.putBlob(idA, blob)
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        settle(store, sync)
        XCTAssertEqual(store.items, [])
    }

    func testClearFailsWhenPendingFileCannotBeWritten() throws {
        let store = makeStore()
        let sync = makeSync(store); defer { sync.shutdown() }
        settle(store, sync)
        worker.failing = ["POST /clipboard": 500]
        copy(text: "消したい文", to: store)
        settle(store, sync)
        // 同じ名前のフォルダがあると書けない
        let state = dir.appendingPathComponent("clipboard-sync.json")
        try FileManager.default.removeItem(at: state)
        try FileManager.default.createDirectory(at: state.appendingPathComponent("x"), withIntermediateDirectories: true)
        XCTAssertFalse(store.clear())
        try FileManager.default.removeItem(at: state)
        XCTAssertTrue(store.clear())
        XCTAssertFalse(try String(contentsOf: state, encoding: .utf8).contains("消したい文"))
    }

    /// 前の版が書いた状態ファイル（seen が無い）も、送信待ちごと読める
    func testReadsStateWithoutSeen() throws {
        let store = makeStore()
        let sync = makeSync(store)
        settle(store, sync)
        worker.failing = ["POST /clipboard": 500]
        copy(text: "未送信", to: store)
        settle(store, sync)
        sync.shutdown()
        let url = dir.appendingPathComponent("clipboard-sync.json")
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        state["seen"] = nil
        try JSONSerialization.data(withJSONObject: state).write(to: url)
        worker.failing = [:]
        let again = makeSync(store); defer { again.shutdown() }
        settle(store, again)
        XCTAssertEqual(worker.rows.count, 1)
    }

    /// 受信の途中で消去と設定の反映が重なっても、消した物を取り直さない
    func testClearWithConfigChangeWhileReceivingDoesNotComeBack() {
        worker.pushFromWindows(id: idA, text: "消した文")
        worker.pushFromWindows(id: idB, png: png())
        let store = makeStore()
        let sync = makeSync(store, start: false); defer { sync.shutdown() }
        let once = Once()
        worker.onRequest = {
            guard $0.hasPrefix("GET /clipboard/blob"), once.take() else { return }
            _ = sync.discardPending()
            sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        }
        sync.setRecording(true)
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        settle(store, sync)
        sync.requestCycle()
        settle(store, sync)
        XCTAssertEqual(store.items, [])
    }

    /// コピーした直後（次の確認の前）に消去しても、そのコピーが後から入らない
    func testClearIncludesCopyNotSeenYet() {
        let store = makeStore()
        let sync = makeSync(store); defer { sync.shutdown() }
        settle(store, sync)
        worker.failing = ["POST /clipboard": 500]
        board.clearContents()
        board.setString("直前のコピー", forType: .string)
        XCTAssertTrue(store.clear())
        store.checkNow()
        worker.failing = [:]
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        settle(store, sync)
        XCTAssertEqual(store.items, [])
        XCTAssertEqual(worker.rows.count, 0)
    }

    func testImageCopiedWhileSharingWasOffIsNotSent() {
        let store = makeStore()
        let sync = makeSync(store, start: false); defer { sync.shutdown() }
        sync.setRecording(true)
        board.clearContents()
        board.setData(png(), forType: .png)
        store.checkNow()  // 変換は裏で進む
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        settle(store, sync)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(worker.rows.count, 0)
    }

    /// 画像の本体の通信が切れても、文字は両方向とも届く
    func testImageNetworkErrorDoesNotBlockText() {
        worker.pushFromWindows(id: idA, png: png(.green))
        worker.pushFromWindows(id: idB, text: "Windows の文")
        let store = makeStore()
        let sync = makeSync(store, start: false); defer { sync.shutdown() }
        worker.failing = ["GET /clipboard/blob": 0, "PUT /clipboard/blob": 0]
        sync.setRecording(true)
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        settle(store, sync)
        copy(image: png(), to: store)
        copy(text: "後ろの文", to: store)
        settle(store, sync)
        XCTAssertEqual(worker.rows.filter { $0["device"] as? String == "mac" }.map { $0["kind"] as! String }, ["text"])
        XCTAssertTrue(store.items.contains { $0.text == "Windows の文" })
        worker.failing = [:]
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        for _ in 0..<2 { sync.requestCycle(); settle(store, sync) }
        XCTAssertEqual(worker.rows.count, 4)
        XCTAssertEqual(store.items.filter { $0.image != nil }.count, 2)
    }

    func testChangingServerDoesNotCarryOver() throws {
        worker.pushFromWindows(id: idA, text: "あ")
        let store = makeStore()
        let sync = makeSync(store)
        settle(store, sync)
        worker.failing = ["POST /clipboard": 500]
        copy(text: "前のサーバー宛て", to: store)
        settle(store, sync)
        worker.failing = [:]
        worker.onRequest = nil
        let before = worker.requests.count
        sync.configure(url: "http://127.0.0.1:9999", token: "test-token")
        settle(store, sync)
        XCTAssertFalse(worker.requests.dropFirst(before).contains("POST /clipboard"))
        sync.shutdown()
        let saved = try String(contentsOf: dir.appendingPathComponent("clipboard-sync.json"), encoding: .utf8)
        XCTAssertFalse(saved.contains("前のサーバー宛て"))
    }

    /// 画像をコピーした直後に終了しても、履歴と送信待ちに残る（AppController.shutdown と同じ順番）
    func testImageBeingConvertedAtQuitIsKept() throws {
        let store = makeStore()
        let sync = makeSync(store)
        settle(store, sync)
        worker.failing = ["PUT /clipboard/blob": 500]
        board.clearContents()
        board.setData(png(), forType: .png)
        store.checkNow()
        store.finishPendingImages()
        sync.shutdown()
        store.waitForPendingSaves()
        XCTAssertEqual(makeStore().items.count, 1)
        let saved = try String(contentsOf: dir.appendingPathComponent("clipboard-sync.json"), encoding: .utf8)
        XCTAssertTrue(saved.contains(store.items[0].id.uuidString))
    }

    /// 通信が長引いている間のコピーも、終了までに送信待ちのファイルへ残る
    func testCopyDuringSlowRequestSurvivesQuit() throws {
        let store = makeStore()
        let sync = makeSync(store, start: false)
        let release = DispatchSemaphore(value: 0)
        let started = expectation(description: "通信開始")
        let once = Once()
        worker.onRequest = { _ in if once.take() { started.fulfill(); release.wait() } }
        sync.setRecording(true)
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        wait(for: [started], timeout: 5)
        copy(text: "通信中のコピー", to: store)
        sync.shutdown()
        release.signal()
        let saved = try String(contentsOf: dir.appendingPathComponent("clipboard-sync.json"), encoding: .utf8)
        XCTAssertTrue(saved.contains("通信中のコピー"))
    }

    func testClearDiscardsPending() {
        let store = makeStore()
        let sync = makeSync(store); defer { sync.shutdown() }
        settle(store, sync)
        worker.failing = ["POST /clipboard": 500]
        copy(text: "消す文", to: store)
        settle(store, sync)
        XCTAssertTrue(store.clear())
        worker.failing = [:]
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        settle(store, sync)
        XCTAssertEqual(worker.rows.count, 0)
    }

    func testOffMeansNoTraffic() {
        let store = makeStore()
        let sync = makeSync(store, start: false); defer { sync.shutdown() }
        sync.setRecording(true)
        sync.configure(url: nil, token: "test-token")
        copy(text: "あ", to: store)
        settle(store, sync)
        sync.setRecording(false)
        sync.configure(url: "http://127.0.0.1:8765", token: "test-token")
        settle(store, sync)
        XCTAssertEqual(worker.requests, [])
    }

    /// 変化の確認 → クリップボードの受信までが HistorySync 経由でつながっている
    func testPollBringsWindowsCopyWithOneLightRequestWhenQuiet() {
        let store = makeStore()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeWorkerProtocol.self]
        let historySync = HistorySync(
            history: HistoryStore(directory: dir), configuration: { .init(enabled: true, url: "http://127.0.0.1:8765") },
            directory: dir, session: URLSession(configuration: configuration), tokenProvider: { "test-token" },
            tokenWriter: { _ in true }, tokenDeleter: { true }, automaticScheduling: false)
        let sync = makeSync(store, start: false)
        sync.setRecording(true)
        historySync.attachClipboard(sync)
        historySync.applyConfig()
        historySync.waitForIdleForTesting()
        settle(store, sync)
        // OFF にした瞬間から、設定の反映を待たずに送信待ちへ積まない
        historySync.stopSharingNow()
        XCTAssertNil(sync.sender())
        historySync.applyConfig()
        historySync.waitForIdleForTesting()
        settle(store, sync)
        XCTAssertNotNil(sync.sender())
        // トークンを消した時も、その場で止まる
        historySync.deleteToken()
        XCTAssertNil(sync.sender())
        historySync.waitForIdleForTesting()
        settle(store, sync)
        let before = worker.requests.count
        historySync.pollForTesting()
        settle(store, sync)
        XCTAssertEqual(Array(worker.requests.dropFirst(before)), ["GET /changes"])

        worker.pushFromWindows(id: idA, text: "Windows の文")
        historySync.pollForTesting()
        settle(store, sync)
        XCTAssertEqual(store.items.map(\.text), ["Windows の文"])

        worker.failing = ["GET /changes": 404]
        historySync.pollForTesting()
        let stopped = worker.requests.count
        historySync.pollForTesting()
        XCTAssertEqual(worker.requests.count, stopped, "古い Worker には確認を続けない")
        historySync.shutdown()
    }
}
