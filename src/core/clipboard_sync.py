"""
クリップボード履歴の Mac ⇄ Windows 同期（Mac 版 ClipboardSync.swift と対）

HistorySync に相乗りする: 設定・トークン・「増えたか」の確認・常駐スレッドは HistorySync が持ち、
ここは送信待ちの送り出しと、届いた分の取り込みだけを行う（run() は HistorySync のスレッドから呼ばれる）。

中身は端末の中で暗号化してから送る（clipboard_crypto）。ログには件数だけを出す。
"""

import base64
import json
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, Dict, List, Optional

import httpx

from ..utils.logger import get_logger
from .clipboard_crypto import PART_BLOB, PART_META, ClipboardCrypto
from .clipboard_history import ClipboardHistoryStore

logger = get_logger(__name__)

STATE_FILE_NAME = "clipboard_sync.json"

# Worker の MAX_CLIP_PAYLOAD_LEN と同じ。これを超える巨大な文字は同期しない（手元の履歴には残る）
_MAX_PAYLOAD_LEN = 700_000
# Worker の MAX_BLOB_BYTES より手前。これを超える画像は同期しない（手元の履歴には残る）
_MAX_IMAGE_BYTES = 20 * 1024 * 1024
_PAGE_SIZE = 20
# 本体が取れない画像をあきらめるまでの回数（間隔は 10 秒から倍々なので約 15 分）。
# 置いた直後の本体は、別の拠点から 1 分ほど見えないことがある（Cloudflare KV の仕様）
_MAX_BLOB_TRIES = 8
_BACKOFF_INITIAL_SEC = 10.0
_BACKOFF_MAX_SEC = 300.0
# 画像の送受信は数 MB あるので、履歴の通信（10 秒）より長く待つ
_TIMEOUT = httpx.Timeout(60.0, connect=5.0)


class _SyncError(Exception):
    """後でやり直す失敗（サーバーの都合）。"""


def _reason(e: Exception) -> str:
    """失敗の理由。httpx の例外文には URL やヘッダーの値が入りうるので使わない。"""
    return str(e) if isinstance(e, _SyncError) else "ネットワークエラー"


class _Superseded(Exception):
    """途中で共有・記録がオフになった、接続先が変わった、終了する。失敗ではないので静かにやめる。"""


class _Backoff:
    """失敗のたびに待ち時間を 10 秒→300 秒と倍にする。"""

    def __init__(self) -> None:
        self.reset()

    @property
    def ready(self) -> bool:
        return time.monotonic() >= self._until

    def reset(self) -> None:
        self._delay = self._until = 0.0

    def fail(self) -> None:
        self._delay = min(_BACKOFF_MAX_SEC, self._delay * 2 or _BACKOFF_INITIAL_SEC)
        self._until = time.monotonic() + self._delay


def _wire_date(value: str) -> str:
    """手元の日時（端末の時刻帯・秒まで）を、Mac が読める UTC の形にする。"""
    try:
        parsed = datetime.fromisoformat(str(value))
    except (TypeError, ValueError):
        parsed = datetime.now()
    return parsed.astimezone(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


class ClipboardSync:
    """クリップボード履歴の送信待ちと受信位置を持ち、1 周ぶんの送受信を行う。"""

    DEVICE = "windows"

    def __init__(
        self,
        store: ClipboardHistoryStore,
        client: Optional[httpx.Client] = None,
        on_changed: Optional[Callable[[], None]] = None,
        wake: Optional[Callable[[], None]] = None,
    ) -> None:
        """
        Args:
            store: 送る元・届いた分を入れる先の履歴
            client: 差し替え用の httpx.Client（テスト用）
            on_changed: 届いた分で履歴が変わったときに呼ぶ（UI の再描画用。同期スレッドから呼ばれる）
            wake: 送信待ちが増えたことを常駐スレッドへ知らせる関数
        """
        self._store = store
        self._client = client
        self._on_changed = on_changed
        self._wake = wake
        self._path = store.path.with_name(STATE_FILE_NAME)
        # 下の状態を守る。ファイルの読み書きや通信の間は持たない（コピーの通知＝UI スレッドを待たせない）
        self._lock = threading.Lock()
        self._write_lock = threading.Lock()
        self._dirty = False
        # どのサーバーの番号・送信待ちか
        self._server = ""
        self._cursor = 0
        # 中身を見た一番新しい番号。消去したら、ここまでは受信済みにする（取り直すと、消した物が戻ってくる）
        self._seen = 0
        self._outbox: List[dict] = []
        # 本体がまだ取れていない画像の行。受信位置は先へ進め、ここだけ後で取り直す（後ろの文字を待たせない）
        self._waiting: List[dict] = []
        self._load()
        self._tries: Dict[str, int] = {}
        # 送れないだけで受信まで止めない（逆も）・画像が通らないだけで文字を止めないように、待ち時間を分ける
        self._send_backoff = _Backoff()
        self._image_backoff = _Backoff()
        self._fetch_backoff = _Backoff()
        self._waiting_backoff = _Backoff()
        self.last_error: Optional[str] = None
        # 送り先（HistorySync が設定を読むたびに更新する）。None の間のコピーは送信待ちに積まない
        self._url: Optional[str] = None
        self._stopped = False
        # 設定が変わるたびに進める。古い接続先への送受信を途中でやめるため
        self._epoch = 0
        # 送り先が変わる・履歴が消去されるたびに進める。それより前のコピーや受信を、後から入れないため
        self._session = 0
    # ---- 入口（呼び出し元を待たせない） ----

    @property
    def pending(self) -> int:
        """送信待ちの件数。"""
        with self._lock:
            return len(self._outbox)

    def sender(self) -> Optional[Callable[[dict], None]]:
        """いまコピーされた 1 件を送信待ちへ積む関数（共有していなければ None）。

        コピーした瞬間に受け取っておき、画像の変換が終わってから呼ぶ。その間にオフにした・
        送り先を変えた・消去したなら、積まずに捨てる。
        """
        with self._lock:
            if self._url is None or self._stopped:
                return None
            session = self._session

        def send(entry: dict) -> None:
            with self._lock:
                if session != self._session or self._stopped:
                    return
                self._outbox.append(dict(entry))
                self._dirty = True
            if self._wake is not None:
                self._wake()

        return send

    def discard_pending(self) -> bool:
        """履歴を全消去するときに、消した物を後から送らない（送っている途中なら次の 1 件から止まる）。

        Returns:
            送信待ちのファイルからも消せたら True（消せないと、次の起動で送られてしまう）
        """
        with self._lock:
            self._outbox = []
            self._waiting = []
            self._cursor = max(self._cursor, self._seen)
            self._session += 1
            self._dirty = True
        return self.save()

    def set_server(self, url: Optional[str]) -> None:
        """送り先を決める（None なら共有しない）。失敗の待ち時間も解除する。"""
        with self._lock:
            self._epoch += 1
            if url != self._url:
                self._url = url
                self._session += 1
            if url is not None and url != self._server:
                if self._server:
                    # 別のサーバーへは、前のサーバー宛ての分を送らない。番号も別の数え方なので最初から
                    self._cursor, self._outbox, self._waiting = 0, [], []
                self._seen = 0
                self._server = url
                self._dirty = True
        for backoff in (self._send_backoff, self._image_backoff, self._fetch_backoff, self._waiting_backoff):
            backoff.reset()
        self.last_error = None

    def stop(self) -> None:
        """終了する。途中の通信の続きはせず、送信待ちだけをファイルに残す。"""
        self._stopped = True
        self.save()

    def needs_run(self, latest: int) -> bool:
        """サーバーの最新の番号に対して、送る物・受け取る物があるか。"""
        with self._lock:
            return latest > self._cursor or bool(self._outbox) or bool(self._waiting)

    # ---- 1 周 ----

    def run(self, token: str, url: str) -> None:
        """送信待ちを送り、届いた分を取り込む。失敗したら間を空けて次の周でやり直す。"""
        epoch = self._epoch

        def check() -> None:
            # 通信のたびに見る。オフにした・消した後まで、溜まっていた残りを送り続けないため
            if self._stopped or url != self._url or not self._store.is_running or epoch != self._epoch:
                raise _Superseded

        crypto = ClipboardCrypto(token)
        headers = {"Authorization": f"Bearer {token}"}
        sent = received = 0
        errors: List[str] = []
        try:
            check()
            if self._send_backoff.ready:
                sent, error = self._attempt(
                    self._send_backoff, lambda: self._flush(url, headers, crypto, check, errors))
                errors.append(error)
            if self._fetch_backoff.ready:
                received, error = self._attempt(self._fetch_backoff, lambda: self._fetch(url, headers, crypto, check))
                errors.append(error)
            if self._waiting_backoff.ready:
                received += self._retry_waiting(url, headers, crypto, check)
        except _Superseded:
            return
        finally:
            self.save()
        failed = next(filter(None, errors), None)
        if failed:
            logger.warning(f"クリップボード同期に失敗: {failed}")
            self.last_error = f"クリップボードの同期: {failed}"
        elif self._send_backoff.ready and self._image_backoff.ready and self._fetch_backoff.ready:
            self.last_error = None
        if sent or received:
            logger.info(f"クリップボード同期完了 (送信 {sent} 件, 受信 {received} 件)")

    @staticmethod
    def _attempt(backoff: _Backoff, work: Callable[[], int]) -> tuple:
        """work を行い (件数, 失敗の理由) を返す。失敗したら次まで間を空ける。"""
        try:
            count = work()
        except (_SyncError, httpx.HTTPError) as e:
            backoff.fail()
            return 0, _reason(e)
        backoff.reset()
        return count, ""

    # ---- 送信 ----

    def _flush(
        self, url: str, headers: dict, crypto: ClipboardCrypto, check: Callable[[], None], errors: List[str]
    ) -> int:
        sent = 0
        while True:
            with self._lock:
                # 文字を先に送る（並びは相手がコピー時刻で決めるので、送る順番は変えてよい）
                ready = [e for e in self._outbox if not e.get("image") or self._image_backoff.ready]
                entry = min(ready, key=lambda e: bool(e.get("image")), default=None)
            if entry is None:
                return sent
            try:
                done = self._send(entry, url, headers, crypto, check)
            except (_SyncError, httpx.HTTPError) as e:
                if not entry.get("image"):
                    raise
                # 画像だけ通らないことがある（1 日の書き込み数の上限・大きくて時間切れ）。文字は止めずに、
                # 画像は間を空ける。次は別の画像から試すよう後ろへ回す
                errors.append(_reason(e))
                self._image_backoff.fail()
                with self._lock:
                    if entry in self._outbox:
                        self._outbox.remove(entry)
                        self._outbox.append(entry)
                        self._dirty = True
                continue
            if entry.get("image"):
                self._image_backoff.reset()
            sent += int(done)
            # 送れない物（大きすぎる・消された画像・サーバーが中身を断った）も外す。残すと後ろが全部詰まる
            self._remove_pending(entry)

    def _remove_pending(self, entry: dict) -> None:
        with self._lock:
            self._outbox = [e for e in self._outbox if e.get("id") != entry.get("id")]
            self._dirty = True

    def _send(
        self, entry: dict, url: str, headers: dict, crypto: ClipboardCrypto, check: Callable[[], None]
    ) -> bool:
        """1 件を送る。送れない物なら False、後でやり直す失敗は例外。"""
        item_id = str(entry["id"])

        def check_pending() -> None:
            check()
            with self._lock:
                if not any(e.get("id") == entry["id"] for e in self._outbox):
                    raise _Superseded  # 送る前に履歴ごと消された

        meta = {
            "text": entry.get("text", ""),
            "date": _wire_date(str(entry.get("date", ""))),
            "app_name": entry.get("app_name"),
        }
        blob: Optional[bytes] = None
        image = entry.get("image")
        if image:
            meta["width"], meta["height"] = image["width"], image["height"]
            if image["bytes"] > _MAX_IMAGE_BYTES:
                return False
            try:
                png = self._store.image_path(entry).read_bytes()
            except OSError:
                return False
            blob = crypto.seal(png, PART_BLOB, item_id)
        payload = base64.b64encode(
            crypto.seal(json.dumps(meta, ensure_ascii=False).encode("utf-8"), PART_META, item_id)
        ).decode("ascii")
        if len(payload) > _MAX_PAYLOAD_LEN:
            return False

        client = self._get_client()
        # 画像の本体を先に置く。行を先に出すと、相手が本体の無い行を受け取る
        if blob is not None:
            check_pending()
            if not self._accepted(client.put(f"{url}/clipboard/blob/{item_id}", content=blob, headers=headers)):
                return False
        item = {
            "id": item_id,
            "device": self.DEVICE,
            "kind": "image" if blob is not None else "text",
            "payload": payload,
            "blob_size": len(blob) if blob is not None else 0,
        }
        check_pending()
        return self._accepted(client.post(f"{url}/clipboard", json={"items": [item]}, headers=headers))

    @staticmethod
    def _accepted(resp: httpx.Response) -> bool:
        """受け取られたら True、送り直しても通らない断り方（形・大きさ）なら False、他は例外。"""
        if resp.status_code == 200:
            return True
        if resp.status_code in (400, 413):
            return False
        raise _SyncError(f"HTTP {resp.status_code}")

    # ---- 受信 ----

    def _fetch(self, url: str, headers: dict, crypto: ClipboardCrypto, check: Callable[[], None]) -> int:
        received = 0
        with self._lock:
            cursor = self._cursor
        while True:
            check()
            # ここから先で履歴が消去されたら、このページは入れない（消した直後に戻ってこないように）
            generation = self._store.clear_generation
            resp = self._get_client().get(
                f"{url}/clipboard",
                params={"after": cursor, "limit": _PAGE_SIZE, "exclude": self.DEVICE},
                headers=headers,
            )
            if resp.status_code != 200:
                raise _SyncError(f"HTTP {resp.status_code}")
            try:
                page = resp.json()
                items, latest, more = page["items"], int(page["latest"]), bool(page["more"])
                cursor = max([cursor, *(int(wire["seq"]) for wire in items)])
            except (KeyError, TypeError, ValueError):
                raise _SyncError("受信データを解析できませんでした") from None
            if not more:
                cursor = max(cursor, latest)  # 自分が送った分は返ってこないので、番号だけ追いつく
            with self._lock:
                if url != self._server:
                    raise _Superseded
                if cursor > self._seen:
                    self._seen = cursor
                    self._dirty = True
                if self._cleared_since(generation):
                    self._cursor = max(self._cursor, cursor)
                    self._dirty = True
            before = received
            waiting = []
            images_ok = True
            try:
                for wire in items:
                    check()
                    if wire.get("kind") == "image" and not images_ok:
                        waiting.append(wire)
                        continue
                    try:
                        entry, retry = self._receive(wire, url, headers, crypto)
                    except httpx.HTTPError:
                        # 画像の本体が届かない（大きくて時間切れなど）。残りの画像も後に回し、文字を先に入れる
                        images_ok, entry, retry = False, None, True
                        self._waiting_backoff.fail()
                    if retry:
                        waiting.append(wire)
                    elif entry is not None and self._store.merge_remote(entry, generation):
                        received += 1
            finally:
                # 画面の作り直しは 1 ページに 1 回（途中で失敗しても、入った分は見せる）
                self._notify(received > before)
            # 履歴がファイルに入ってから受信済みにする。先に進めると、間で終了したときに二度と届かない
            if not self._store.save_now():
                raise _SyncError("履歴を保存できませんでした")
            with self._lock:
                # オフ・送り先の変更があったら進めない。進めると、取り直し待ちに入れなかった画像が二度と届かない
                check()
                self._cursor = max(self._cursor, cursor)
                if not self._cleared_since(generation):  # 消去されていたら、消す前の画像を後から入れない
                    known = {w["id"] for w in self._waiting}
                    self._waiting += [w for w in waiting if w["id"] not in known]
                self._dirty = True
            if not more:
                return received

    def _cleared_since(self, generation: int) -> bool:
        """generation を読んだ後に履歴が消去されたか（消去の途中に読んだ物も含む）。"""
        return generation % 2 == 1 or generation != self._store.clear_generation

    def _retry_waiting(self, url: str, headers: dict, crypto: ClipboardCrypto, check: Callable[[], None]) -> int:
        """本体が取れていなかった画像を取り直す。何度やっても取れない物はあきらめる。"""
        # 一覧より先に取る（一覧を取った後に消去されたら、番号が合わなくなって入らない）
        generation = self._store.clear_generation
        with self._lock:
            waiting = list(self._waiting)
        if not waiting:
            return 0
        received = 0
        finished = set()
        for wire in waiting:
            check()
            try:
                entry, retry = self._receive(wire, url, headers, crypto)
            except httpx.HTTPError:
                # 通信の失敗は回数に数えない。次は別の画像から試すよう後ろへ回す
                with self._lock:
                    if wire in self._waiting:
                        self._waiting.remove(wire)
                        self._waiting.append(wire)
                break
            if retry:
                self._tries[wire["id"]] = self._tries.get(wire["id"], 0) + 1
                if self._tries[wire["id"]] < _MAX_BLOB_TRIES:
                    continue
                logger.warning("クリップボード同期: 本体が取れない画像を 1 件あきらめました")
            elif entry is not None and self._store.merge_remote(entry, generation):
                received += 1
            finished.add(wire["id"])
            self._tries.pop(wire["id"], None)
        self._notify(received > 0)
        if finished and self._store.save_now():
            with self._lock:
                self._waiting = [w for w in self._waiting if w["id"] not in finished]
                self._dirty = True
        if len(finished) == len(waiting):
            self._waiting_backoff.reset()
        else:
            self._waiting_backoff.fail()
        return received

    def _notify(self, changed: bool) -> None:
        if changed and self._on_changed is not None:
            self._on_changed()

    def _receive(self, wire: dict, url: str, headers: dict, crypto: ClipboardCrypto) -> tuple:
        """届いた 1 行を履歴の形にし、(行, 後で取り直すか) を返す。読めない行は (None, False)。"""
        item_id = str(wire.get("id", ""))
        try:
            plain = crypto.open(base64.b64decode(wire["payload"]), PART_META, item_id)
            meta = json.loads(plain) if plain is not None else None
        except (KeyError, TypeError, ValueError):
            meta = None
        if not isinstance(meta, dict):
            logger.warning("クリップボード同期: 読めない行を飛ばしました（トークンの変更前に送られた可能性）")
            return None, False
        entry = {
            "id": item_id,
            "text": str(meta.get("text") or ""),
            "date": str(meta.get("date") or ""),
            "app_id": None,
            "app_name": meta.get("app_name") or None,
            "device": str(wire.get("device") or ""),
        }
        if wire.get("kind") != "image":
            return (entry if entry["text"].strip() else None), False

        resp = self._get_client().get(f"{url}/clipboard/blob/{item_id}", headers=headers)
        if resp.status_code != 200:
            return None, True
        png = crypto.open(resp.content, PART_BLOB, item_id)
        if png is None:
            return None, False
        image = self._store.store_image(png, item_id)
        # 書けなかった（空き容量不足など）ときも、後でやり直す
        return (dict(entry, text="", image=image), False) if image is not None else (None, True)

    # ---- 通信・保存 ----

    def _get_client(self) -> httpx.Client:
        if self._client is None:
            self._client = httpx.Client(timeout=_TIMEOUT, transport=httpx.HTTPTransport(retries=1))
        return self._client

    def _load(self) -> None:
        """送信待ちと受信位置を読む。壊れていれば最初から（サーバーに残る 7 日分を受け取り直すだけ）。"""
        try:
            if self._path.exists():
                data = json.loads(self._path.read_text(encoding="utf-8"))
                self._server = str(data.get("server") or "")
                self._cursor = int(data.get("cursor") or 0)
                self._seen = int(data.get("seen") or 0)
                self._outbox = [e for e in data.get("outbox") or [] if isinstance(e, dict) and e.get("id")]
                self._waiting = [w for w in data.get("waiting") or [] if isinstance(w, dict) and w.get("id")]
        except Exception as e:
            logger.warning(f"クリップボード同期: 状態の読み込みに失敗（最初から始めます）: {type(e).__name__}")
            self._cursor, self._seen, self._outbox, self._waiting = 0, 0, [], []

    def save(self) -> bool:
        """変更があれば、送信待ちと受信位置をファイルへ書く（同期スレッド・消去・終了時だけ）。

        Returns:
            いまの状態がファイルに入っていれば True
        """
        with self._write_lock:
            # 写しだけを _lock の中で取る。書き込みの間まで持つと、コピーの通知（UI スレッド）が待たされる
            with self._lock:
                if not self._dirty:
                    return True
                self._dirty = False
                snapshot = {
                    "server": self._server,
                    "cursor": self._cursor,
                    "seen": self._seen,
                    "outbox": list(self._outbox),
                    "waiting": list(self._waiting),
                }
            try:
                tmp = self._path.with_name(self._path.name + ".tmp")
                tmp.write_text(json.dumps(snapshot, ensure_ascii=False), encoding="utf-8")
                tmp.replace(self._path)
                return True
            except OSError as e:
                logger.error(f"クリップボード同期: 状態の保存に失敗: {type(e).__name__}")
                with self._lock:
                    self._dirty = True  # 次の機会に書き直す
                return False
