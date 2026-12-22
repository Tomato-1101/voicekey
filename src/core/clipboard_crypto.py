"""
クリップボード同期の暗号化（Mac 版 ClipboardCrypto.swift と同じ形式）

コピーした中身には鍵やパスワードも混ざりうるので、端末の中で暗号化してから送る。
サーバーのデータベースには読めない形でしか残らない。

形式: AES-256-GCM の「ナンス 12 バイト + 暗号文 + タグ 16 バイト」。
鍵は共有トークンから HKDF-SHA256 で作る（両端末が同じトークンを持っているので鍵の受け渡しが要らない）。
"""

import os
from typing import Optional

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

_NONCE_LEN = 12

# 暗号文を別の行や別の用途へ付け替えられないように結び付ける種類（Mac の ClipboardCrypto.Part）
PART_META = "meta"
PART_BLOB = "blob"


class ClipboardCrypto:
    """共有トークンから作った鍵で、クリップボードの中身を暗号化・復号する。"""

    def __init__(self, token: str) -> None:
        """
        Args:
            token: 両端末で共有している同期トークン
        """
        key = HKDF(
            algorithm=hashes.SHA256(), length=32, salt=b"voicekey-clipboard", info=b"v1"
        ).derive(token.encode("utf-8"))
        self._aead = AESGCM(key)

    @staticmethod
    def _bound(part: str, item_id: str) -> bytes:
        return f"{part}:{item_id}".encode("utf-8")

    def seal(self, data: bytes, part: str, item_id: str) -> bytes:
        """暗号化する。"""
        nonce = os.urandom(_NONCE_LEN)
        return nonce + self._aead.encrypt(nonce, data, self._bound(part, item_id))

    def open(self, data: bytes, part: str, item_id: str) -> Optional[bytes]:
        """復号する。トークンが違う・壊れているときは None。"""
        try:
            return self._aead.decrypt(data[:_NONCE_LEN], data[_NONCE_LEN:], self._bound(part, item_id))
        except (InvalidTag, ValueError):
            return None
