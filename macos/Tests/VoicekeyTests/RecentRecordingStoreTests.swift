//
//  RecentRecordingStoreTests.swift
//  小声の精度と保存上限を、マイクや本人の録音フォルダに触れず検証する。
//

import AVFoundation
import XCTest
@testable import voicekey

final class RecentRecordingStoreTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let date = Date(timeIntervalSince1970: 1_800_000_000)
    private let samples = [Float](repeating: 0.00000123, count: 4_800)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }

    /// 通常ケースも空き容量の境界（ちょうど 1GB）で動かす。
    private func makeStore(bytes: Int64 = 1_000_000_000) -> RecentRecordingStore {
        RecentRecordingStore(directory: folder, now: { [date] in date }, availableBytes: { _ in bytes })
    }

    /// 同じ直列キューでフォルダを開く準備ができれば、先に依頼した保存と掃除は完了している。
    private func files(after store: RecentRecordingStore) throws -> [URL] {
        let ready = expectation(description: "保存と掃除が完了")
        store.prepareDirectory { url in
            XCTAssertNotNil(url)
            ready.fulfill()
        }
        wait(for: [ready], timeout: 5)
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func testFloatWAVRoundTripAndPermissions() throws {
        let store = makeStore()
        // PCM16 では消える小声と末尾の負の値も、サンプル単位で残ることを確かめる。
        let original = samples + [0, 0.75, -0.00000031]
        store.save(original, backend: .appleLocal)
        let url = try XCTUnwrap(files(after: store).first)
        XCTAssertTrue(url.lastPathComponent.hasSuffix("_apple_local.wav"))
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.fileFormat.commonFormat, .pcmFormatFloat32)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(file.length, AVAudioFramePosition(original.count))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        XCTAssertEqual(Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))), original)
        if #available(macOS 26.0, *) {
            XCTAssertEqual(LocalSttTestRunner.loadSamples(url.path), original)
        }
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: folder.path)
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(directoryAttributes[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(fileAttributes[.posixPermissions] as? Int, 0o600)
    }

    func testThirtyFirstRecordingRemovesOldest() throws {
        // 時刻は保存キュー内だけで進め、ファイルシステムの時計や待ち時間に依存させない。
        var next = date
        let store = RecentRecordingStore(directory: folder, now: {
            defer { next.addTimeInterval(1) }
            return next
        }, availableBytes: { _ in 1_000_000_000 })
        store.save(samples, backend: .soniox)
        let oldest = try XCTUnwrap(files(after: store).first)
        for _ in 0..<29 { store.save(samples, backend: .soniox) }
        let before = try files(after: store)
        XCTAssertEqual(before.count, 30)
        XCTAssertTrue(before.contains(oldest))
        store.save(samples, backend: .soniox)
        let after = try files(after: store)
        XCTAssertEqual(after.count, 30)
        XCTAssertEqual(Set(before).subtracting(after), [oldest])
    }

    func testOnlyOlderThanSevenDaysExpires() throws {
        let store = makeStore()
        let cutoff = date.addingTimeInterval(-7 * 24 * 60 * 60)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = folder.appendingPathComponent("old.wav")
        let boundary = folder.appendingPathComponent("boundary.wav")
        try Data().write(to: old)
        try Data().write(to: boundary)
        try FileManager.default.setAttributes([.modificationDate: cutoff.addingTimeInterval(-1)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: cutoff], ofItemAtPath: boundary.path)
        store.save(samples, backend: .soniox)
        // URL 同士で比べると /var と /private/var の表記の違いで一致しないので、ファイル名で比べる
        let names = try files(after: store).map(\.lastPathComponent)
        XCTAssertEqual(names.count, 2)
        XCTAssertTrue(names.contains(boundary.lastPathComponent))
        XCTAssertFalse(names.contains(old.lastPathComponent))
    }

    func testLessThanOneGBSkipsSave() throws {
        let store = makeStore(bytes: 999_999_999)
        store.save(samples, backend: .soniox)
        XCTAssertTrue(try files(after: store).isEmpty)
    }

    func testMinimumLengthIsThreeTenthsOfASecond() throws {
        let store = makeStore()
        store.save(Array(samples.dropLast()), backend: .soniox)
        XCTAssertTrue(try files(after: store).isEmpty)
        store.save(samples, backend: .soniox)
        XCTAssertEqual(try files(after: store).count, 1)
    }

    func testDeleteAllIncludesPendingSavesAndPreservesOtherFiles() throws {
        let store = makeStore()
        store.save(samples, backend: .soniox)
        XCTAssertEqual(try files(after: store).count, 1)
        let other = folder.appendingPathComponent("memo.txt")
        try Data().write(to: other)
        store.save(samples, backend: .groq)
        let done = expectation(description: "全消去が完了")
        store.deleteAll { success in
            XCTAssertTrue(success)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertTrue(try files(after: store).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testSameSecondAddsSequenceNumber() throws {
        let store = makeStore()
        store.save(samples, backend: .soniox)
        store.save(samples, backend: .soniox)
        let names = try files(after: store).map(\.lastPathComponent)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        let stem = formatter.string(from: date) + "_soniox"
        XCTAssertEqual(names, ["\(stem).wav", "\(stem)_2.wav"])
    }

    func testLevelsUseEntireRecordingAndAbsolutePeak() {
        let levels = RecentRecordingStore.levels([-0.5, 0, 0, 0])
        XCTAssertEqual(levels.rms, -12.0412, accuracy: 0.0001)
        XCTAssertEqual(levels.peak, -6.0206, accuracy: 0.0001)
    }
}
