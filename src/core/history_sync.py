"""
履歴同期モジュール（Cloudflare Worker 経由で Mac と履歴を共有）

HistoryStore は「ローカルに履歴を保つこと」だけを知り、通信は一切しない。
本モジュールはその外側で、貼り付け直後に enqueue() された 1 件を送信待ち
（sync_outbox.json）に積み、常駐スレッドがバックグラウンドで Worker へ
POST /history（送信）・GET /history（取得）を行う。

ログイン・アカウントは使わない。認証は Worker 専用の共有トークン
（keyring の voicekey.SyncToken）のみで行う。

貼り付け経路をブロックしないことが最優先のため:
- enqueue() はメモリに積むだけで、ファイルにも通信にも触らない（貼り付けの直前に呼ばれる）
- ネットワーク・401・サーバーエラーはすべてこのモジュール内で握り、ログに残すだけにする

数秒おきに GET /changes（中身の無い軽い確認）を呼び、増えていたときだけ受信する。
クリップボードの同期（clipboard_sync.ClipboardSync）もこの確認とスレッドに相乗りする。
"""

import json
import logging
import re
import sys
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, Dict, List, Optional
from urllib.parse import urlsplit

import httpx

from ..platform.windows.idle import idle_seconds
from ..utils import secrets
from ..utils.logger import get_logger

logger = get_logger(__name__)

# httpx は通信のたびに URL 付きで 1 行残す。同期の分は出さない（数秒おきの確認でログが埋まるのと、
# 同期サーバーの場所や画像の id をログに残さないため。結果はこのモジュールが件数で残す）
_SYNC_PATH = re.compile(r"/(changes|history|clipboard)[/? ]")
logging.getLogger("httpx").addFilter(lambda record: not _SYNC_PATH.search(record.getMessage()))

OUTBOX_FILE_NAME = "sync_outbox.json"
CACHE_FILE_NAME = "sync_cloud_cache.json"

# サーバーが受理する 1 リクエストあたりの最大件数（sync-worker の POST /history 上限と一致）
_POST_CHUNK = 200
# 受信キャッシュに保持する最大件数
_CACHE_MAX_ITEMS = 200
# バックオフの初期値・上限（秒）。失敗のたびに倍化し、成功でリセットする
_BACKOFF_INITIAL_SEC = 10.0
_BACKOFF_MAX_SEC = 300.0


def _default_base_dir() -> Path:
    """既定の保存先ディレクトリ（settings.yaml / history.json と同じ配置ロジック）。"""
    if getattr(sys, "frozen", False):
        # PyInstaller 実行時は実行ファイルと同じディレクトリ
        return Path(sys.executable).parent
    # 開発時はプロジェクトルート
    return Path(__file__).parent.parent.parent


def is_allowed_server_url(url: str) -> bool:
    """トークンを送ってよい URL か（Mac の isAllowedServerURL と同じ。https 必須、手元の確認だけ http 可）。

    トークンは暗号化の鍵の元でもあるので、平文の http で外へ出さない。
    """
    try:
        parts = urlsplit(str(url).strip())
        host = (parts.hostname or "").lower()
    except ValueError:
        return False
    if not host or parts.username is not None or parts.query or parts.fragment:
        return False
    return parts.scheme == "https" or (parts.scheme == "http" and host in ("127.0.0.1", "localhost"))


def _now_iso() -> str:
    """現在時刻を settings.yaml 周辺のファイル群と同じ ISO 8601（秒精度・ローカルタイムゾーン）で返す。"""
    return datetime.now().astimezone().isoformat(timespec="seconds")


def parse_iso_date(s: str) -> datetime:
    """ISO 8601 文字列を比較可能な datetime に変換する（UI の履歴表示ソートでも共用する）。

    Python 3.12 の fromisoformat は末尾 "Z" も受け付ける。タイムゾーンの無い
    値（旧ローカル保存分）はローカルタイムとみなす。パースできない値は
    ソートで必ず最後尾に来るよう datetime.min（tz 付き）を返す。

    Args:
        s: ISO 8601 形式の日時文字列

    Returns:
        タイムゾーン付きの datetime（比較・ソートに使える）
    """
    try:
        dt = datetime.fromisoformat(str(s))
    except (ValueError, TypeError):
        return datetime.min.replace(tzinfo=timezone.utc)
    if dt.tzinfo is None:
        # ナイーブな datetime はローカルタイムとみなして付与する
        dt = dt.astimezone()
    return dt


def _reason(e: Exception) -> str:
    """画面とログに出す失敗の理由。例外の文には URL やヘッダーの値が混ざりうるので使わない。"""
    if isinstance(e, httpx.HTTPError):
        return "ネットワークエラー"
    message = str(e)
    return message if message.startswith("HTTP ") else "受信データを解析できませんでした"


class HistorySync:
    """
    履歴を Cloudflare Worker（sync-worker/）経由で Mac と共有するクラス。

    常駐の daemon スレッド 1 本が送信待ち（outbox）のフラッシュと受信キャッシュの
    更新を行う。UI（設定ウィンドウ）はこのクラスの enqueue / request_fetch /
    merged_items / status だけを触ればよく、通信の詳細やスレッドを意識しない。
    """

    DEVICE = "windows"
    # 定期実行の間隔（秒）。enable() 直後の 1 回はこれを待たず即座に走る
    _SYNC_INTERVAL_SEC = 300.0
    # 変化の確認の間隔（秒）。Workers の無料枠（1 日 10 万回）に 2 台で収まる長さ
    _POLL_INTERVAL_SEC = 5.0
    # 操作が無い間は確認をこの回数に 1 回へ減らす（＝60 秒おき。見ていない間の通信を節約する）
    _IDLE_POLL_STRIDE = 12
    # これだけ操作が無ければ「見ていない」とみなす（秒）
    _IDLE_THRESHOLD_SEC = 180.0

    def __init__(
        self,
        config_manager,
        base_dir: Optional[Path] = None,
        client: Optional[httpx.Client] = None,
        on_changed: Optional[Callable[[], None]] = None,
    ) -> None:
        """
        履歴同期を初期化し、送信待ち・受信キャッシュを読み込む（通信はまだ行わない）。

        Args:
            config_manager: history_sync.enabled / history_sync.url を読む ConfigManager
            base_dir: sync_outbox.json / sync_cloud_cache.json の保存先（テスト用。省略時は既定パス）
            client: 差し替え用の httpx.Client（テストで MockTransport を注入する）
            on_changed: 受信キャッシュが変化したときに呼ぶコールバック（UI の再描画用）
        """
        self._config_manager = config_manager
        base = Path(base_dir) if base_dir else _default_base_dir()
        self._outbox_path = base / OUTBOX_FILE_NAME
        self._cache_path = base / CACHE_FILE_NAME
        self._client: Optional[httpx.Client] = client
        self._on_changed = on_changed

        self._lock = threading.Lock()
        self._wake_event = threading.Event()
        self._stop_event = threading.Event()
        self._thread: Optional[threading.Thread] = None

        self._fetch_requested = False
        self._token_invalid = False
        self._in_error_streak = False  # 連続失敗の何回目か（初回だけ WARNING、以降は DEBUG）
        self._backoff_sec = 0.0
        self._next_allowed_at = 0.0  # time.monotonic() 基準。0 = 制限なし
        self._last_sync: Optional[str] = None
        self._last_error: Optional[str] = None

        # 古い Worker（/changes が無い）につながっている。設定を直すまで確認をやめ、300 秒の定期実行だけで動く
        self._poll_unsupported = False
        self._clipboard = None

        self._cfg_enabled = False
        self._cfg_url = ""
        # 設定・トークンが変わるたびに進める（送っている途中で変わったら、残りを前の設定で送らない）
        self._revision = 0
        self._load_config()

        self._outbox: List[dict] = self._load_outbox()
        # 送信待ちの変更をまだファイルに書いていない（書くのは常駐スレッド）
        self._outbox_dirty = False
        self._outbox_write_lock = threading.Lock()
        if self._outbox and not self._cfg_enabled:
            # 2.8 までは共有がオフの間の入力も溜めていた。オンにした瞬間に昔の分まで送らないように捨てる
            # （手元の履歴には残っている）
            self._outbox = []
            self._outbox_dirty = True
        self._cache: dict = self._load_cache()

    # ------------------------------------------------------------------
    # 公開 API
    # ------------------------------------------------------------------

    @property
    def enabled(self) -> bool:
        """設定で有効化されており、URL も設定済みか。"""
        with self._lock:
            return bool(self._cfg_enabled and self._cfg_url)

    def enable(self) -> None:
        """常駐ワーカースレッドを起動する（app.py からのみ呼ぶ想定・冪等）。

        設定で無効でもスレッド自体は起動する（_run_cycle が毎サイクル enabled を見て
        何もせず待つだけになる）。これで apply_config() による後からの有効化に
        スレッド再生成なしで追従できる。
        """
        with self._lock:
            if self._thread is not None and self._thread.is_alive():
                return
            self._stop_event.clear()
            self._fetch_requested = True  # 起動直後に一度だけ取得してキャッシュを温める
            thread = threading.Thread(target=self._worker_loop, daemon=True, name="HistorySync")
            self._thread = thread
        thread.start()
        self._wake_event.set()  # 最初のサイクルを 300 秒待たせない

    def attach_clipboard(self, clipboard) -> None:
        """クリップボードの同期を相乗りさせる（設定・トークン・変化の確認・スレッドを共有する）。

        Args:
            clipboard: ClipboardSync
        """
        self._clipboard = clipboard
        clipboard.set_server(self._clipboard_url())

    def _clipboard_url(self) -> Optional[str]:
        """クリップボードの送り先。送れる状態（URL とトークンがそろっている）でなければ None。

        そろう前のコピーを溜めて後から送らないため（設定のためにコピーしたトークン自身も含む）。
        """
        with self._lock:
            enabled, url = self._cfg_enabled, self._cfg_url
        if not enabled or not is_allowed_server_url(url) or not secrets.get_api_key(secrets.SERVICE_SYNC_TOKEN):
            return None
        return url

    def wake(self) -> None:
        """送信待ちが増えたことを常駐スレッドへ知らせる。"""
        self._wake_event.set()

    def stop(self, timeout: float = 2.0) -> None:
        """ワーカースレッドを停止する（アプリ終了時に呼ぶ）。"""
        self._stop_event.set()
        self._wake_event.set()
        thread = self._thread
        if self._clipboard is not None:
            self._clipboard.stop()
        if thread is not None:
            thread.join(timeout=timeout)
        self._save_outbox()

    def apply_config(self) -> None:
        """設定を再読み込みし、401 による停止を解除して、ワーカーを起こす。"""
        self._load_config()
        with self._lock:
            self._token_invalid = False
            self._in_error_streak = False
            self._backoff_sec = 0.0
            self._next_allowed_at = 0.0
        self._last_error = None
        self._poll_unsupported = False
        if self._clipboard is not None:
            self._clipboard.set_server(self._clipboard_url())
        self._wake_event.set()

    def enqueue(self, entry: dict) -> None:
        """HistoryStore.on_add から呼ばれる。送信待ちに積んで即座に返る（貼り付けの直前なのでファイルも書かない）。

        Args:
            entry: {"id", "text", "date", "device"} を含む履歴エントリのコピー
        """
        entry_id = str(entry.get("id") or "")
        if not entry_id:
            return  # id の無いエントリは送信できない（サーバー側の重複排除キー）
        if not self.enabled:
            return  # 共有オフの間の入力は送らない（Mac と同じ。後でオンにしてもさかのぼって送らない）
        item = {
            "id": entry_id,
            "text": entry.get("text", ""),
            "date": entry.get("date", ""),
            "device": entry.get("device", self.DEVICE),
        }
        with self._lock:
            self._outbox.append(item)
            self._outbox_dirty = True
        self._wake_event.set()

    def request_fetch(self) -> None:
        """次のサイクルで GET /history を必ず行うよう頼む（履歴パネルを開いたとき等）。

        無効設定のときは何もしない（無駄なスレッド起床をしない）。
        """
        if not self.enabled:
            return
        with self._lock:
            self._fetch_requested = True
        self._wake_event.set()

    def merged_items(self, local_items: List[dict], limit: int = _CACHE_MAX_ITEMS) -> List[dict]:
        """ローカル履歴と受信キャッシュを id でまとめ、日付降順で返す（表示用）。

        同じ id はローカル側を優先する（ローカルは確定直後の最新表現のため）。

        Args:
            local_items: HistoryStore.items() の結果（送信前のものを含んでよい）
            limit: 表示する最大件数（ローカル履歴の保存件数を渡す）。受信キャッシュの保持上限とは別

        Returns:
            {"id","text","date","device"} に app_name/characters を足した辞書のリスト（最大 limit 件）
        """
        with self._lock:
            cache_items = list(self._cache.get("items", []))
        combined: Dict[str, dict] = {}
        for it in cache_items:
            iid = it.get("id")
            if iid:
                combined[str(iid)] = self._normalize_item(it)
        for it in local_items:  # 後勝ちでローカルが上書きする
            iid = it.get("id")
            if iid:
                combined[str(iid)] = self._normalize_item(it)
        merged = sorted(
            combined.values(), key=lambda e: parse_iso_date(e.get("date", "")), reverse=True
        )
        return merged[: max(0, int(limit))]

    def status(self) -> dict:
        """設定画面の「履歴」タブ向けの状態を返す。"""
        with self._lock:
            pending = len(self._outbox)
            token_invalid = self._token_invalid
            last_sync = self._last_sync
            last_error = self._last_error
            enabled_cfg = self._cfg_enabled
            url = self._cfg_url
        token = secrets.get_api_key(secrets.SERVICE_SYNC_TOKEN)
        if self._clipboard is not None:
            pending += self._clipboard.pending
            last_error = last_error or self._clipboard.last_error
        return {
            "enabled": bool(enabled_cfg and url),
            "configured": bool(url) and bool(token),
            "pending": pending,
            "last_sync": last_sync,
            "token_invalid": token_invalid,
            "last_error": last_error,
        }

    # ------------------------------------------------------------------
    # 設定
    # ------------------------------------------------------------------

    def _load_config(self) -> None:
        """config_manager から history_sync 設定を読み直す。"""
        raw = self._config_manager.get("history_sync", {}) or {}
        enabled = bool(raw.get("enabled", False))
        url = str(raw.get("url", "") or "").rstrip("/")
        with self._lock:
            self._cfg_enabled = enabled
            self._cfg_url = url
            self._revision += 1

    # ------------------------------------------------------------------
    # ワーカースレッド
    # ------------------------------------------------------------------

    def _worker_loop(self) -> None:
        """起床・定期実行のサイクルと、その合間の数秒おきの確認を回す常駐ループ。"""
        last_full = time.monotonic()
        ticks = 0
        while not self._stop_event.is_set():
            woken = self._wake_event.wait(timeout=self._POLL_INTERVAL_SEC)
            self._wake_event.clear()
            if self._stop_event.is_set():
                break
            periodic = time.monotonic() - last_full >= self._SYNC_INTERVAL_SEC
            try:
                # 通信の前に、送信待ちをファイルに残す（通信中に終了しても失わない）
                self._save_outbox()
                if self._clipboard is not None:
                    self._clipboard.save()
                if woken or periodic:
                    if periodic:
                        last_full = time.monotonic()
                    self._run_cycle(periodic=periodic)
                    self._run_clipboard()
                else:
                    ticks += 1
                    if idle_seconds() < self._IDLE_THRESHOLD_SEC or ticks % self._IDLE_POLL_STRIDE == 0:
                        self._poll()
            except Exception as e:  # 想定外の例外で常駐ループを止めない
                logger.debug(f"履歴同期サイクルで予期しない例外（無視）: {type(e).__name__}")

    def _connection(self, ignore_backoff: bool = False) -> Optional[tuple]:
        """いま通信してよければ (トークン, URL)、だめなら None。"""
        with self._lock:
            enabled, url, token_invalid = self._cfg_enabled, self._cfg_url, self._token_invalid
        if not (enabled and url) or token_invalid or (not ignore_backoff and time.monotonic() < self._next_allowed_at):
            return None
        if not self._check_url(url):
            return None
        token = secrets.get_api_key(secrets.SERVICE_SYNC_TOKEN)
        return (token, url) if token else None

    def _check_url(self, url: str) -> bool:
        """送ってよい URL か。だめなら理由を状態に出す。"""
        if is_allowed_server_url(url):
            return True
        self._last_error = "同期サーバー URL は https が必要です"
        return False

    def _run_clipboard(self) -> None:
        """クリップボードの送受信を 1 周行う。"""
        # 待ち時間は ClipboardSync が自分で数える（音声の履歴が断られ続けても、こちらまで止めない）
        connection = self._connection(ignore_backoff=True)
        if self._clipboard is not None and connection is not None:
            self._clipboard.run(*connection)

    def _poll(self) -> None:
        """Mac 側で増えたものがあるかだけを確かめ、あれば受信する。"""
        connection = self._connection()
        if connection is None or self._poll_unsupported:
            return
        token, url = connection
        try:
            resp = self._get_client().get(f"{url}/changes", headers={"Authorization": f"Bearer {token}"})
            if resp.status_code == 401:
                self._handle_token_invalid()
                return
            if resp.status_code == 404:
                self._poll_unsupported = True
                return
            if resp.status_code != 200:
                raise ValueError(f"HTTP {resp.status_code}")
            changes = resp.json()
            history, clipboard = str(changes["history"]), int(changes["clipboard"])
        except (httpx.HTTPError, KeyError, TypeError, ValueError) as e:
            self._last_error = _reason(e)
            self._log_failure(f"確認に失敗しました: {_reason(e)}")
            self._record_failure()
            return
        self._record_success()
        self._last_error = None
        with self._lock:
            newer = history > str(self._cache.get("cursor") or "")
            if newer:
                self._fetch_requested = True
            pending = bool(self._outbox)
        if newer or pending:
            self._run_cycle()
        if self._clipboard is not None and self._clipboard.needs_run(clipboard):
            self._run_clipboard()

    def _run_cycle(self, periodic: bool = False) -> None:
        """送信・受信を 1 回ぶん行う（テストからも直接呼べるよう分離）。

        Args:
            periodic: 300 秒の定期実行による起動なら True。この場合は送信の有無に
                関わらず GET も行う（Mac 側で増えた履歴を定期的に拾うため）。
        """
        with self._lock:
            cfg_enabled, url, token_invalid = self._cfg_enabled, self._cfg_url, self._token_invalid
            revision = self._revision
        if not (cfg_enabled and url):
            return
        if token_invalid or not self._check_url(url):
            return  # apply_config() が呼ばれるまで一切通信しない
        if time.monotonic() < self._next_allowed_at:
            return  # バックオフ中

        token = secrets.get_api_key(secrets.SERVICE_SYNC_TOKEN)
        if not token:
            return  # 未設定（configured=False）。UI 側の案内に任せて静かに待つ

        fetch_requested = self._consume_fetch_requested()
        sent = self._flush_outbox(token, url, revision)

        do_fetch = periodic or fetch_requested or sent > 0
        received = 0
        if do_fetch:
            with self._lock:
                blocked = self._token_invalid or time.monotonic() < self._next_allowed_at
            if not blocked:
                received = self._fetch_and_merge(token, url)

        if sent or received:
            logger.info(f"履歴同期完了 (送信 {sent} 件, 受信 {received} 件)")
        else:
            logger.debug("履歴同期完了 (送信 0 件, 受信 0 件)")

    def _consume_fetch_requested(self) -> bool:
        with self._lock:
            v = self._fetch_requested
            self._fetch_requested = False
            return v

    # ------------------------------------------------------------------
    # 送信（POST /history）
    # ------------------------------------------------------------------

    def _flush_outbox(self, token: str, url: str, revision: int) -> int:
        """送信待ちを ≤200 件ずつ POST する。失敗したチャンクで打ち切る（順序を保つため）。

        Args:
            revision: token・url を読んだときの設定の番号
        """
        with self._lock:
            pending = list(self._outbox)
        if not pending:
            return 0

        client = self._get_client()
        headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
        total_sent = 0
        for i in range(0, len(pending), _POST_CHUNK):
            if revision != self._revision:
                break  # 送っている途中でオフ・トークンの削除などがあった。残りは前の設定で送らない
            chunk = pending[i : i + _POST_CHUNK]
            payload = {"items": [self._to_post_item(e) for e in chunk]}
            logger.info(f"履歴同期要求 (送信 {len(chunk)} 件)")
            try:
                resp = client.post(f"{url}/history", json=payload, headers=headers)
            except httpx.HTTPError as e:
                self._last_error = _reason(e)
                self._log_failure(f"送信に失敗しました: {_reason(e)}")
                self._record_failure()
                break
            if resp.status_code == 401:
                self._handle_token_invalid()
                break
            if resp.status_code == 503:
                self._handle_maybe_misconfigured(resp)
                break
            if resp.status_code // 100 != 2:
                self._last_error = f"HTTP {resp.status_code}"
                self._log_failure(f"送信でエラー (HTTP {resp.status_code})")
                self._record_failure()
                break

            sent_ids = {e["id"] for e in chunk}
            with self._lock:
                self._outbox = [e for e in self._outbox if e.get("id") not in sent_ids]
                self._outbox_dirty = True
            self._save_outbox()
            total_sent += len(chunk)
            self._record_success()
            self._last_error = None
            self._last_sync = _now_iso()
        return total_sent

    @staticmethod
    def _to_post_item(entry: dict) -> dict:
        """outbox の 1 件をサーバー契約の形へ整える（characters/app_name の既定値を補う）。"""
        item = dict(entry)
        item.setdefault("app_name", None)
        item.setdefault("characters", len(str(entry.get("text", ""))))
        return item

    # ------------------------------------------------------------------
    # 受信（GET /history）
    # ------------------------------------------------------------------

    def _fetch_and_merge(self, token: str, url: str) -> int:
        """カーソル以降の履歴を取得し、受信キャッシュへマージする。取得件数を返す。"""
        with self._lock:
            cursor = self._cache.get("cursor") or ""
        params: Dict[str, object] = {"limit": _CACHE_MAX_ITEMS}
        if cursor:
            params["since"] = cursor

        client = self._get_client()
        try:
            resp = client.get(f"{url}/history", params=params, headers={"Authorization": f"Bearer {token}"})
        except httpx.HTTPError as e:
            self._last_error = _reason(e)
            self._log_failure(f"取得に失敗しました: {_reason(e)}")
            self._record_failure()
            return 0
        if resp.status_code == 401:
            self._handle_token_invalid()
            return 0
        if resp.status_code != 200:
            self._last_error = f"HTTP {resp.status_code}"
            self._log_failure(f"取得でエラー (HTTP {resp.status_code})")
            self._record_failure()
            return 0
        try:
            items = resp.json().get("items", [])
        except Exception as e:
            self._last_error = "受信データを解析できませんでした"
            self._log_failure(f"取得結果の解析に失敗しました: {type(e).__name__}")
            self._record_failure()
            return 0

        self._record_success()
        self._last_error = None
        self._last_sync = _now_iso()
        if self._merge_cache(items) and self._on_changed is not None:
            try:
                self._on_changed()
            except Exception as e:  # UI 側コールバックの失敗で同期ループを止めない
                logger.warning(f"履歴同期: 変更通知コールバックに失敗（無視）: {e}")
        return len(items)

    def _merge_cache(self, items: list) -> bool:
        """受信した items を id でキャッシュへマージし、200 件に切り詰めてカーソルを更新する。

        Returns:
            キャッシュの中身が変化したか（呼び出し側が on_changed を呼ぶか判定するため）
        """
        if not items:
            return False
        with self._lock:
            before = list(self._cache.get("items", []))
            existing = {e.get("id"): e for e in before if e.get("id")}
            cursor = self._cache.get("cursor") or ""
            for it in items:
                iid = it.get("id")
                if not iid:
                    continue
                existing[iid] = it
                recv = str(it.get("received_at") or "")
                if recv > cursor:
                    cursor = recv
            merged = sorted(
                existing.values(), key=lambda e: parse_iso_date(e.get("date", "")), reverse=True
            )[:_CACHE_MAX_ITEMS]
            self._cache["items"] = merged
            self._cache["cursor"] = cursor
            snapshot = dict(self._cache)
        self._save_cache(snapshot)
        return merged != before

    @staticmethod
    def _normalize_item(it: dict) -> dict:
        """merged_items 用に必須キーへ揃える（app_name/characters は値がある場合だけ含める）。"""
        out = {
            "id": str(it.get("id", "")),
            "text": str(it.get("text", "")),
            "date": str(it.get("date", "")),
            "device": str(it.get("device", "")),
        }
        if it.get("app_name") is not None:
            out["app_name"] = it["app_name"]
        if it.get("characters") is not None:
            out["characters"] = it["characters"]
        return out

    # ------------------------------------------------------------------
    # エラー処理・バックオフ
    # ------------------------------------------------------------------

    def _handle_token_invalid(self) -> None:
        """401: トークン無効。apply_config() されるまで通信を止める（警告は最初の 1 回だけ）。"""
        with self._lock:
            already = self._token_invalid
            self._token_invalid = True
        self._last_error = "invalid_token"
        if not already:
            logger.warning("履歴同期: トークンが無効です（設定の「履歴」で確認してください）")

    def _handle_maybe_misconfigured(self, resp: httpx.Response) -> None:
        """503: サーバー側にトークン未設定（token_not_configured）ならその旨を、それ以外は通常のエラーとして扱う。"""
        try:
            body = resp.json()
        except Exception:
            body = {}
        if body.get("error") == "token_not_configured":
            self._last_error = "サーバー側でトークンが未設定です"
            self._log_failure("サーバー側でトークンが未設定です（sync-worker の設定を確認してください）")
        else:
            self._last_error = f"HTTP {resp.status_code}"
            self._log_failure(f"送信でエラー (HTTP {resp.status_code})")
        self._record_failure()

    def _log_failure(self, message: str) -> None:
        """連続失敗の最初の 1 回だけ WARNING、以降は DEBUG（ログの洪水を防ぐ）。"""
        if not self._in_error_streak:
            logger.warning(f"履歴同期: {message}")
            self._in_error_streak = True
        else:
            logger.debug(f"履歴同期: {message}")

    def _record_failure(self) -> None:
        """バックオフを 10s→20s→…→300s と倍化し、次に通信を試せる時刻を記録する。"""
        with self._lock:
            self._backoff_sec = min(
                _BACKOFF_MAX_SEC, self._backoff_sec * 2 if self._backoff_sec else _BACKOFF_INITIAL_SEC
            )
            self._next_allowed_at = time.monotonic() + self._backoff_sec

    def _record_success(self) -> None:
        """成功したらバックオフと連続失敗カウントをリセットする。"""
        with self._lock:
            self._backoff_sec = 0.0
            self._next_allowed_at = 0.0
        self._in_error_streak = False

    # ------------------------------------------------------------------
    # 通信クライアント
    # ------------------------------------------------------------------

    def _get_client(self) -> httpx.Client:
        """共有 httpx.Client を取得または生成する（テストでは注入したものを使う）。"""
        if self._client is None:
            self._client = httpx.Client(
                timeout=httpx.Timeout(10.0, connect=5.0),
                transport=httpx.HTTPTransport(retries=1),
            )
        return self._client

    # ------------------------------------------------------------------
    # ファイル永続化（history.py と同じ tmp+replace パターン）
    # ------------------------------------------------------------------

    def _load_outbox(self) -> List[dict]:
        """送信待ちファイルを読み込む。壊れていれば空で開始する（クラッシュさせない）。"""
        try:
            if self._outbox_path.exists():
                data = json.loads(self._outbox_path.read_text(encoding="utf-8"))
                if isinstance(data, list):
                    return [e for e in data if isinstance(e, dict) and e.get("id")]
        except Exception as e:
            logger.warning(f"履歴同期: 送信待ちファイルの読み込みに失敗（空で開始します）: {e}")
        return []

    def _save_outbox(self) -> None:
        """送信待ちに変更があればファイルへ書く（常駐スレッドと終了時だけ。貼り付け経路からは呼ばない）。"""
        with self._outbox_write_lock:
            # 写しだけを _lock の中で取る。書き込みの間まで持つと enqueue（貼り付け経路）が待たされる
            with self._lock:
                if not self._outbox_dirty:
                    return
                snapshot, self._outbox_dirty = list(self._outbox), False
            try:
                tmp = self._outbox_path.with_name(self._outbox_path.name + ".tmp")
                tmp.write_text(json.dumps(snapshot, ensure_ascii=False, indent=2), encoding="utf-8")
                tmp.replace(self._outbox_path)
            except Exception as e:
                logger.error(f"履歴同期: 送信待ちファイルの保存に失敗: {type(e).__name__}")
                with self._lock:
                    self._outbox_dirty = True  # 次の機会に書き直す

    def _load_cache(self) -> dict:
        """受信キャッシュファイルを読み込む。壊れていれば空で開始する（クラッシュさせない）。"""
        try:
            if self._cache_path.exists():
                data = json.loads(self._cache_path.read_text(encoding="utf-8"))
                if isinstance(data, dict):
                    items = data.get("items")
                    return {
                        "cursor": str(data.get("cursor", "") or ""),
                        "items": items if isinstance(items, list) else [],
                    }
        except Exception as e:
            logger.warning(f"履歴同期: 受信キャッシュの読み込みに失敗（空で開始します）: {e}")
        return {"cursor": "", "items": []}

    def _save_cache(self, cache: dict) -> None:
        """受信キャッシュファイルを保存する（同期のスレッドだけが呼ぶ）。

        _lock の外で書く。中で書くと、貼り付けの直前に呼ばれる enqueue が書き込みを待つ。
        """
        try:
            tmp = self._cache_path.with_name(self._cache_path.name + ".tmp")
            tmp.write_text(
                json.dumps(cache, ensure_ascii=False, indent=2), encoding="utf-8"
            )
            tmp.replace(self._cache_path)
        except Exception as e:
            logger.error(f"履歴同期: 受信キャッシュの保存に失敗: {type(e).__name__}")
