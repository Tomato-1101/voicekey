//
//  RecentRecordingStore.swift
//  小声の認識を後で検証できるよう、加工前の録音だけを Mac 内に一時保存する。
//

import AVFoundation
import Foundation

/// 保存と設定画面からの消去を直列化し、消去後に書きかけの録音が残らないようにする。
final class RecentRecordingStore {
    static let shared = RecentRecordingStore()

    private let queue = DispatchQueue(label: "voicekey.recent-recordings", qos: .utility)
    private let directory: URL?
    private let now: () -> Date
    private let availableBytes: (URL) throws -> Int64

    /// テストでは一時フォルダと仮の時刻・空き容量を使い、実際の録音に触れない。
    init(directory: URL? = nil, now: @escaping () -> Date = Date.init,
         availableBytes: @escaping (URL) throws -> Int64 = { url in
             let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
             return Int64(values.volumeAvailableCapacity ?? 0)
         }) {
        self.directory = directory
        self.now = now
        self.availableBytes = availableBytes
    }

    /// audio キューでは長さだけを見て、配列を変更せずに共有する。保存先の解決も別キューで行う。
    func save(_ samples: [Float], backend: Backend) {
        guard samples.count >= Int(AudioRecorder.sampleRate * 0.3) else { return }
        queue.async { [self] in
            do {
                let folder = try ensureDirectory()
                guard try availableBytes(folder) >= 1_000_000_000 else {
                    ActionLog.shared.write("audio", "録音保存を省略（空き容量が 1GB 未満）")
                    return
                }
                let date = now()
                let files = try recordings(in: folder)
                let url = Self.destination(in: folder, date: date, backend: backend, existing: files)
                try Self.writeWAV(samples, to: url, date: date)
                let levels = Self.levels(samples)
                let details = String(format: "%.2fs RMS=%.1fdBFS peak=%.1fdBFS",
                                     Double(samples.count) / AudioRecorder.sampleRate, levels.rms, levels.peak)
                ActionLog.shared.write("audio", "録音保存 \(url.lastPathComponent) \(details) backend=\(backend.rawValue)")

                // 書き込みに失敗した回で、以前の録音を押し出さない。
                try Self.remove(Self.expiredFiles(files, now: date))
            } catch {
                ActionLog.shared.write("audio", "録音の保存・整理に失敗 code=\((error as NSError).code)")
            }
        }
    }

    /// Finder に渡す前に、初回のフォルダ作成も保存と同じ権限で済ませる。
    func prepareDirectory(completion: @escaping (URL?) -> Void) {
        queue.async { [self] in
            let folder = try? ensureDirectory()
            DispatchQueue.main.async { completion(folder) }
        }
    }

    /// WAV 以外を巻き込まず、消去が完了してから画面に結果を返す。
    func deleteAll(completion: @escaping (Bool) -> Void) {
        queue.async { [self] in
            do {
                let files = try recordings(in: ensureDirectory())
                try Self.remove(files.map(\.url))
                DispatchQueue.main.async { completion(true) }
            } catch {
                DispatchQueue.main.async { completion(false) }
            }
        }
    }

    /// 1 本がロックされていても他の録音を残し続けない。失敗は最後にまとめて呼び出し元へ返す。
    private static func remove(_ urls: [URL]) throws {
        var failure: Error?
        for url in urls {
            do { try FileManager.default.removeItem(at: url) }
            catch { failure = error }
        }
        if let failure { throw failure }
    }

    /// 録音フォルダがリンクに置き換わっていたら、リンク先の権限変更や消去をしない。
    private func ensureDirectory() throws -> URL {
        let fm = FileManager.default
        let folder = directory ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("voicekey", isDirectory: true)
            .appendingPathComponent("recent-recordings", isDirectory: true)
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: permissions)
        let attributes = try fm.attributesOfItem(atPath: folder.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try fm.setAttributes(permissions, ofItemAtPath: folder.path)
        return folder
    }

    /// 同じ秒に続けて保存しても順序を失わないよう、秒未満も含む更新日時を使う。
    private func recordings(in folder: URL) throws -> [(url: URL, date: Date)] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        return try urls.compactMap { url in
            guard url.pathExtension.lowercased() == "wav" else { return nil }
            let values = try url.resourceValues(forKeys: keys)
            guard values.isRegularFile == true, let date = values.contentModificationDate else { return nil }
            return (url, date)
        }
    }

    /// 今回の 1 本を含めて 30 本に収める。ちょうど 7 日前の録音は残す。
    static func expiredFiles(_ previous: [(url: URL, date: Date)], now: Date) -> [URL] {
        let cutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let newestFirst = previous.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.url.lastPathComponent.compare($1.url.lastPathComponent, options: .numeric) == .orderedDescending
        }
        return newestFirst.enumerated().compactMap { index, file in
            index >= 29 || file.date < cutoff ? file.url : nil
        }
    }

    /// ローカル時刻を検証ログと照合できるようにし、同じ秒の録音は連番で区別する。
    private static func destination(in folder: URL, date: Date, backend: Backend,
                                    existing: [(url: URL, date: Date)]) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        let stem = "\(formatter.string(from: date))_\(backend.rawValue)"
        let names = Set(existing.map { $0.url.lastPathComponent })
        var name = "\(stem).wav"
        var number = 1
        while names.contains(name) {
            number += 1
            name = "\(stem)_\(number).wav"
        }
        return folder.appendingPathComponent(name)
    }

    /// 小さい音を PCM16 に丸めない。ヘッダが確定してから完成名に移し、書きかけを検証に使わせない。
    private static func writeWAV(_ samples: [Float], to url: URL, date: Date) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: AudioRecorder.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false
        ]
        let fm = FileManager.default
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).wav")
        do {
            // AVAudioFile は解放時に WAV の長さを書き戻すので、移動前に解放する。
            try autoreleasepool {
                let file = try AVAudioFile(forWriting: temporary, settings: settings)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
                guard let frames = AVAudioFrameCount(exactly: samples.count),
                      let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames),
                      let channel = buffer.floatChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
                buffer.frameLength = frames
                channel.update(from: samples, count: samples.count)
                try file.write(from: buffer)
            }
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: temporary.path)
            try fm.moveItem(at: temporary, to: url)
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    /// 正規化で隠れる小声と瞬間的な大音量を区別するため、全サンプルから両方を求める。
    static func levels(_ samples: [Float]) -> (rms: Double, peak: Double) {
        var sum = 0.0
        var peak = 0.0
        for sample in samples {
            let value = Double(sample)
            sum += value * value
            peak = max(peak, abs(value))
        }
        return (10 * log10(sum / Double(samples.count)), 20 * log10(peak))
    }
}
