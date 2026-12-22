-- date        : クライアント側での口述時刻（送信された ISO 8601 文字列をそのまま保存）
-- received_at : サーバ側で記録した受信時刻（ISO 8601 UTC）。
--               クライアント間で時計がずれていても差分同期の基準にできるよう、
--               increment sync のカーソルには received_at を使う。
CREATE TABLE IF NOT EXISTS history (
  id TEXT PRIMARY KEY,
  text TEXT NOT NULL,
  date TEXT NOT NULL,
  device TEXT NOT NULL,
  app_name TEXT,
  characters INTEGER NOT NULL DEFAULT 0,
  received_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_history_received ON history(received_at);

-- クリップボードの履歴（コピーした文字と画像）。payload は端末側で暗号化済みの本文で、Worker は中身を読まない。
-- 画像の本体は大きいので D1 ではなく KV（CLIP_BLOBS）に置き、ここには暗号化後の大きさだけを持つ。
-- 端末は seq（受け付けた順の通し番号）を「どこまで受け取ったか」の目印に使う。
CREATE TABLE IF NOT EXISTS clipboard (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  id TEXT NOT NULL UNIQUE,
  device TEXT NOT NULL,
  kind TEXT NOT NULL,
  payload TEXT NOT NULL,
  blob_size INTEGER NOT NULL DEFAULT 0,
  received_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_clipboard_received_at ON clipboard (received_at);
-- 画像の上限を見るときに、文字の行まで読まないため（blob_size と id も入れて表を引かずに済ませる）
CREATE INDEX IF NOT EXISTS idx_clipboard_images ON clipboard (seq, id, blob_size) WHERE kind = 'image';
