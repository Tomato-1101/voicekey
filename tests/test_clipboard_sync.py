"""クリップボードの同期（clipboard_sync・clipboard_crypto・history_sync の確認）と画像の履歴のテスト。

httpx.MockTransport で Worker を模擬し、実通信・実 keyring・実クリップボードに触れない。
模擬 Worker は sync-worker/src/index.js の /changes・/clipboard・/clipboard/blob と同じ約束で動く。
"""

import base64
import json
import os
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

import httpx
from PySide6.QtCore import QMimeData, QObject, Signal
from PySide6.QtGui import QColor, QImage
from PySide6.QtWidgets import QApplication

from src.core import clipboard_history
from src.core.clipboard_crypto import PART_BLOB, PART_META, ClipboardCrypto
from src.core.clipboard_history import ClipboardHistoryStore, _encode_png
from src.core.clipboard_sync import ClipboardSync
from src.core.history import HistoryStore
from src.core.history_sync import HistorySync
from src.ui.side_notch import SideNotchHistoryPanel, display_text, marked_mime_data
from src.utils import secrets

_app = QApplication.instance() or QApplication([])

TOKEN = "fake-token-for-tests"
URL = "https://sync.test"


def _png(color: str = "red", width: int = 40, height: int = 20) -> bytes:
    image = QImage(width, height, QImage.Format.Format_ARGB32)
    image.fill(QColor(color))
    return _encode_png(image)


class _FakeWorker:
    """Worker の代わり（メモリ上の一覧と画像置き場）。"""

    def __init__(self):
        self.rows = []
        self.blobs = {}
        self.requests = []
        self.on_page = None  # 一覧を返す直前に行うこと（受信中の消去の再現）
        self.timeout = set()  # 応答しない (method, path の先頭)
        self.status = {}  # (method, path の先頭) → 返す状態（障害の再現）

    def __call__(self, request: httpx.Request) -> httpx.Response:
        method, path = request.method, request.url.path
        self.requests.append((method, path))
        for m, prefix in self.timeout:
            if m == method and path.startswith(prefix):
                raise httpx.ReadTimeout("test", request=request)
        for (m, prefix), status in self.status.items():
            if m == method and path.startswith(prefix):
                return httpx.Response(status, json={"error": "test"})
        if path == "/changes":
            return httpx.Response(200, json={"history": "", "clipboard": len(self.rows)})
        if path == "/history":
            return httpx.Response(200, json={"items": []})
        if path.startswith("/clipboard/blob/"):
            key = path.rsplit("/", 1)[1]
            if method == "PUT":
                self.blobs[key] = request.content
                return httpx.Response(200, json={"ok": True})
            return httpx.Response(200, content=self.blobs[key]) if key in self.blobs else httpx.Response(404, json={})
        if method == "POST":
            for item in json.loads(request.content)["items"]:
                if all(r["id"] != item["id"] for r in self.rows):
                    self.rows.append(dict(item, seq=len(self.rows) + 1))
            return httpx.Response(200, json={"accepted": 1})
        q = request.url.params
        rows = [r for r in self.rows if r["seq"] > int(q["after"]) and r["device"] != q["exclude"]]
        if self.on_page is not None:
            self.on_page()
        limit = int(q["limit"])
        return httpx.Response(
            200, json={"items": rows[:limit], "latest": len(self.rows), "more": len(rows) > limit})

    def push_from_mac(self, item_id: str, text: str = "", png: bytes = None, date="2026-12-22T01:00:00.000Z"):
        """Mac が送った 1 行を置く。"""
        crypto = ClipboardCrypto(TOKEN)
        meta = json.dumps({"text": text, "date": date, "app_name": "Safari"}).encode()
        if png is not None:
            self.blobs[item_id] = crypto.seal(png, PART_BLOB, item_id)
        self.rows.append({
            "seq": len(self.rows) + 1, "id": item_id, "device": "mac",
            "kind": "text" if png is None else "image",
            "payload": base64.b64encode(crypto.seal(meta, PART_META, item_id)).decode(),
            "blob_size": 0 if png is None else len(self.blobs[item_id]),
        })


class _FakeClipboard(QObject):
    dataChanged = Signal()

    def __init__(self):
        super().__init__()
        self._mime = QMimeData()

    def mimeData(self):  # noqa: N802
        return self._mime

    def put(self, mime):
        self._mime = mime
        self.dataChanged.emit()


class _Base(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self._tmp.name)
        self.worker = _FakeWorker()
        self.client = httpx.Client(transport=httpx.MockTransport(self.worker))
        self.stores = []
        self.store = self._store()
        self.clipboard = _FakeClipboard()
        self.store.start(self.clipboard)
        self.sync = self._sync(self.store)

    def tearDown(self):
        for store in self.stores:
            store.flush()
            writer = store._writer
            if writer is not None:
                writer.join(timeout=5)
        self._tmp.cleanup()

    def _store(self, limit=200):
        store = ClipboardHistoryStore(file_path=self.dir / "clipboard_history.json", limit=limit)
        self.stores.append(store)
        return store

    def _sync(self, store):
        sync = ClipboardSync(store, client=self.client)
        sync.set_server(URL)
        store.share_sender = sync.sender
        store.on_clear = sync.discard_pending
        return sync

    def _copy_image(self, png: bytes):
        mime = QMimeData()
        mime.setData("image/png", png)
        mime.setImageData(QImage.fromData(png))
        self.clipboard.put(mime)
        self.store.flush()

    def _copy_text(self, text: str):
        mime = QMimeData()
        mime.setText(text)
        self.clipboard.put(mime)

    def _images(self):
        folder = self.dir / "clipboard_images"
        return sorted(p.name for p in folder.iterdir()) if folder.exists() else []


class CryptoTests(unittest.TestCase):
    def test_round_trip_and_binding(self):
        c = ClipboardCrypto(TOKEN)
        sealed = c.seal("秘密".encode(), PART_META, "a")
        self.assertNotIn("秘密".encode(), sealed)
        self.assertEqual(c.open(sealed, PART_META, "a").decode(), "秘密")
        self.assertIsNone(c.open(sealed, PART_META, "b"))   # 別の行へ付け替えられない
        self.assertIsNone(c.open(sealed, PART_BLOB, "a"))
        self.assertIsNone(ClipboardCrypto("other").open(sealed, PART_META, "a"))
        self.assertIsNone(c.open(b"short", PART_META, "a"))

    def test_reads_fixed_vector_shared_with_mac(self):
        """Mac のテスト（ClipboardSyncTests）と同じ暗号文を読めること＝両 OS の形式が同じ。"""
        sealed = base64.b64decode(FIXED_VECTOR)
        self.assertEqual(ClipboardCrypto("shared-token").open(sealed, PART_META, "id-1").decode(), "両方で読める")


# トークン "shared-token"・id "id-1"・種類 meta・ナンス 0x00..0x0b で作った暗号文
FIXED_VECTOR = "AAECAwQFBgcICQoLdFsvoAx6ivveCgTtmSMZNuK44SUSfUjHEd+HLiKXyaPvSg=="


class ImageHistoryTests(_Base):
    def test_records_png_as_is(self):
        png = _png()
        self._copy_image(png)
        entry = self.store.items()[0]
        self.assertEqual((entry["image"]["width"], entry["image"]["height"]), (40, 20))
        self.assertEqual(self.store.image_path(entry).read_bytes(), png)

    def test_records_bitmap_without_png(self):
        mime = QMimeData()
        mime.setImageData(QImage.fromData(_png("blue")))
        self.clipboard.put(mime)
        self.store.flush()
        self.assertEqual(self.store.items()[0]["image"]["width"], 40)

    def test_text_wins_when_both_are_present(self):
        mime = QMimeData()
        mime.setText("A1\tB1")
        mime.setImageData(QImage.fromData(_png()))
        self.clipboard.put(mime)
        self.assertEqual(self.store.items()[0]["text"], "A1\tB1")
        self.assertEqual(self._images(), [])

    def test_marked_image_is_not_recorded(self):
        self.clipboard.put(marked_mime_data("", QImage.fromData(_png())))
        self.store.flush()
        self.assertEqual(self.store.items(), [])

    def test_same_image_moves_to_front_with_one_file(self):
        self._copy_image(_png())
        self._copy_text("間")
        self._copy_image(_png())
        self.assertEqual([bool(e.get("image")) for e in self.store.items()], [True, False])
        self.assertEqual(len(self._images()), 1)

    def test_caps_images_but_keeps_text(self):
        with mock.patch.object(clipboard_history, "MAX_IMAGES", 2):
            self._copy_text("最初")
            for color in ("red", "green", "blue"):
                self._copy_image(_png(color))
        self.assertEqual([e["text"] for e in self.store.items()], ["", "", "最初"])
        self.assertEqual(len(self._images()), 2)

    def test_caps_total_bytes(self):
        size = len(_png("red"))
        with mock.patch.object(clipboard_history, "MAX_IMAGE_BYTES", int(size * 1.5)):
            self._copy_image(_png("red"))
            self._copy_image(_png("green"))
        self.assertEqual(len(self._images()), 1)

    def test_one_huge_image_does_not_push_out_the_others(self):
        small, huge = _png("red"), _png("blue", 400, 400)
        with mock.patch.object(clipboard_history, "MAX_IMAGE_BYTES", len(huge) - 1):
            self._copy_image(small)
            self._copy_image(huge)
        self.assertEqual([e["image"]["width"] for e in self.store.items()], [40])

    def test_paste_notice_never_waits_for_history_lock(self):
        with self.store._lock:  # 履歴の整理中でも、貼り付けの直前の知らせは待たない
            thread = threading.Thread(target=self.store.ignore_next_change, args=("貼る文",), daemon=True)
            thread.start()
            thread.join(timeout=2)
            self.assertFalse(thread.is_alive())

    def test_late_image_keeps_copy_order(self):
        with self.store._lock:  # 変換を待たせている間に文字をコピーした場合
            entry = self.store._new_entry("", None, None)
        time.sleep(0.005)
        self._copy_text("後の文")
        self.store._record_image(entry, _png(), None, self.store.clear_generation, None)
        self.assertEqual([e["text"] for e in self.store.items()], ["後の文", ""])

    def test_clear_removes_files_and_pending(self):
        self._copy_image(_png())
        self.assertEqual(self.sync.pending, 1)
        self.assertTrue(self.store.clear())
        self.store.flush()
        self.assertEqual((self._images(), self.sync.pending), ([], 0))

    def test_survives_restart_and_removes_orphans(self):
        self._copy_image(_png())
        (self.dir / "clipboard_images" / "orphan.png").write_bytes(b"x")
        again = self._store()
        self.assertEqual(again.items()[0]["image"]["width"], 40)
        self.assertEqual(self._images(), [again.items()[0]["image"]["file"]])

    def test_corrupt_history_keeps_images(self):
        self._copy_image(_png())
        (self.dir / "clipboard_history.json").write_text("{壊れた", encoding="utf-8")
        self.assertEqual(self._store().items(), [])
        self.assertEqual(len(self._images()), 1)

    def test_entry_without_file_is_dropped(self):
        self._copy_image(_png())
        self.store.image_path(self.store.items()[0]).unlink()
        self.assertEqual(self._store().items(), [])


class SyncTests(_Base):
    def test_sends_encrypted_text_and_image(self):
        self._copy_text("sk-秘密の鍵")
        png = _png()
        self._copy_image(png)
        self.sync.run(TOKEN, URL)
        self.assertEqual([r["kind"] for r in self.worker.rows], ["text", "image"])
        self.assertNotIn("秘密", json.dumps(self.worker.rows, ensure_ascii=False))
        crypto = ClipboardCrypto(TOKEN)
        row = self.worker.rows[1]
        self.assertEqual(crypto.open(self.worker.blobs[row["id"]], PART_BLOB, row["id"]), png)
        meta = json.loads(crypto.open(base64.b64decode(self.worker.rows[0]["payload"]), PART_META, self.worker.rows[0]["id"]))
        self.assertEqual(meta["text"], "sk-秘密の鍵")
        self.assertTrue(meta["date"].endswith("Z"))
        self.assertEqual(self.sync.pending, 0)
        # 画像の本体が行より先
        self.assertLess(self.worker.requests.index(("PUT", f"/clipboard/blob/{row['id']}")), len(self.worker.requests) - 2)

    def test_receives_in_date_order_without_echo(self):
        self._copy_text("この PC の文")
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000001", text="Mac の文")
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000002", png=_png("green"))
        self.sync.run(TOKEN, URL)
        items = self.store.items()
        self.assertEqual([e["text"] for e in items], ["この PC の文", "", "Mac の文"])
        self.assertEqual(items[2]["device"], "mac")
        self.assertEqual(self.store.image_path(items[1]).read_bytes(), _png("green"))
        # 届いた分を送り返さない・もう一度受け取らない
        self.assertEqual(self.sync.pending, 0)
        self.assertFalse(self.sync.needs_run(len(self.worker.rows)))

    def test_many_pages(self):
        for i in range(45):
            self.worker.push_from_mac(f"0a0b0c0d-0000-4000-8000-{i:012d}", text=f"t{i}", date=f"2026-12-22T01:00:{i:02d}.000Z")
        self.sync.run(TOKEN, URL)
        self.assertEqual([e["text"] for e in self.store.items()], [f"t{i}" for i in reversed(range(45))])

    def test_failure_keeps_pending_and_backs_off(self):
        self._copy_text("あ")
        self.worker.status[("POST", "/clipboard")] = 500
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000009", text="Mac の文")
        self.sync.run(TOKEN, URL)
        self.assertEqual(len(self.store.items()), 2)  # 送れなくても受信は進む
        self.worker.rows.clear()
        self.assertEqual((self.sync.pending, self.sync.last_error), (1, "クリップボードの同期: HTTP 500"))
        count = len(self.worker.requests)
        self.sync.run(TOKEN, URL)
        # 待ち時間の間は送らない（受信の確認だけ）
        self.assertNotIn(("POST", "/clipboard"), self.worker.requests[count:])
        self.worker.status.clear()
        # 再起動しても送信待ちは残り、続きから送る
        again = self._sync(self.store)
        again.run(TOKEN, URL)
        self.assertEqual((again.pending, len(self.worker.rows)), (0, 1))

    def test_rejected_item_does_not_block_the_rest(self):
        self._copy_image(_png())
        self._copy_text("後ろの文")
        self.worker.status[("PUT", "/clipboard/blob")] = 413
        self.sync.run(TOKEN, URL)
        self.assertEqual([r["kind"] for r in self.worker.rows], ["text"])
        self.assertEqual(self.sync.pending, 0)

    def test_huge_text_stays_local(self):
        self._copy_text("あ" * 400_000)
        self.sync.run(TOKEN, URL)
        self.assertEqual((self.worker.rows, self.sync.pending, len(self.store.items())), ([], 0, 1))

    def test_missing_blob_does_not_block_and_is_retried(self):
        item = "0a0b0c0d-0000-4000-8000-000000000001"
        self.worker.push_from_mac(item, png=_png())
        blob = self.worker.blobs.pop(item)
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000002", text="後ろ")
        self.sync.run(TOKEN, URL)
        self.assertEqual([e["text"] for e in self.store.items()], ["後ろ"])
        self.assertTrue(self.sync.needs_run(2))
        # 再起動しても取り直しの予定は残り、本体が見えるようになれば入る
        self.worker.blobs[item] = blob
        again = self._sync(self.store)
        again.run(TOKEN, URL)
        self.assertEqual(len(self.store.items()), 2)
        self.assertFalse(again.needs_run(2))

    def test_missing_blob_is_given_up(self):
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000001", png=_png())
        self.worker.blobs.clear()
        for _ in range(9):
            self.sync.set_server(URL)
            self.sync.run(TOKEN, URL)
        self.assertFalse(self.sync.needs_run(1))

    def test_image_refusal_does_not_block_text(self):
        self._copy_image(_png())
        self._copy_text("後ろの文")
        self.worker.status[("PUT", "/clipboard/blob")] = 500  # KV の 1 日の書き込み上限など
        self.sync.run(TOKEN, URL)
        self.assertEqual([r["kind"] for r in self.worker.rows], ["text"])
        self.assertEqual(self.sync.pending, 1)

    def test_switching_off_midway_stops_the_rest(self):
        for stop in (lambda: self.sync.set_server(None), self.store.stop, self.store.clear):
            with self.subTest(stop=stop):
                self.sync.set_server(URL)
                self.store.start(self.clipboard)
                self.sync.discard_pending()
                self.worker.rows.clear()
                for text in "あいう":
                    self._copy_text(text)
                original = self.sync._accepted
                with mock.patch.object(self.sync, "_accepted", side_effect=lambda resp: (stop(), original(resp))[1]):
                    self.sync.run(TOKEN, URL)
                self.assertEqual(len(self.worker.rows), 1)

    def test_clear_while_receiving_does_not_come_back(self):
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000001", text="消す前に届きかけた文")
        self.worker.on_page = self.store.clear
        self.sync.run(TOKEN, URL)
        self.assertEqual(self.store.items(), [])
        self.assertFalse(self.sync.needs_run(1))

    def test_off_and_on_while_receiving_does_not_lose_image(self):
        item = "0a0b0c0d-0000-4000-8000-000000000001"
        self.worker.push_from_mac(item, png=_png())
        blob = self.worker.blobs.pop(item)
        original = self.sync._receive

        def toggled(*args):
            result = original(*args)
            self.sync.set_server(None)
            self.sync.set_server(URL)
            return result

        with mock.patch.object(self.sync, "_receive", side_effect=toggled):
            self.sync.run(TOKEN, URL)
        self.assertTrue(self.sync.needs_run(1))
        self.worker.blobs[item] = blob
        self.sync.run(TOKEN, URL)
        self.assertEqual(len(self.store.items()), 1)

    def test_clear_with_config_change_while_receiving_does_not_come_back(self):
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000001", text="消した文")
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000002", png=_png())
        blob = self.worker.blobs.pop("0a0b0c0d-0000-4000-8000-000000000002")
        original = self.sync._receive

        def interrupted(wire, *args):
            result = original(wire, *args)
            if wire["kind"] == "image":
                self.store.clear()
                self.sync.set_server(URL)
            return result

        with mock.patch.object(self.sync, "_receive", side_effect=interrupted):
            self.sync.run(TOKEN, URL)
        self.worker.blobs["0a0b0c0d-0000-4000-8000-000000000002"] = blob
        self.sync.run(TOKEN, URL)
        self.sync.run(TOKEN, URL)
        self.assertEqual(self.store.items(), [])

    def test_clear_after_restart_covers_page_interrupted_by_quit(self):
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000001", text="消した文")
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000002", png=_png())
        original = self.sync._receive

        def quit_at_image(wire, *args):
            if wire["kind"] == "image":
                self.sync.stop()  # 画像の本体を取っている間に終了した
            return original(wire, *args)

        with mock.patch.object(self.sync, "_receive", side_effect=quit_at_image):
            self.sync.run(TOKEN, URL)
        self.store.flush()
        store = self._store()
        self.assertEqual(len(store.items()), 2)
        again = self._sync(store)
        store.start(_FakeClipboard())
        store.clear()
        again.run(TOKEN, URL)
        self.assertEqual(store.items(), [])

    def test_image_received_in_the_middle_of_clear_does_not_come_back(self):
        item = "0a0b0c0d-0000-4000-8000-000000000001"
        self.worker.push_from_mac(item, png=_png())
        blob = self.worker.blobs.pop(item)
        discard = self.sync.discard_pending

        def discard_then_receive():
            result = discard()
            self.sync.run(TOKEN, URL)  # 送信待ちを消してから履歴を消すまでの間に、受信が 1 周する
            return result

        self.store.on_clear = discard_then_receive
        self.assertTrue(self.store.clear())
        self.worker.blobs[item] = blob
        self.sync.set_server(URL)
        self.sync.run(TOKEN, URL)
        self.assertEqual(self.store.items(), [])

    def test_image_replaced_during_save_stays_until_next_save(self):
        self._copy_image(_png())
        self.store.flush()
        write = self.store._write
        calls = []

        def slow_write(items):
            calls.append(len(items))
            if len(calls) > 1:
                return False  # 次の一覧は書けない
            ok = write(items)
            # 書いている間に同じ画像をもう一度コピーした
            entry = self.store._new_entry("", None, None)
            self.store._record_image(entry, _png(), None, self.store.clear_generation, None)
            return ok

        with mock.patch.object(self.store, "_start_writer"), mock.patch.object(self.store, "_write", slow_write):
            self._copy_text("間")
            self.store.save_now()
            self.store.save_now()
        saved = json.loads(self.store.path.read_text(encoding="utf-8"))
        names = {e["image"]["file"] for e in saved if e.get("image")}
        self.assertTrue(names and names <= set(self._images()))

    def test_replaced_image_file_stays_until_history_is_saved(self):
        self._copy_image(_png())
        self._copy_text("間")
        self.store.flush()
        with mock.patch.object(self.store, "_write", return_value=False):
            self._copy_image(_png())  # 同じ画像なので前の行が外れるが、履歴のファイルには書けない
        self.assertEqual(len(self._images()), 2)
        self.store.flush()
        self.assertEqual(len(self._images()), 1)

    def test_cursor_waits_for_history_to_be_saved(self):
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000001", text="あ")
        with mock.patch.object(self.store, "save_now", return_value=False):
            self.sync.run(TOKEN, URL)
        self.assertTrue(self.sync.needs_run(1))

    def test_no_upload_mark_stays_local(self):
        mime = QMimeData()
        mime.setText("この PC だけ")
        mime.setData('application/x-qt-windows-mime;value="CanUploadToCloudClipboard"', b"\0\0\0\0")
        self.clipboard.put(mime)
        self.assertEqual((len(self.store.items()), self.sync.pending), (1, 0))
        mime = QMimeData()
        mime.setText("送ってよい")
        mime.setData('application/x-qt-windows-mime;value="CanUploadToCloudClipboard"', b"\1\0\0\0")
        self.clipboard.put(mime)
        self.assertEqual((len(self.store.items()), self.sync.pending), (2, 1))

    def test_image_copied_while_sharing_was_off_is_not_sent(self):
        self.sync.set_server(None)
        send = self.store._ask_sender()
        entry = self.store._new_entry("", None, None)
        self.sync.set_server(URL)  # 変換が終わる前に共有をオンにした
        self.store._record_image(entry, _png(), None, self.store.clear_generation, send)
        self.assertEqual((len(self.store.items()), self.sync.pending), (1, 0))

    def test_cleared_image_does_not_return_to_pending(self):
        # 履歴に入った直後・送信待ちに積む直前に消去された場合
        send = self.store._ask_sender()
        entry = self.store._new_entry("", None, None)
        self.store.share_sender = None

        def late(e):
            self.assertTrue(self.store.clear())
            send(e)

        self.store._record_image(entry, _png(), None, self.store.clear_generation, late)
        self.assertEqual((self.store.items(), self.sync.pending), ([], 0))

    def test_clear_fails_when_pending_file_cannot_be_written(self):
        self._copy_text("消したい文")
        self.sync.save()
        with mock.patch.object(Path, "replace", side_effect=OSError):
            self.assertFalse(self.store.clear())
        self.assertTrue(self.store.clear())
        self.assertNotIn("消したい文", (self.dir / "clipboard_sync.json").read_text(encoding="utf-8"))

    def test_waiting_image_cleared_during_retry_does_not_come_back(self):
        item = "0a0b0c0d-0000-4000-8000-000000000001"
        self.worker.push_from_mac(item, png=_png())
        blob = self.worker.blobs.pop(item)
        self.sync.run(TOKEN, URL)
        self.worker.blobs[item] = blob
        self.sync.set_server(URL)
        original = self.sync._receive
        with mock.patch.object(self.sync, "_receive", side_effect=lambda *a: (self.store.clear(), original(*a))[1]):
            self.sync.run(TOKEN, URL)
        self.sync.set_server(URL)
        self.sync.run(TOKEN, URL)
        self.assertEqual(self.store.items(), [])

    def test_recovers_after_history_write_failure(self):
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000001", text="あ")
        with mock.patch.object(self.store, "_write", return_value=False):
            self.sync.run(TOKEN, URL)
            self.store.flush()
        self.assertTrue(self.sync.needs_run(1))
        self.sync.set_server(URL)
        self.sync.run(TOKEN, URL)
        self.assertFalse(self.sync.needs_run(1))
        self.assertEqual(self._store().items()[0]["text"], "あ")

    def test_image_timeout_does_not_block_text(self):
        self._copy_image(_png())
        self._copy_text("後ろの文")
        item = "0a0b0c0d-0000-4000-8000-000000000001"
        self.worker.push_from_mac(item, png=_png("green"))
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000002", text="Mac の文")
        self.worker.timeout = {("PUT", "/clipboard/blob"), ("GET", "/clipboard/blob")}
        self.sync.run(TOKEN, URL)
        self.assertIn("text", [r["kind"] for r in self.worker.rows if r["device"] == "windows"])
        self.assertIn("Mac の文", [e["text"] for e in self.store.items()])
        # 画像の待ち時間の間でも、新しい文字はすぐ送る
        self._copy_text("もう一つ")
        self.sync.run(TOKEN, URL)
        self.assertEqual(self.sync.pending, 1)
        # 通るようになれば画像も両方向に届く
        self.worker.timeout = set()
        self.sync.set_server(URL)
        self.sync.run(TOKEN, URL)
        self.assertEqual((self.sync.pending, self.sync.needs_run(len(self.worker.rows))), (0, False))
        self.assertEqual(sum(bool(e.get("image")) for e in self.store.items()), 2)

    def test_changing_server_does_not_carry_over(self):
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000001", text="A の文")
        self.sync.run(TOKEN, URL)
        self._copy_text("A に送るはずの文")
        self.sync.set_server("https://other.test")
        self.assertEqual(self.sync.pending, 0)
        self.assertTrue(self.sync.needs_run(1))  # 番号も最初から
        self.sync.set_server(None)  # オフにして同じ所へ戻すだけなら、続きから
        self.sync.set_server("https://other.test")
        self._copy_text("B の文")
        self.sync.set_server(None)
        self.sync.set_server("https://other.test")
        self.assertEqual(self.sync.pending, 1)

    def test_image_being_converted_at_quit_is_kept(self):
        mime = QMimeData()
        mime.setImageData(QImage.fromData(_png("blue")))
        self.clipboard.put(mime)
        self.store.flush()  # app.quit と同じ順番
        self.sync.stop()
        self.store.stop()
        self.store.flush()
        self.assertEqual(self._sync(self._store()).pending, 1)

    def test_unreadable_row_is_skipped(self):
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000001", text="古い鍵")
        self.sync.run("another-token", URL)
        self.assertEqual(self.store.items(), [])
        self.assertFalse(self.sync.needs_run(1))

    def test_same_row_twice_keeps_image_file(self):
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000001", png=_png())
        self.sync.run(TOKEN, URL)
        self.sync._cursor = 0
        self.sync.run(TOKEN, URL)
        self.assertTrue(self.store.image_path(self.store.items()[0]).exists())

    def test_off_means_no_traffic_and_no_pending(self):
        self.sync.set_server(None)
        self._copy_text("あ")
        self.sync.run(TOKEN, URL)
        self.assertEqual((self.worker.requests, self.sync.pending), ([], 0))

    def test_recording_off_means_no_traffic(self):
        self.store.stop()
        self.sync.run(TOKEN, URL)
        self.assertEqual(self.worker.requests, [])


class PollTests(_Base):
    def setUp(self):
        super().setUp()
        patcher = mock.patch.object(secrets, "get_api_key", return_value=TOKEN)
        patcher.start()
        self.addCleanup(patcher.stop)

        class Config:
            def get(self, key, default=None):
                return {"history_sync": {"enabled": True, "url": URL}}.get(key, default)

        self.history_sync = HistorySync(Config(), base_dir=self.dir, client=self.client)
        self.history_sync.attach_clipboard(self.sync)

    def test_quiet_poll_is_one_light_request(self):
        self.history_sync._poll()
        self.assertEqual(self.worker.requests, [("GET", "/changes")])

    def test_poll_brings_mac_copy(self):
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000001", text="Mac の文")
        self.history_sync._poll()
        self.assertEqual(self.store.items()[0]["text"], "Mac の文")

    def test_rejected_voice_history_does_not_stop_clipboard(self):
        self.worker.status[("POST", "/history")] = 400
        self.history_sync.enqueue({"id": "v", "text": "長すぎる", "date": "2026-12-22T09:00:00+09:00"})
        self.worker.push_from_mac("0a0b0c0d-0000-4000-8000-000000000001", text="Mac の文")
        self.history_sync._poll()
        self.assertEqual([e["text"] for e in self.store.items()], ["Mac の文"])

    def test_nothing_is_queued_before_token_is_set(self):
        with mock.patch.object(secrets, "get_api_key", return_value=None):
            self.history_sync.apply_config()
            self._copy_text("これから貼るトークン")
        self.history_sync.apply_config()
        self.assertEqual(self.sync.pending, 0)
        self._copy_text("ここからは送る")
        self.assertEqual(self.sync.pending, 1)

    def test_url_stays_out_of_log(self):
        with self.assertNoLogs("httpx", level="INFO"):
            self.history_sync._poll()
            self._copy_image(_png())
            self.history_sync._run_clipboard()
        self.assertEqual(self.sync.pending, 0)

    def test_old_worker_stops_polling(self):
        self.worker.status[("GET", "/changes")] = 404
        self.history_sync._poll()
        self.history_sync._poll()
        self.assertEqual(len(self.worker.requests), 1)
        self.history_sync.apply_config()
        self.history_sync._poll()
        self.assertEqual(len(self.worker.requests), 2)


class PanelTests(_Base):
    def test_labels(self):
        self.assertEqual(display_text({"kind": "clipboard", "text": "a\nb", "device": "mac"}), "[Mac] a b")
        self.assertEqual(display_text({"kind": "voice", "text": "声", "device": "windows"}), "声")
        self.assertEqual(
            display_text({"kind": "clipboard", "text": "", "device": "mac", "image": {"width": 3, "height": 2}}),
            "[Mac] 画像 3×2",
        )

    def test_panel_shows_and_copies_image_and_mac_voice(self):
        self._copy_image(_png())

        class Sync:
            enabled = True

            def merged_items(self, local, limit):
                return local + [{"id": "m", "text": "Mac の声", "date": "2026-12-22T00:00:00Z", "device": "mac"}]

        history = HistoryStore(file_path=self.dir / "history.json")
        panel = SideNotchHistoryPanel(history, clipboard=self.store, history_sync=Sync())
        panel.refresh()
        rows = [panel._list_layout.itemAt(i).widget() for i in range(panel._list_layout.count() - 1)]
        self.assertEqual([r._shown for r in rows], ["画像 40×20", "[Mac] Mac の声"])
        self.assertGreater(rows[0].heightForWidth(320), rows[1].heightForWidth(320) + 70)
        self.assertFalse(rows[0].grab().isNull())
        fake = mock.Mock()
        with mock.patch("src.ui.side_notch.QApplication.clipboard", return_value=fake):
            rows[0].click()
        self.assertEqual(QImage(fake.setMimeData.call_args[0][0].imageData()).width(), 40)
        panel.deleteLater()


if __name__ == "__main__":
    unittest.main()
