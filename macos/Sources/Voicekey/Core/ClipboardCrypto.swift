//
//  ClipboardCrypto.swift
//  クリップボード同期の暗号化（Windows 版 src/core/clipboard_crypto.py と同じ形式）
//
//  コピーした中身には鍵やパスワードも混ざりうるので、端末の中で暗号化してから送る。
//  サーバーのデータベースには読めない形でしか残らない。
//
//  形式: AES-256-GCM の「ナンス 12 バイト + 暗号文 + タグ 16 バイト」。
//  鍵は共有トークンから HKDF-SHA256 で作る（両端末が同じトークンを持っているので鍵の受け渡しが要らない）。
//

import CryptoKit
import Foundation

struct ClipboardCrypto {

    private let key: SymmetricKey

    init(token: String) {
        key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(token.utf8)),
            salt: Data("voicekey-clipboard".utf8),
            info: Data("v1".utf8),
            outputByteCount: 32
        )
    }

    /// 暗号文を別の行や別の用途へ付け替えられないように結び付ける情報
    enum Part: String {
        case meta, blob
    }

    private func bound(_ part: Part, _ id: String) -> Data { Data("\(part.rawValue):\(id)".utf8) }

    func seal(_ data: Data, part: Part, id: String) -> Data? {
        try? AES.GCM.seal(data, using: key, authenticating: bound(part, id)).combined
    }

    /// トークンが違う・壊れているときは nil
    func open(_ data: Data, part: Part, id: String) -> Data? {
        guard let box = try? AES.GCM.SealedBox(combined: data) else { return nil }
        return try? AES.GCM.open(box, using: key, authenticating: bound(part, id))
    }
}
