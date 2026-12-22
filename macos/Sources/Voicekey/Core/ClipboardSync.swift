//
//  ClipboardSync.swift
//  クリップボード履歴の Mac ⇄ Windows 同期（Windows 版 src/core/clipboard_sync.py と対）
//
//  HistorySync に相乗りする: 設定・トークン・「増えたか」の確認は HistorySync が行い、ここは
//  送信待ちの送り出しと、届いた分の取り込みだけを自分の直列キューで行う。画像は数 MB あるので、
//  音声入力の履歴の同期を待たせないようにキューを分けている。
//
//  中身は端末の中で暗号化してから送る（ClipboardCrypto）。ログには件数だけを出す。
//

import Foundation
import OSLog

private let clipboardSyncLog = Logger(subsystem: "com.voicekey.app", category: "clipboard-sync")

final class ClipboardSync: @unchecked Sendable {

    static let device = "mac"
    /// Worker の MAX_CLIP_PAYLOAD_LEN と同じ。これを超える巨大な文字は同期しない（手元の履歴には残る）
    static let maxPayloadLength = 700_000
    /// Worker の MAX_BLOB_BYTES より手前。これを超える画像は同期しない（手元の履歴には残る）
    static let maxImageBytes = 20 * 1024 * 1024
    static let pageSize = 20
    /// 本体が取れない画像をあきらめるまでの回数（間隔は 10 秒から倍々なので約 15 分）。
    /// 置いた直後の本体は、別の拠点から 1 分ほど見えないことがある（Cloudflare KV の仕様）
    static let maxBlobTries = 8

    /// (送信待ちの件数, エラーの文)。どのスレッドからも呼ばれる
    var onStatus: ((Int, String?) -> Void)?

    /// 届いた分を履歴へ入れる（メインスレッドで呼ばれる）。履歴のファイルに書けたかを completion で返す
    typealias Deliver = @Sendable ([ClipboardItem], @escaping @Sendable (Bool) -> Void) -> Void

    /// 通信を行うキュー。通信の間ふさがるので、入口の操作はここを待たずに lock だけで済ませる
    private let queue = DispatchQueue(label: "com.voicekey.clipboard-sync", qos: .utility)
    /// 状態ファイルを書くキュー（通信中でも送信待ちをすぐ残せるように分ける）
    private let saveQueue = DispatchQueue(label: "com.voicekey.clipboard-sync.save", qos: .utility)
    private let urlSession: URLSession
    private let stateURL: URL
    private let imagesDirectory: URL
    private let deliver: Deliver
    /// 履歴が消去されていた受信分の画像を片付ける（メインスレッドで呼ばれる）
    private let discard: @Sendable ([ClipboardItem]) -> Void
    private let uptime: () -> TimeInterval

    // ---- lock で守る状態（どのスレッドからも触る。通信・ファイルの読み書きの間は持たない） ----
    private let lock = NSLock()
    private var state: State
    private var connection: Connection?
    /// クリップボードの履歴を残す設定か。OFF の間は送りも受け取りもしない
    private var recording = false
    /// 接続先・ON/OFF が変わるたびに進める。古い設定での送受信を途中でやめるため
    private var epoch = 0
    /// 履歴の消去のたびに進める。受信の途中で消去されたら、その分は履歴へ入れない
    private var clears = 0
    /// 送り先・記録の ON/OFF・消去のたびに進める。それより前のコピーを、後から送信待ちへ入れない
    private var session = 0
    /// 受信を最初（state.cursor）からやり直すたびに進める。やり直す前のページでは受信位置を進めない
    /// （書けなかったページや、前のサーバーの番号を飛ばさないため）
    private var fetchRun = 0
    private var stopped = false

    /// saveQueue 上でのみ触る
    private var lastSaveSucceeded = true

    // ---- queue 上でのみ触る状態 ----
    /// この起動でどこまで受け取ったか。state.cursor（保存する方）は、履歴のファイルに書けてから追いかけて進む
    private var fetched: Int
    /// fetched がどの fetchRun の物か（違っていたら state.cursor から始める）
    private var fetchedRun = 0
    private var blobTries: [String: Int] = [:]
    // 送れないだけで受信まで止めない（逆も）ように、待ち時間を分ける
    private var sendBackoff = Backoff()
    /// 画像が通らないだけで文字を止めない（1 日の書き込み数の上限・大きくて時間切れ）
    private var imageBackoff = Backoff()
    private var fetchBackoff = Backoff()
    private var waitingBackoff = Backoff()
    private var lastError: String?

    /// 送信待ちと、どこまで受け取ったか。再起動しても続きから始める
    private struct State: Codable {
        /// どのサーバーの番号・送信待ちか
        var server: String?
        var cursor = 0
        /// 中身を見た一番新しい番号。消去したら、ここまでは受信済みにする（取り直すと、消した物が戻ってくる）
        var seen: Int?
        var outbox: [ClipboardItem] = []
        /// 本体がまだ取れていない画像の行。受信位置は先へ進め、ここだけ後で取り直す（後ろの文字を待たせない）
        var waiting: [WireItem] = []
    }

    private struct Connection {
        let url: String
        let token: String
        let crypto: ClipboardCrypto
    }

    /// 失敗のたびに待ち時間を倍にする
    private struct Backoff {
        private var delay: TimeInterval = 0
        private var until: TimeInterval = 0

        func ready(_ now: TimeInterval) -> Bool { now >= until }
        mutating func fail(_ now: TimeInterval) {
            delay = min(HistorySync.maximumBackoff, delay == 0 ? HistorySync.initialBackoff : delay * 2)
            until = now + delay
        }
    }

    /// 後でやり直す失敗
    private struct SyncError: Error {
        let message: String
    }

    /// 途中で OFF になった・接続先が変わった・消去された・終了する。失敗ではないので静かにやめる
    private struct Superseded: Error {}

    /// - Parameters:
    ///   - imagesDirectory: 画像の置き場所（ClipboardHistoryStore.imagesDirectory）
    ///   - deliver: 届いた分を履歴へ入れる
    ///   - discard: 入れないことになった分の画像を片付ける
    init(
        imagesDirectory: URL,
        directory: URL? = nil,
        session: URLSession? = nil,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        discard: @escaping @Sendable ([ClipboardItem]) -> Void = { _ in },
        deliver: @escaping Deliver
    ) {
        self.imagesDirectory = imagesDirectory
        self.deliver = deliver
        self.discard = discard
        self.uptime = uptime
        let base = directory ?? imagesDirectory.deletingLastPathComponent()
        stateURL = base.appendingPathComponent("clipboard-sync.json")
        if let session {
            urlSession = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 120
            urlSession = URLSession(configuration: configuration)
        }
        state = (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
        fetched = state.cursor
    }

    // MARK: - 入口（どれも呼び出し元を待たせない。通信中でもその場で効く）

    /// 接続先が決まった・変わった（url が nil なら同期 OFF）。失敗の待ち時間も解除してすぐ動く
    func configure(url: String?, token: String?) {
        let next: Connection? = url.flatMap { url in
            token.flatMap { $0.isEmpty ? nil : Connection(url: url, token: $0, crypto: ClipboardCrypto(token: $0)) }
        }
        lock.withLock {
            epoch += 1
            fetchRun += 1
            if connection?.url != next?.url { session += 1 }
            connection = next
            if let next, state.server != next.url {
                // 別のサーバーへは、前のサーバー宛ての分を送らない。番号も別の数え方なので最初から
                if state.server != nil { state = State() }
                state.server = next.url
                save()
            }
        }
        queue.async { [self] in
            sendBackoff = Backoff()
            imageBackoff = Backoff()
            fetchBackoff = Backoff()
            waitingBackoff = Backoff()
            lastError = nil
            publish()
            runCycle()
        }
    }

    func setRecording(_ on: Bool) {
        lock.withLock {
            guard recording != on else { return }
            recording = on
            epoch += 1
            session += 1
        }
        requestCycle()
    }

    /// いまコピーされた 1 件を送信待ちへ積む関数（共有していなければ nil）。
    /// コピーした瞬間に受け取っておき、画像の変換が終わってから呼ぶ。その間に OFF・送り先の変更・消去があれば積まない
    func sender() -> ClipboardHistoryStore.Sender? {
        let current = lock.withLock { connection != nil && recording && !stopped ? session : nil }
        guard let current else { return nil }
        return { [weak self] item in self?.enqueue(item, session: current) }
    }

    private func enqueue(_ item: ClipboardItem, session: Int) {
        let added = lock.withLock { () -> Bool in
            guard self.session == session, !stopped else { return false }
            state.outbox.append(item)
            save()
            return true
        }
        guard added else { return }
        publish()
        requestCycle()
    }

    /// 履歴を全消去する。消した物を後から送らない・受信中だった分も入れない
    /// - Returns: 送信待ちのファイルからも消せたら true（消せないと、次の起動で送られてしまう）
    func discardPending() -> Bool {
        lock.withLock {
            state.outbox = []
            state.waiting = []
            state.cursor = max(state.cursor, state.seen ?? 0)
            clears += 1
            session += 1
            save()
        }
        publish()
        return saveQueue.sync { lastSaveSucceeded }
    }

    /// 履歴パネルを開いたとき等に、確認の周期を待たずに動かす
    func requestCycle() {
        queue.async { [self] in runCycle() }
    }

    /// サーバーの最新の番号を知らされた。送る物・受け取る物があるときだけ動く
    func serverChanged(latest: Int) {
        queue.async { [self] in
            let pending = lock.withLock { !state.outbox.isEmpty || !state.waiting.isEmpty || latest > state.cursor }
            if pending { runCycle() }
        }
    }

    /// 通信中でも待たずに止める（終わっていない分は次の起動で続きから送る）。送信待ちだけは書き終える
    func shutdown() {
        lock.withLock {
            stopped = true
            save()  // 前に書けなかった分があれば、ここで書き直す
            urlSession.invalidateAndCancel()
        }
        saveQueue.sync {}
    }

    func waitForIdleForTesting() {
        queue.sync {}
        saveQueue.sync {}
    }

    // MARK: - 1 周

    /// 1 周の間に設定が変わっていないかを見るための控え
    private struct Cycle {
        let connection: Connection
        let epoch: Int
    }

    private func runCycle() {
        let started = lock.withLock { () -> Cycle? in
            guard !stopped, recording, let connection else { return nil }
            return Cycle(connection: connection, epoch: epoch)
        }
        guard let cycle = started else { return }
        var sent = 0
        var received = 0
        var failure: String?
        do {
            if sendBackoff.ready(uptime()) {
                do {
                    sent = try flush(cycle, imageFailure: &failure)
                    sendBackoff = Backoff()
                } catch let error as SyncError {
                    sendBackoff.fail(uptime())
                    failure = failure ?? error.message
                }
            }
            if fetchBackoff.ready(uptime()) {
                do {
                    received = try fetch(cycle)  // 待ち時間は、履歴に書けたと分かった時に解く（handOver）
                } catch let error as SyncError {
                    fetchBackoff.fail(uptime())
                    failure = failure ?? error.message
                }
            }
            // 受信の失敗は fetchBackoff、画像の本体だけの失敗は waitingBackoff で間を空ける
            if waitingBackoff.ready(uptime()) { received += try retryWaiting(cycle) }
        } catch {
            publish()
            return  // Superseded。設定を変えた側が、新しい設定での 1 周を積んでいる
        }
        if let failure {
            lastError = "クリップボードの同期: \(failure)"
            clipboardSyncLog.warning("クリップボード同期失敗 (\(failure, privacy: .public))")
            ActionLog.shared.write("clipboard-sync", "クリップボード同期失敗 (\(failure))")
        } else if sendBackoff.ready(uptime()), imageBackoff.ready(uptime()), fetchBackoff.ready(uptime()) {
            lastError = nil
        }
        if sent + received > 0 {
            ActionLog.shared.write("clipboard-sync", "クリップボード同期完了 (送信 \(sent) 件, 受信 \(received) 件)")
        }
        publish()
    }

    /// 通信のたびに見る。OFF にした・消した後まで、溜まっていた残りを送り続けないため
    private func check(_ cycle: Cycle) throws {
        guard lock.withLock({ isCurrent(cycle, pending: nil) }) else { throw Superseded() }
    }

    /// 続けてよいか。lock を持ったまま呼ぶ
    /// - Parameter pending: 送ろうとしている行（送信待ちから消えていたらやめる）
    private func isCurrent(_ cycle: Cycle, pending: UUID?) -> Bool {
        !stopped && epoch == cycle.epoch && (pending == nil || state.outbox.contains { $0.id == pending })
    }

    // MARK: - 送信

    private func flush(_ cycle: Cycle, imageFailure: inout String?) throws -> Int {
        var sent = 0
        while true {
            let imagesReady = imageBackoff.ready(uptime())
            // 文字を先に送る（並びは相手がコピー時刻で決めるので、送る順番は変えてよい）
            let next = lock.withLock {
                state.outbox.first { $0.image == nil } ?? (imagesReady ? state.outbox.first : nil)
            }
            guard let item = next else { return sent }
            do {
                if try send(item, cycle) { sent += 1 }
            } catch let error as SyncError where item.image != nil {
                // 文字は止めずに、画像は間を空ける。次は別の画像から試すよう後ろへ回す
                imageFailure = error.message
                imageBackoff.fail(uptime())
                lock.withLock {
                    guard let index = state.outbox.firstIndex(where: { $0.id == item.id }) else { return }
                    state.outbox.append(state.outbox.remove(at: index))
                    save()
                }
                continue
            }
            if item.image != nil { imageBackoff = Backoff() }
            // 送れない物（大きすぎる・消された画像・サーバーが中身を断った）も外す。残すと後ろが全部詰まる
            lock.withLock {
                state.outbox.removeAll { $0.id == item.id }
                save()
            }
            publish()
        }
    }

    /// 1 件を送る。送れない物なら false、後でやり直す失敗は throw
    private func send(_ item: ClipboardItem, _ cycle: Cycle) throws -> Bool {
        let connection = cycle.connection
        let id = item.id.uuidString.lowercased()
        var meta = Meta(text: item.text, date: HistorySync.postDateFormatter.string(from: item.date), appName: item.appName)
        var blob: Data?
        if let image = item.image {
            guard image.bytes <= Self.maxImageBytes,
                  let png = try? Data(contentsOf: imagesDirectory.appendingPathComponent(image.file)) else { return false }
            meta.width = image.width
            meta.height = image.height
            blob = connection.crypto.seal(png, part: .blob, id: id)
            guard blob != nil else { return false }
        }
        guard let plain = try? JSONEncoder().encode(meta),
              let payload = connection.crypto.seal(plain, part: .meta, id: id)?.base64EncodedString(),
              payload.count <= Self.maxPayloadLength else { return false }

        // 画像の本体を先に置く。行を先に出すと、相手が本体の無い行を受け取る
        if let blob {
            guard try isAccepted(perform("PUT", "/clipboard/blob/\(id)", body: blob, cycle, pending: item.id).status) else { return false }
        }
        let post = PostEnvelope(items: [
            WireItem(seq: nil, id: id, device: Self.device, kind: blob == nil ? "text" : "image",
                     payload: payload, blobSize: blob?.count ?? 0)
        ])
        let body = try JSONEncoder().encode(post)
        return try isAccepted(perform("POST", "/clipboard", body: body, cycle, pending: item.id).status)
    }

    /// 受け取られたら true、送り直しても通らない断り方（形・大きさ）なら false、他は throw
    private func isAccepted(_ status: Int) throws -> Bool {
        if status == 200 { return true }
        if status == 400 || status == 413 { return false }
        throw SyncError(message: "HTTP \(status)")
    }

    // MARK: - 受信

    /// 届いた 1 行の扱い
    private enum Received {
        case item(ClipboardItem)
        /// 読めない・中身が無い（飛ばす）
        case skip
        /// 画像の本体がまだ取れない（後で取り直す）
        case later
    }

    private func fetch(_ cycle: Cycle) throws -> Int {
        var received = 0
        let run = lock.withLock { () -> Int in
            if fetchedRun != fetchRun {
                fetchedRun = fetchRun
                fetched = state.cursor
            }
            return fetchRun
        }
        while true {
            try check(cycle)
            let (clears, current) = lock.withLock { (self.clears, fetchRun) }
            guard current == run else { return received }  // 前のページを履歴に書けなかった。次の周でそこからやり直す
            let path = "/clipboard?after=\(fetched)&limit=\(Self.pageSize)&exclude=\(Self.device)"
            let response = try perform("GET", path, body: nil, cycle)
            guard response.status == 200 else { throw SyncError(message: "HTTP \(response.status)") }
            guard let page = try? JSONDecoder().decode(GetEnvelope.self, from: response.data) else {
                throw SyncError(message: "受信データを解析できませんでした")
            }
            var next = page.items.compactMap(\.seq).reduce(fetched, max)
            // 自分が送った分は返ってこないので、番号だけ追いつく
            if !page.more { next = max(next, page.latest) }
            try lock.withLock {
                guard state.server == cycle.connection.url else { throw Superseded() }
                if self.clears != clears { state.cursor = max(state.cursor, next) }
                guard next > state.seen ?? 0 || self.clears != clears else { return }
                state.seen = max(state.seen ?? 0, next)
                save()
            }
            var items: [ClipboardItem] = []
            var waiting: [WireItem] = []
            var imagesReachable = true
            for wire in page.items {
                try check(cycle)
                guard imagesReachable || wire.kind != "image" else {
                    waiting.append(wire)
                    continue
                }
                do {
                    switch try receive(wire, cycle) {
                    case .item(let item): items.append(item)
                    case .skip: break
                    case .later: waiting.append(wire)
                    }
                } catch is SyncError {
                    // 画像の本体が届かない（大きくて時間切れなど）。残りの画像も後に回し、文字を先に入れる
                    imagesReachable = false
                    waitingBackoff.fail(uptime())
                    waiting.append(wire)
                }
            }
            fetched = next
            received += items.count
            handOver(items, clears: clears, run: run) { [next, waiting] state, cleared in
                state.cursor = max(state.cursor, next)
                guard !cleared else { return }  // 消す前の画像を後から入れない
                let known = Set(state.waiting.map(\.id))
                state.waiting += waiting.filter { !known.contains($0.id) }
            }
            if !page.more { return received }
        }
    }

    /// 本体が取れていなかった画像を取り直す。何度やっても取れない物はあきらめる
    private func retryWaiting(_ cycle: Cycle) throws -> Int {
        let (waiting, clears, run) = lock.withLock { (state.waiting, self.clears, fetchRun) }
        guard !waiting.isEmpty else { return 0 }
        var items: [ClipboardItem] = []
        var finished: Set<String> = []
        for wire in waiting {
            try check(cycle)
            let result: Received
            do {
                result = try receive(wire, cycle)
            } catch is SyncError {
                // 通信の失敗は回数に数えない。次は別の画像から試すよう後ろへ回す
                lock.withLock {
                    guard let index = state.waiting.firstIndex(where: { $0.id == wire.id }) else { return }
                    state.waiting.append(state.waiting.remove(at: index))
                }
                break
            }
            switch result {
            case .item(let item): items.append(item)
            case .skip: break
            case .later:
                blobTries[wire.id, default: 0] += 1
                if blobTries[wire.id]! < Self.maxBlobTries { continue }
                clipboardSyncLog.error("クリップボード同期: 本体が取れない画像を 1 件あきらめました")
            }
            finished.insert(wire.id)
            blobTries[wire.id] = nil
        }
        if finished.count == waiting.count { waitingBackoff = Backoff() } else { waitingBackoff.fail(uptime()) }
        if !finished.isEmpty {
            handOver(items, clears: clears, run: run) { [finished] state, _ in state.waiting.removeAll { finished.contains($0.id) } }
        }
        return items.count
    }

    /// 届いた分を履歴へ渡し、履歴のファイルに書けてから受信済みにする
    /// （先に受信済みにすると、その間に終了したときに二度と届かない）
    /// - Parameter commit: 状態を進める。2 つ目の引数は、受け取った後に履歴が消去されたか
    private func handOver(
        _ items: [ClipboardItem], clears: Int, run: Int, commit: @escaping @Sendable (inout State, Bool) -> Void
    ) {
        DispatchQueue.main.async { [self] in
            let finish: @Sendable (Bool) -> Void = { [self] saved in
                let current = lock.withLock { () -> Bool in
                    guard fetchRun == run else { return false }  // やり直しが決まった。後のページだけ先に進めない
                    if saved {
                        commit(&state, self.clears != clears)
                        save()
                    } else {
                        fetchRun += 1
                    }
                    return true
                }
                guard current else { return }
                queue.async { [self] in
                    if saved {
                        fetchBackoff = Backoff()
                    } else {
                        fetchBackoff.fail(uptime())
                        lastError = "クリップボードの同期: 履歴を保存できませんでした"
                        publish()
                    }
                }
            }
            // 消去はメインスレッドで行われるので、ここで見れば「消した直後に戻ってくる」ことが無い
            guard lock.withLock({ self.clears == clears }) else {
                discard(items)
                finish(true)
                return
            }
            deliver(items, finish)
        }
    }

    /// 届いた 1 行を履歴の形にする。通信できないときだけ throw（同じ所からやり直す）
    private func receive(_ wire: WireItem, _ cycle: Cycle) throws -> Received {
        let connection = cycle.connection
        guard let sealed = Data(base64Encoded: wire.payload),
              let plain = connection.crypto.open(sealed, part: .meta, id: wire.id),
              let meta = try? JSONDecoder().decode(Meta.self, from: plain) else {
            clipboardSyncLog.error("クリップボード同期: 読めない行を飛ばしました（トークンの変更前に送られた可能性）")
            return .skip
        }
        let id = HistorySync.normalizedUUID(wire.id)
        let date = HistorySync.parseDate(meta.date)
        guard wire.kind == "image" else {
            guard !meta.text.isEmpty else { return .skip }
            return .item(ClipboardItem(
                id: id, text: meta.text, date: date, appBundleID: nil, appName: meta.appName, device: wire.device))
        }

        let response = try perform("GET", "/clipboard/blob/\(wire.id)", body: nil, cycle)
        guard response.status == 200 else { return .later }
        guard let png = connection.crypto.open(response.data, part: .blob, id: wire.id) else { return .skip }
        // 書けなかった（空き容量不足など）ときも、後でやり直す
        guard let image = ClipboardHistoryStore.storeImage(png, id: id, in: imagesDirectory) else { return .later }
        return .item(ClipboardItem(
            id: id, text: "", date: date, appBundleID: nil, appName: meta.appName, image: image, device: wire.device))
    }

    // MARK: - HTTP・保存

    private func perform(
        _ method: String, _ path: String, body: Data?, _ cycle: Cycle, pending: UUID? = nil
    ) throws -> (status: Int, data: Data) {
        let connection = cycle.connection
        guard let url = URL(string: connection.url + path) else { throw SyncError(message: "同期サーバー URL が不正です") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer \(connection.token)", forHTTPHeaderField: "Authorization")
        if method == "POST" { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let semaphore = DispatchSemaphore(value: 0)
        var result: (Int, Data)?
        // 確認と通信の開始を同じロックの中で行う（OFF・消去が済んだ後に新しい通信を始めない。
        // 終了処理が閉じた後のセッションで通信を作ると例外で落ちるので、それも防ぐ）
        let started = lock.withLock { () -> Bool in
            guard isCurrent(cycle, pending: pending) else { return false }
            urlSession.dataTask(with: request) { data, response, error in
                // 途中で切れた応答を完全な物として扱わない
                if error == nil, let http = response as? HTTPURLResponse { result = (http.statusCode, data ?? Data()) }
                semaphore.signal()
            }.resume()
            return true
        }
        guard started else { throw Superseded() }
        semaphore.wait()  // 上限はセッションの timeoutIntervalForResource（120 秒）
        guard let result else { throw SyncError(message: "ネットワークエラー") }
        return result
    }

    /// 状態をファイルへ残す。lock を持ったまま呼ぶ（写しを取った順に書かれるように）。JSON 化と書き込みは裏で行う
    private func save() {
        let snapshot = state
        saveQueue.async { [self] in
            lastSaveSucceeded = false
            do {
                try JSONEncoder().encode(snapshot).write(to: stateURL, options: .atomic)
                // 送信待ちにはコピーした本文が入るので、履歴ファイルと同じく本人だけが読めるようにする
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
                lastSaveSucceeded = true
            } catch {
                clipboardSyncLog.error("クリップボード同期: 状態を保存できませんでした")
            }
        }
    }

    private func publish() {
        queue.async { [self] in onStatus?(lock.withLock { state.outbox.count }, lastError) }
    }

    // MARK: - JSON 型

    /// 暗号化して送る本文
    private struct Meta: Codable {
        let text: String
        let date: String
        let appName: String?
        var width: Int?
        var height: Int?

        enum CodingKeys: String, CodingKey {
            case text, date, width, height
            case appName = "app_name"
        }
    }

    private struct WireItem: Codable {
        let seq: Int?
        let id: String
        let device: String
        let kind: String
        let payload: String
        let blobSize: Int

        enum CodingKeys: String, CodingKey {
            case seq, id, device, kind, payload
            case blobSize = "blob_size"
        }
    }

    private struct PostEnvelope: Encodable { let items: [WireItem] }

    private struct GetEnvelope: Decodable {
        let items: [WireItem]
        let latest: Int
        /// 続きがあるか（1 回の応答は件数と大きさで切られる）
        let more: Bool
    }
}
