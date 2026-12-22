"""
クリップボード履歴モジュール（Mac 版 ClipboardHistoryStore.swift の移植）

Windows 標準のクリップボード履歴（Win+V）とは別に、コピーしたテキストと画像（スクショ等）を新しい順に保持し、
サイドノッチの履歴パネルから再コピーできるようにする。
変更の検出は Qt の QClipboard.dataChanged（OS の変更通知）で行い、Mac のようなポーリングはしない。
保存先は音声入力の履歴（history.json）と同じディレクトリの clipboard_history.json。
画像の本体は大きいので JSON には入れず、clipboard_images/<id>.png に 1 枚ずつ置く。

記録しないもの（Mac の ignoredTypes に当たるもの）:
- 「監視・履歴に残さないで」の印が付いたコピー（パスワード管理アプリ・voicekey 自身の貼り付け）。
  Windows では ExcludeClipboardContentFromMonitorProcessing / CanIncludeInClipboardHistory=0 /
  Clipboard Viewer Ignore の登録形式が印になる（Microsoft の Clipboard Formats の文書に載っている取り決め）。
- 空白だけのテキスト・ファイル。
「ほかの端末へ送らないで」の印（CanUploadToCloudClipboard=0）だけが付いたコピーは、手元に残して Mac へは送らない。
"""

import hashlib
import json
import os
import re
import struct
import threading
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path
from typing import Callable, Dict, Iterable, List, Optional, Tuple

from ..utils.logger import get_logger
from .history import _default_path as _history_default_path

logger = get_logger(__name__)

CLIPBOARD_HISTORY_FILE_NAME = "clipboard_history.json"
# 既定の保持件数（Mac の ClipboardHistoryStore の既定と同じ）
DEFAULT_LIMIT = 200
IMAGES_DIR_NAME = "clipboard_images"
# 残す画像の上限（Mac と同じ。2026-12-22 本人決定: 100 枚・300MB。古い物から消す）
MAX_IMAGES = 100
MAX_IMAGE_BYTES = 300 * 1024 * 1024
# PNG がそのまま入っている形式（あれば変換し直さずに使う）
_PNG_MIMES = ("image/png", 'application/x-qt-windows-mime;value="PNG"')
_PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"

# Qt が Windows の登録形式を見せるときの MIME（application/x-qt-windows-mime;value="形式名"）
_QT_WINDOWS_MIME = re.compile(r'^application/x-qt-windows-mime;value="(.*)"$', re.IGNORECASE)
# 付いていたら記録しない形式（小文字で比較する）
_EXCLUDE_NAMES = {
    "excludeclipboardcontentfrommonitorprocessing",
    "clipboard viewer ignore",
}
# 値が 0 なら記録しない形式（DWORD。1 なら残してよいという意味）
_CAN_INCLUDE_NAME = "canincludeinclipboardhistory"
# 値が 0 なら他の端末へ送らない形式（DWORD。手元の履歴に残すのはよい）
_CAN_UPLOAD_NAME = "canuploadtocloudclipboard"

# 印の形式を Qt の QMimeData に付けるときの MIME（サイドノッチからのコピーで使う）
EXCLUDE_MIME = 'application/x-qt-windows-mime;value="ExcludeClipboardContentFromMonitorProcessing"'
CAN_INCLUDE_MIME = 'application/x-qt-windows-mime;value="CanIncludeInClipboardHistory"'


def _format_name(fmt: str) -> str:
    """Qt の MIME 表記なら中の形式名を、そうでなければそのままを返す。"""
    match = _QT_WINDOWS_MIME.match(fmt or "")
    return match.group(1) if match else (fmt or "")


def _normalize_newlines(text: str) -> str:
    """改行を LF に揃える（pyperclip が読む CF_UNICODETEXT は CRLF、Qt の text() は LF で返すため）。"""
    return (text or "").replace("\r\n", "\n")


def is_excluded(
    formats: Iterable[str],
    read_data: Optional[Callable[[str], Optional[bytes]]] = None,
) -> bool:
    """このコピーを記録しないかを決める（純関数・テスト対象）。

    Args:
        formats: クリップボードにある形式（Qt の MIME 表記 or 登録形式名）
        read_data: 形式（formats の要素そのまま）の中身を読む関数。
            CanIncludeInClipboardHistory の値を見るのに使う

    Returns:
        記録しないなら True
    """
    for fmt in formats:
        name = _format_name(fmt).lower()
        if name in _EXCLUDE_NAMES:
            return True
        if name == _CAN_INCLUDE_NAME and _is_denied(fmt, read_data):
            return True
    return False


def is_share_blocked(
    formats: Iterable[str],
    read_data: Optional[Callable[[str], Optional[bytes]]] = None,
) -> bool:
    """「ほかの端末へ送らないで」の印が付いているか（引数は is_excluded と同じ）。"""
    return any(_format_name(fmt).lower() == _CAN_UPLOAD_NAME and _is_denied(fmt, read_data) for fmt in formats)


def _is_denied(fmt: str, read_data: Optional[Callable[[str], Optional[bytes]]]) -> bool:
    """値で可否を表す形式（DWORD）が「だめ」になっているか。

    値が読めないときも「だめ」とみなす（パスワードを残す・送る方が害が大きい）。
    """
    data = None
    if read_data is not None:
        try:
            data = read_data(fmt)
        except Exception:
            data = None
    return not data or len(data) < 4 or struct.unpack("<I", bytes(data[:4]))[0] == 0


def _same_content(a: Dict[str, object], b: Dict[str, object]) -> bool:
    """同じ中身か（同じ物を何行も並べないための判定。Mac の hasSameContent と同じ）。"""
    image_a, image_b = a.get("image"), b.get("image")
    if image_a or image_b:
        return bool(image_a and image_b) and image_a["hash"] == image_b["hash"]
    return a.get("text") == b.get("text")


def _date_key(entry: Dict[str, object]) -> float:
    """日時の比較用の値（読めない日時は最も古い扱い）。"""
    try:
        return datetime.fromisoformat(str(entry.get("date", ""))).astimezone().timestamp()
    except (OSError, OverflowError, TypeError, ValueError):
        return float("-inf")


class ClipboardHistoryStore:
    """
    クリップボード履歴のストア（スレッドセーフ）。

    記録は UI スレッド（dataChanged）から、items() / clear() も UI スレッドから呼ばれるが、
    設定の再読み込みが別スレッドから limit を変えるのでロックで保護する。

    Attributes:
        _items: 履歴エントリのリスト（新しい順）。各要素は
            {"id": uuid4 hex, "text": str, "date": ISO 8601 str, "app_id": str|None, "app_name": str|None}
            画像の行は text が空で "image": {"file", "width", "height", "bytes", "hash"} を持つ。
            同期で届いた行は "device": "mac" を持つ（この PC でコピーした行には無い）
        share_sender: コピーされた時に「その 1 件を同期の送信待ちへ積む関数」を返す関数（共有していなければ None を返す）
        on_clear: 全消去するときに呼ぶ関数（消した物を後から送らない。送信待ちを消せたら True）
        on_change: この PC でのコピーで一覧が変わったときに呼ぶ関数（画像は変換後に裏のスレッドから呼ばれる）
    """

    def __init__(
        self,
        file_path: Optional[Path] = None,
        limit: int = DEFAULT_LIMIT,
        app_provider: Optional[Callable[[], Tuple[Optional[str], Optional[str]]]] = None,
    ) -> None:
        """
        ストアを初期化し、保存済みの履歴を読み込む（記録は start() まで始めない）。

        Args:
            file_path: 保存先（テスト用。省略時は history.json と同じディレクトリ）
            limit: 保持する最大件数
            app_provider: 前面アプリの (実行ファイル名, 表示名) を返す関数（コピー元の近似）
        """
        self._path = Path(file_path) if file_path else _history_default_path().parent / CLIPBOARD_HISTORY_FILE_NAME
        self._lock = threading.Lock()
        self._limit = max(0, int(limit))
        self._app_provider = app_provider
        self._clipboard = None
        self.share_sender: Optional[Callable[[], Optional[Callable[[dict], None]]]] = None
        self.on_clear: Optional[Callable[[], bool]] = None
        self.on_change: Optional[Callable[[], None]] = None
        self._images_dir = self._path.with_name(IMAGES_DIR_NAME)
        # 画像の変換と書き出しは UI スレッドで行わない（4K のスクショで画面が止まる）。最初の画像で作る
        self._image_worker: Optional[ThreadPoolExecutor] = None
        # 消去のたびに進める。変換中に消去されたら、出来上がった画像を履歴へ入れない
        self._clear_generation = 0
        # 壊れたファイルを退避できなかった（＝元ファイルが残っている）ので保存しない
        self._save_blocked = False
        # voicekey 自身が書く本文（書いた順）。次に来る変更がこの本文なら 1 回だけ記録しない
        self._self_writes: List[str] = []
        # _self_writes 専用のロック。貼り付けの直前に取るので、履歴の整理・保存で使う _lock と分けて待たせない
        self._self_lock = threading.Lock()
        # 保存は専用スレッドで行う（コピーの通知は UI スレッドに届くので、そこで大きな JSON を書くと画面が止まる）。
        # _pending は書くべき最新の一覧（無ければ None）。_write_lock は書き込みの順番を守る（消去の後に古い一覧を書き戻さない）
        self._pending: Optional[List[Dict[str, object]]] = None
        self._write_lock = threading.Lock()
        self._writer: Optional[threading.Thread] = None
        # 最後の書き込みが成功したか（同期が「保存できたので受信済みにしてよいか」を見る）
        self._last_write_ok = True
        # 履歴から外れた画像（一覧を保存した後に、専用スレッドで消す）
        self._garbage: List[Path] = []
        self._readable = True
        self._items: List[Dict[str, object]] = self._load()
        self._trim_locked()
        # 履歴ファイルが読めなかったときは消さない（退避した履歴から戻せるように画像は残す）
        if self._readable:
            self._remove_orphan_images()

    # ---- 件数 ----
    @property
    def limit(self) -> int:
        return self._limit

    @limit.setter
    def limit(self, value: int) -> None:
        """件数を変える。下げたら超過分を古い方から捨てて即保存する（Mac と同じ）。"""
        value = max(0, int(value))
        with self._lock:
            if value == self._limit:
                return
            self._limit = value
            if self._trim_locked():
                self._save()

    @property
    def path(self) -> Path:
        """履歴ファイルの場所（同期の状態ファイルを隣に置くため）。"""
        return self._path

    # ---- 記録の開始・停止 ----
    @property
    def is_running(self) -> bool:
        """記録中か（サイドノッチの空状態の文言が見る）。"""
        return self._clipboard is not None

    def start(self, clipboard=None) -> None:
        """記録を始める（UI スレッドから呼ぶ）。dataChanged は接続後の変更だけ届くので、今の中身は記録しない。

        Args:
            clipboard: 監視する QClipboard（テスト用。省略時は QGuiApplication.clipboard()）
        """
        if self._clipboard is not None:
            return
        if clipboard is None:
            from PySide6.QtGui import QGuiApplication

            clipboard = QGuiApplication.clipboard()
        if clipboard is None:
            return
        # 止めている間に知らされた自分の書き込みは、変更通知が届かないまま残っているので捨てる
        with self._self_lock:
            self._self_writes.clear()
        clipboard.dataChanged.connect(self._on_data_changed)
        self._clipboard = clipboard

    def stop(self) -> None:
        """記録を止める（既存の履歴は消さない）。"""
        clipboard, self._clipboard = self._clipboard, None
        if clipboard is None:
            return
        try:
            clipboard.dataChanged.disconnect(self._on_data_changed)
        except (RuntimeError, TypeError):
            pass

    def ignore_next_change(self, text: str) -> None:
        """voicekey 自身がこの本文をクリップボードへ書くことを知らせる（貼り付けの一時書き込み・原本の復元）。

        時間のしきい値ではなく本文の一致で見る。除外の印は pyperclip へのフォールバックや
        文字列だけの復元では付かないので、印だけに頼ると自分の書き込みが履歴に入る。

        Args:
            text: 書く本文
        """
        if not text or self._clipboard is None:
            return
        with self._self_lock:
            self._self_writes.append(_normalize_newlines(text))

    def _consume_self_write(self, text: str) -> bool:
        """変更が自分の書き込みなら印を 1 回分使って True を返す。

        一致しなければ残っている印は全部捨てる（書けずに終わった分が残り続けて、後で利用者が
        同じ本文をコピーしたときに取りこぼさないように）。
        """
        normalized = _normalize_newlines(text)
        with self._self_lock:
            if normalized in self._self_writes:
                # 届かなかった古い変更の分も含めて、一致したところまで使い切る
                del self._self_writes[: self._self_writes.index(normalized) + 1]
                return True
            self._self_writes.clear()
            return False

    def _on_data_changed(self) -> None:
        """クリップボードが変わったら中身を見て記録する。"""
        clipboard = self._clipboard
        if clipboard is None:
            return
        try:
            mime = clipboard.mimeData()
            if mime is None:
                return
            formats = list(mime.formats())
            text = mime.text() if mime.hasText() else ""
            # 文字があれば文字を優先する（表計算ソフト等は同じコピーに文字と画像の両方を入れるため）
            if not text.strip():
                if mime.hasImage():
                    self._on_image(mime, formats)
                return
            # 印の判定より先に見る（印付きの自分の書き込みでも、知らせた分はここで使い切る）
            if self._consume_self_write(text):
                return
            # 印付き（パスワード等）なら前面アプリも調べない（無駄な Win32 呼び出しを省く）
            def read(fmt: str) -> bytes:
                return bytes(mime.data(fmt))

            if is_excluded(formats, read):
                return
            app_id, app_name = self._source_app()
            self.record(text, app_id=app_id, app_name=app_name, share=not is_share_blocked(formats, read))
        except Exception as e:
            # 本文はログに出さない（エラーの種類だけ）
            logger.warning(f"クリップボード履歴の記録に失敗: {type(e).__name__}")

    def _source_app(self) -> Tuple[Optional[str], Optional[str]]:
        """コピー元（＝いまの前面アプリ）。取れなければ (None, None)。"""
        if self._app_provider is None:
            return (None, None)
        try:
            return self._app_provider()
        except Exception:
            return (None, None)

    # ---- 画像 ----
    def _on_image(self, mime, formats: List[str]) -> None:
        """コピーされた画像を読み取り、変換と書き出しを裏へ渡す（UI スレッド）。"""
        # 本文の一致で待っている自分の書き込みは、もう届かないので捨てる（_consume_self_write と同じ考え）
        with self._self_lock:
            self._self_writes.clear()
        generation = self.clear_generation

        def read(fmt: str) -> bytes:
            return bytes(mime.data(fmt))

        if is_excluded(formats, read):
            return
        # 送ってよいかはコピーした時点で決める（変換の間に共有がオンになっても、オフの間のコピーは送らない）
        send = None if is_share_blocked(formats, read) else self._ask_sender()
        png: Optional[bytes] = None
        for fmt in _PNG_MIMES:
            if fmt in formats:
                data = bytes(mime.data(fmt))
                if data.startswith(_PNG_SIGNATURE):
                    png = data
                    break
        image = None
        if png is None:
            from PySide6.QtGui import QImage

            image = QImage(mime.imageData())
            if image.isNull():
                return
        app_id, app_name = self._source_app()
        entry = self._new_entry("", app_id, app_name)
        if self._image_worker is None:
            self._image_worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="clipboard-image")
        self._image_worker.submit(self._record_image, entry, png, image, generation, send)

    def _record_image(
        self, entry: Dict[str, object], png: Optional[bytes], image, generation: int, send: Optional[Callable[[dict], None]]
    ) -> None:
        """画像を PNG にして書き出し、履歴へ入れる（裏のスレッド）。"""
        try:
            if png is None:
                png = _encode_png(image)
            # 1 枚で上限を超える画像は入れない（入れても残せない）
            info = self.store_image(png, str(entry["id"])) if png and len(png) <= MAX_IMAGE_BYTES else None
            if info is None:
                return
            entry["image"] = info
            with self._lock:
                # 変換の間に消去された・記録が止まった・もう先頭に同じ画像があるなら、書いたファイルを片付けて終わる
                if generation != self._clear_generation or not self.is_running or (self._items and _same_content(self._items[0], entry)):
                    self._delete_images([entry])
                    return
                self._insert_locked(entry)
                self._save()
            self._notify_add(entry, send)
        except Exception as e:
            logger.warning(f"クリップボードの画像の記録に失敗: {type(e).__name__}")

    def store_image(self, png: bytes, item_id: str) -> Optional[Dict[str, object]]:
        """PNG を画像の置き場所へ書き、情報を返す（PNG として読めない・書けないなら None）。"""
        if len(png) < 24 or not png.startswith(_PNG_SIGNATURE):
            return None
        # 大きさは PNG の先頭（IHDR）に決まった位置で入っている
        width, height = struct.unpack(">II", png[16:24])
        try:
            # 同期で届いた id をファイル名に使うので、UUID の形の物だけを通す
            file = f"{uuid.UUID(item_id).hex}.png"
            self._images_dir.mkdir(parents=True, exist_ok=True)
            target = self._images_dir / file
            tmp = target.with_name(file + ".tmp")
            tmp.write_bytes(png)
            tmp.replace(target)
        except (OSError, ValueError) as e:
            logger.error(f"クリップボードの画像の保存に失敗: {type(e).__name__}")
            return None
        return {
            "file": file,
            "width": width,
            "height": height,
            "bytes": len(png),
            "hash": hashlib.sha256(png).hexdigest(),
        }

    def image_path(self, entry: Dict[str, object]) -> Optional[Path]:
        """画像の本体の場所（文字の行なら None）。"""
        image = entry.get("image")
        return self._images_dir / str(image["file"]) if image else None

    def _delete_images(self, entries: Iterable[Dict[str, object]]) -> None:
        """履歴から外れた画像の本体を消すよう専用スレッドへ頼む（_lock 保持中に呼ぶこと）。

        ここで消すと、ウイルス対策ソフト等で遅いときに _lock を待つ側（UI スレッド）まで止まる。
        """
        if self._save_blocked:
            return
        paths = [path for path in map(self.image_path, entries) if path is not None]
        if paths:
            self._garbage.extend(paths)
            self._start_writer()

    def _remove_images(self, paths: List[Path]) -> None:
        """画像を消す（使用中で消せなかった分は次の起動時に片付く）。"""
        with self._lock:
            used = {(e.get("image") or {}).get("file") for e in self._items}
        for path in paths:
            if path.name in used:
                continue
            try:
                path.unlink(missing_ok=True)
            except OSError:
                pass

    def _remove_orphan_images(self) -> None:
        """履歴のどの行も使っていない画像を消す（起動時に 1 回）。"""
        used = {e["image"]["file"] for e in self._items if e.get("image")}
        try:
            files = [f for f in self._images_dir.iterdir() if f.name not in used]
        except OSError:
            return
        for file in files:
            try:
                file.unlink()
            except OSError:
                pass

    # ---- 記録 ----
    @staticmethod
    def _new_entry(text: str, app_id: Optional[str], app_name: Optional[str]) -> Dict[str, object]:
        return {
            "id": uuid.uuid4().hex,
            "text": text,
            # 画像は変換が終わってから入るので、同じ秒のコピーの順番が入れ替わらないようミリ秒まで残す
            "date": datetime.now().astimezone().isoformat(timespec="milliseconds"),
            "app_id": app_id,
            "app_name": app_name,
        }

    def _ask_sender(self) -> Optional[Callable[[dict], None]]:
        """いまのコピーを他の端末へ送る関数（共有していなければ None）。"""
        return self.share_sender() if self.share_sender is not None else None

    def _notify_add(self, entry: Dict[str, object], send: Optional[Callable[[dict], None]]) -> None:
        """記録したことを知らせる（send が None なら同期へは渡さない）。"""
        if send is not None:
            send(dict(entry))
        if self.on_change is not None:
            self.on_change()

    def _insert_locked(self, entry: Dict[str, object]) -> None:
        """同じ中身の古い行を消して、日時の新しい順の位置へ入れる（_lock 保持中に呼ぶこと）。"""
        duplicates = [e for e in self._items if _same_content(e, entry)]
        self._items = [e for e in self._items if not _same_content(e, entry)]
        when = _date_key(entry)
        index = next((i for i, e in enumerate(self._items) if _date_key(e) <= when), len(self._items))
        self._items.insert(index, entry)
        keep = (entry.get("image") or {}).get("file")
        self._delete_images(e for e in duplicates if e.get("image") and e["image"]["file"] != keep)
        self._trim_locked()

    def _trim_locked(self) -> bool:
        """件数・画像の枚数と容量の上限を超えた分を古い方から捨てる（_lock 保持中に呼ぶこと）。捨てたら True。"""
        images = size = 0
        kept: List[Dict[str, object]] = []
        dropped: List[Dict[str, object]] = []
        for entry in self._items:
            image = entry.get("image")
            # 残すと決めた画像だけを数える（捨てる 1 枚の大きさで、残せる画像まで巻き添えにしない）
            over = bool(image) and (images >= MAX_IMAGES or size + image["bytes"] > MAX_IMAGE_BYTES)
            if over or len(kept) >= self._limit:
                dropped.append(entry)
                continue
            kept.append(entry)
            if image:
                images += 1
                size += image["bytes"]
        if not dropped:
            return False
        self._items = kept
        self._delete_images(dropped)
        return True

    @property
    def clear_generation(self) -> int:
        """消去のたびに 2 増える番号（受信を始めた後に消去されたかを見る）。奇数の間は消去の途中。"""
        return self._clear_generation

    def merge_remote(self, entry: Dict[str, object], generation: Optional[int] = None) -> bool:
        """他の端末のコピー（同期で届いた分）を日時の位置へ入れる。画像は store_image 済みで渡す。

        Args:
            entry: 届いた 1 件
            generation: 受信を始めたときの clear_generation。その後に消去されていたら入れない

        Returns:
            履歴が変わったら True
        """
        with self._lock:
            if generation is not None and generation != self._clear_generation:
                self._delete_images([entry])
                return False
            # 手元に同じ中身のもっと新しいコピーがあるなら、並びを変えない
            if any(_same_content(e, entry) and _date_key(e) >= _date_key(entry) for e in self._items):
                file = (entry.get("image") or {}).get("file")
                # 同じ行がもう一度届いたときは、手元の行がそのファイルを使っているので消さない
                if not any((e.get("image") or {}).get("file") == file for e in self._items):
                    self._delete_images([entry])
                return False
            self._insert_locked(entry)
            self._save()
        return True

    def record(
        self,
        text: str,
        formats: Iterable[str] = (),
        read_data: Optional[Callable[[str], Optional[bytes]]] = None,
        app_id: Optional[str] = None,
        app_name: Optional[str] = None,
        share: bool = True,
    ) -> bool:
        """
        コピーされたテキスト 1 件を記録する（実際の OS クリップボードには触れない）。

        Args:
            text: コピーされたテキスト
            formats: クリップボードにあった形式（印の判定に使う）
            read_data: 形式の中身を読む関数（CanIncludeInClipboardHistory の値を見る）
            app_id: コピー元アプリの識別子（実行ファイル名）
            app_name: コピー元アプリの表示名
            share: 他の端末へ送ってよいか

        Returns:
            記録したら True
        """
        if not text or not text.strip():
            return False
        if is_excluded(formats, read_data):
            return False
        send = self._ask_sender() if share and not is_share_blocked(formats, read_data) else None
        with self._lock:
            # 先頭と同じなら何もしない（貼り付け後に元の中身を書き戻したときに先頭が繰り上がらないように）
            entry = self._new_entry(text, app_id, app_name)
            if self._items and _same_content(self._items[0], entry):
                return False
            self._insert_locked(entry)
            self._save()
        self._notify_add(entry, send)
        return True

    def items(self) -> List[Dict[str, object]]:
        """履歴のコピーを取得する（新しい順）。"""
        with self._lock:
            return [dict(entry) for entry in self._items]

    def clear(self) -> bool:
        """全件消去して保存する。保存できたときだけメモリ上も消す（画面だけ消えて再起動で復活しないように）。

        結果を画面に出すので、ここだけはその場で書く（保存待ちの一覧は書かずに捨てる）。

        Returns:
            消去できたら True
        """
        with self._lock:
            self._clear_generation += 1  # 消去の途中（この間に始まった受信も、消す前の物として扱う）
        try:
            # 送信待ちのファイルを先に消す。残ったまま「消した」と言うと、次の起動で送られてしまう
            if self.on_clear is not None and not self.on_clear():
                return False
            with self._write_lock:
                with self._lock:
                    if not self._write([]):
                        return False
                    removed, self._items = self._items, []
                    self._pending = None
                    self._last_write_ok = True
                    self._clear_generation += 1
                    self._delete_images(removed)
            return True
        finally:
            with self._lock:
                self._clear_generation += self._clear_generation % 2  # 失敗して抜けたときも偶数へ戻す

    def flush(self) -> None:
        """保存待ちの一覧があれば、その場で書く（終了時とテスト用）。"""
        if self._image_worker is not None and threading.current_thread() is not self._writer:
            # 変換中の画像があれば履歴に入るのを待つ（1 枚なので長くは掛からない）
            self._image_worker.shutdown(wait=True)
            self._image_worker = None
        self.save_now()

    def save_now(self) -> bool:
        """保存待ちの一覧があればその場で書き、外れた画像を消す（UI スレッドからは呼ばない）。

        Returns:
            いまの一覧がファイルに入っていれば True
        """
        with self._write_lock:
            with self._lock:
                snapshot, self._pending = self._pending, None
                if snapshot is None and not self._last_write_ok:
                    snapshot = list(self._items)  # 前に書けなかった分。新しい変更が無くても書き直す
                # この一覧で要らなくなった画像だけを消す（書いている間に頼まれた分は、次の一覧が書けてから）
                garbage, self._garbage = self._garbage, []
            if snapshot is not None:
                self._last_write_ok = self._write(snapshot)
            ok = self._last_write_ok
            if ok:
                self._remove_images(garbage)
            else:
                # 書けていないのに画像を消すと、前の履歴ファイルから戻したときに本体が無い
                with self._lock:
                    self._garbage = garbage + self._garbage
        return ok

    # ---- 保存 ----
    def _load(self) -> List[Dict[str, object]]:
        """保存済みの履歴を読み込む。壊れていれば退避して空で開始する（history.py と同じ方針）。"""
        try:
            if self._path.exists():
                data = json.loads(self._path.read_text(encoding="utf-8"))
                if not isinstance(data, list):
                    raise ValueError("クリップボード履歴ファイルの中身が一覧の形になっていません")
                return [entry for entry in map(self._load_entry, data) if entry is not None]
        except Exception as e:
            logger.warning(f"クリップボード履歴の読み込みに失敗（退避して空で開始します）: {e}")
            self._readable = False
            # 空のまま保存すると元の履歴を上書きして消すので退避する。退避できなければ保存しない
            if not _quarantine(self._path):
                self._save_blocked = True
        return []

    def _load_entry(self, e: object) -> Optional[Dict[str, object]]:
        """保存されていた 1 行を読む（中身の無い行・本体が消えた画像の行は None）。"""
        if not isinstance(e, dict):
            return None
        entry: Dict[str, object] = {
            "id": str(e.get("id") or uuid.uuid4().hex),
            "text": str(e.get("text", "")),
            "date": str(e.get("date", "")),
            "app_id": e.get("app_id") or None,
            "app_name": e.get("app_name") or None,
        }
        if e.get("device"):
            entry["device"] = str(e["device"])
        image = e.get("image")
        if isinstance(image, dict):
            try:
                entry["image"] = {
                    "file": Path(str(image["file"])).name,
                    "width": int(image["width"]),
                    "height": int(image["height"]),
                    "bytes": int(image["bytes"]),
                    "hash": str(image["hash"]),
                }
            except (KeyError, TypeError, ValueError):
                return None
            return entry if self.image_path(entry).exists() else None
        return entry if str(entry["text"]).strip() else None

    def _save(self) -> None:
        """今の一覧の保存を専用スレッドへ頼む（_lock 保持中に呼ぶこと。ここでは書かない）。"""
        # 各行の dict は差し替えるだけで中身を書き換えないので、一覧の浅い写しで足りる
        self._pending = list(self._items)
        self._start_writer()

    def _start_writer(self) -> None:
        """専用スレッドが無ければ作る（_lock 保持中に呼ぶこと）。"""
        if self._writer is None:
            self._writer = threading.Thread(
                target=self._writer_loop, name="clipboard-history-writer", daemon=True
            )
            self._writer.start()

    def _writer_loop(self) -> None:
        """保存待ちが無くなるまで書いて終わる（続けて来た依頼は最新の一覧 1 回にまとめる）。

        常駐させずに毎回終わるのは、終了時やテストの後片付けで書きかけのスレッドが残らないようにするため。
        """
        while True:
            self.save_now()
            with self._lock:
                # 終わる判断と _save の「スレッドが無ければ作る」を同じロックで見る（依頼の取りこぼし防止）
                if self._pending is None and (not self._garbage or not self._last_write_ok):
                    self._writer = None
                    return

    def _write(self, items: List[Dict[str, object]]) -> bool:
        """一覧をファイルに書く（_write_lock 保持中に呼ぶこと）。書けたら True。"""
        if self._save_blocked:
            return False
        try:
            # 書き込み途中のクラッシュでファイルが壊れないよう一時ファイル経由で置換
            tmp = self._path.with_name(self._path.name + ".tmp")
            tmp.write_text(
                json.dumps(items, ensure_ascii=False, indent=2),
                encoding="utf-8",
            )
            tmp.replace(self._path)
            return True
        except Exception as e:
            # 本文はログに出さない（エラーの種類だけ）
            logger.error(f"クリップボード履歴の保存に失敗: {type(e).__name__}")
            return False


def _encode_png(image) -> Optional[bytes]:
    """QImage を PNG にする（QImage は UI スレッドの外でも使える）。"""
    from PySide6.QtCore import QBuffer, QIODevice

    buffer = QBuffer()
    buffer.open(QIODevice.OpenModeFlag.WriteOnly)
    return bytes(buffer.data()) if image.save(buffer, "PNG") else None


def _quarantine(path: Path) -> bool:
    """読めなかった履歴ファイルを同じフォルダの `<名前>.corrupt-<日時>` へ移して残す。

    空で始めたまま保存すると元の履歴を上書きして消してしまうので、先に退避する
    （Mac 版 CorruptFileQuarantine と同じ名前の付け方）。

    Args:
        path: 壊れていたファイル

    Returns:
        移せたら True。移せなかったら False（呼び出し側は保存しないことで元ファイルを守る）
    """
    base = f"{path.name}.corrupt-{datetime.now().strftime('%Y%m%d-%H%M%S')}"
    destination = path.with_name(base)
    # 同じ秒に 2 回壊れても前の退避を潰さない
    suffix = 2
    while destination.exists():
        destination = path.with_name(f"{base}-{suffix}")
        suffix += 1
    try:
        os.replace(str(path), str(destination))
    except OSError as e:
        logger.warning(f"読めないクリップボード履歴ファイルを退避できませんでした: {type(e).__name__}")
        return False
    logger.warning(f"読めないクリップボード履歴ファイルを退避: {destination.name}")
    return True
