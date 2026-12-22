// voicekey 履歴同期 Worker
// Mac と Windows のクライアント間で口述履歴を共有するための最小限の同期API。
// 利用者は本人のみを想定しているため、認証は共有Bearerトークン1本で十分と判断した。

const MAX_ITEMS = 200;
const MAX_TEXT_LEN = 20000;
const MAX_ID_LEN = 64;
const MAX_DATE_LEN = 40;
const MAX_DEVICE_LEN = 32;
const MAX_APP_NAME_LEN = 200;
const DEFAULT_LIMIT = 200;
const MAX_LIMIT = 500;

// ---- クリップボードの履歴 ----
// 端末側で暗号化した本文（base64）の上限。D1 の 1 行の上限（2MB）より十分小さくしておく
const MAX_CLIP_PAYLOAD_LEN = 700000;
const MAX_CLIP_ITEMS = 20;
// KV の 1 件の上限は 25MiB。余裕を見て手前で断る
const MAX_BLOB_BYTES = 21 * 1024 * 1024;
// 保存期間。過ぎた行は配らず、掃除で消す
const CLIP_KEEP_DAYS = 7;
// 画像の本体は KV が自動で消す。行と同じ期限にする（行は期限を過ぎたら配らないので、本体だけ先に消えても困らない）
const BLOB_TTL_SEC = CLIP_KEEP_DAYS * 24 * 60 * 60;
// 1 回の応答に入れる本文の合計。大きな文字が続いたときに、無料枠の CPU 10ms を JSON 化だけで使い切らないため
const MAX_CLIP_PAGE_LEN = 2 * 1024 * 1024;
// 文字の行の合計の上限。D1 の無料枠（1 データベース 500MB）を大きなコピーだけで埋めないため
const MAX_CLIP_TEXT_BYTES = 200 * 1024 * 1024;
// 掃除を行う割合（/changes 何回に 1 回か）。端末が 5〜60 秒おきに呼ぶので、1 日に数回になる。
// cron を使わないのは、無料枠がアカウント全体で 5 本までで、他の Worker と取り合うため
const CLEANUP_EVERY = 1000;
// 画像の保存量の上限（端末側と同じ 100 枚・300MB）
const MAX_CLIP_IMAGES = 100;
const MAX_CLIP_IMAGE_BYTES = 300 * 1024 * 1024;
// 端末が付ける id（UUID。ハイフンあり・なし）。KV のキーにも使うので形を絞る
const CLIP_ID = /^[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}$/;

function json(status, obj) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8" },
  });
}

// トークン漏洩の入口になり得るため、比較時間からの推測を避けて定数時間で比較する。
// 長さが異なる場合は timingSafeEqual に渡す前に弾く（渡すと例外になるため）。
function timingSafeEqual(a, b) {
  const encoder = new TextEncoder();
  const aBytes = encoder.encode(a);
  const bBytes = encoder.encode(b);
  if (aBytes.byteLength !== bBytes.byteLength) return false;
  return crypto.subtle.timingSafeEqual(aBytes, bBytes);
}

// 戻り値: null=トークン未設定(デプロイ側の設定ミス), false=不一致, true=認証成功
// デプロイミスとクライアントの不正トークンを呼び出し元で区別できるようにするため3値にしている。
function checkAuth(request, env) {
  if (!env.SYNC_TOKEN) return null;
  const header = request.headers.get("Authorization") || "";
  const match = header.match(/^Bearer (.+)$/);
  if (!match) return false;
  return timingSafeEqual(match[1], env.SYNC_TOKEN);
}

function validateItem(item) {
  if (typeof item !== "object" || item === null) return "item must be an object";
  if (typeof item.id !== "string" || item.id.length === 0 || item.id.length > MAX_ID_LEN)
    return "invalid id";
  if (typeof item.text !== "string" || item.text.length === 0 || item.text.length > MAX_TEXT_LEN)
    return "invalid text";
  if (typeof item.date !== "string" || item.date.length > MAX_DATE_LEN)
    return "invalid date";
  if (typeof item.device !== "string" || item.device.length === 0 || item.device.length > MAX_DEVICE_LEN)
    return "invalid device";
  if (item.app_name !== undefined && item.app_name !== null) {
    if (typeof item.app_name !== "string" || item.app_name.length > MAX_APP_NAME_LEN)
      return "invalid app_name";
  }
  if (item.characters !== undefined && (!Number.isInteger(item.characters) || item.characters < 0))
    return "invalid characters";
  return null;
}

async function handleHistoryPost(request, env) {
  let body;
  try {
    body = await request.json();
  } catch {
    return json(400, { error: "bad_request", detail: "invalid json" });
  }
  if (!Array.isArray(body.items) || body.items.length === 0 || body.items.length > MAX_ITEMS) {
    return json(400, { error: "bad_request", detail: "items must be an array of 1..200 elements" });
  }
  for (const item of body.items) {
    const err = validateItem(item);
    if (err) return json(400, { error: "bad_request", detail: err });
  }

  // バッチ全体で同一のreceived_atを使う。1件ずつ計測すると同時投稿の順序が
  // 見た目上ばらけてしまい、差分同期のカーソルとして扱いづらくなるため。
  const receivedAt = new Date().toISOString();
  const insert = env.DB.prepare(
    "INSERT OR IGNORE INTO history (id,text,date,device,app_name,characters,received_at) VALUES (?1,?2,?3,?4,?5,?6,?7)"
  );
  const results = await env.DB.batch(
    body.items.map((item) =>
      insert.bind(
        item.id,
        item.text,
        item.date,
        item.device,
        item.app_name ?? null,
        Number.isInteger(item.characters) ? item.characters : item.text.length,
        receivedAt
      )
    )
  );
  // 同一idはINSERT OR IGNOREで無視されるため、ネットワーク障害後に同じバッチを
  // 再送しても安全（べき等）。acceptedは実際に新規挿入された件数のみを返す。
  const accepted = results.reduce((sum, r) => sum + (r.meta?.changes ?? 0), 0);
  return json(200, { accepted, received_at: receivedAt });
}

async function handleHistoryGet(request, env) {
  const url = new URL(request.url);
  const since = url.searchParams.get("since");
  if (since && since.length > MAX_DATE_LEN) {
    return json(400, { error: "bad_request", detail: "invalid since" });
  }
  let limit = parseInt(url.searchParams.get("limit") ?? "", 10);
  if (!Number.isInteger(limit)) limit = DEFAULT_LIMIT;
  limit = Math.min(Math.max(limit, 1), MAX_LIMIT);

  const columns = "id,text,date,device,app_name,characters,received_at";
  const stmt = since
    ? env.DB.prepare(`SELECT ${columns} FROM history WHERE received_at > ?1 ORDER BY received_at DESC LIMIT ?2`).bind(since, limit)
    : env.DB.prepare(`SELECT ${columns} FROM history ORDER BY received_at DESC LIMIT ?1`).bind(limit);

  const { results } = await stmt.all();
  return json(200, { items: results });
}

// ---- 変化の確認 ----

// 端末が数秒おきに呼ぶ軽い確認。どちらも索引の端を見るだけなので、履歴が増えても重くならない。
async function handleChanges(env, ctx) {
  if (Math.random() * CLEANUP_EVERY < 1) {
    ctx.waitUntil(cleanUp(env).catch((err) => console.error("cleanup:", err?.message)));
  }
  const [history, clipboard] = await env.DB.batch([
    env.DB.prepare("SELECT MAX(received_at) AS v FROM history"),
    env.DB.prepare("SELECT MAX(seq) AS v FROM clipboard"),
  ]);
  return json(200, {
    history: history.results[0]?.v ?? "",
    clipboard: clipboard.results[0]?.v ?? 0,
  });
}

// ---- クリップボードの履歴 ----

function validateClip(item) {
  if (typeof item !== "object" || item === null) return "item must be an object";
  if (typeof item.id !== "string" || !CLIP_ID.test(item.id)) return "invalid id";
  if (typeof item.device !== "string" || item.device.length === 0 || item.device.length > MAX_DEVICE_LEN)
    return "invalid device";
  if (item.kind !== "text" && item.kind !== "image") return "invalid kind";
  if (typeof item.payload !== "string" || item.payload.length === 0 || item.payload.length > MAX_CLIP_PAYLOAD_LEN)
    return "invalid payload";
  const size = item.blob_size ?? 0;
  if (!Number.isInteger(size) || size < 0 || size > MAX_BLOB_BYTES) return "invalid blob_size";
  if (item.kind === "image" && size === 0) return "invalid blob_size";
  return null;
}

function clipCutoff() {
  return new Date(Date.now() - CLIP_KEEP_DAYS * 24 * 60 * 60 * 1000).toISOString();
}

// 期限切れの行と、画像の上限を超えた分（古い方から）を消す。
// 期限切れの画像の本体は KV の期限で消えるので、ここで消すのは上限を超えた分の本体だけ。
async function pruneClipboard(env) {
  await env.DB.prepare("DELETE FROM clipboard WHERE received_at < ?1").bind(clipCutoff()).run();

  const { results } = await env.DB.prepare(
    "SELECT seq, id, blob_size FROM clipboard WHERE kind = 'image' ORDER BY seq DESC"
  ).all();
  let bytes = 0;
  // 新しい順に見て、上限に達した所から古い方は全部消す（間の 1 枚だけを消して、もっと古い物を残さない）
  const first = results.findIndex((row, index) => {
    bytes += row.blob_size;
    return index >= MAX_CLIP_IMAGES || bytes > MAX_CLIP_IMAGE_BYTES;
  });
  if (first < 0) return;
  // 行は 1 回の問い合わせでまとめて消す（無料枠は 1 回の実行で 50 問い合わせまで。1 行ずつだと途中で止まる）。
  // 本体は後。逆だと、途中で失敗したときに本体の無い行が端末へ配られる。消し損ねた本体は KV の期限で消える
  await env.DB.prepare("DELETE FROM clipboard WHERE kind = 'image' AND seq <= ?1").bind(results[first].seq).run();
  await Promise.allSettled(results.slice(first).map((row) => env.CLIP_BLOBS.delete(row.id)));
}

// 文字の行が合計の上限を超えていたら、古い方から消す（全行を読むので、ときどきの掃除でだけ行う）
async function pruneClipboardText(env) {
  await env.DB.prepare(
    `DELETE FROM clipboard WHERE kind = 'text' AND seq <= (
       SELECT MAX(seq) FROM (
         SELECT seq, SUM(LENGTH(payload)) OVER (ORDER BY seq DESC) AS total FROM clipboard WHERE kind = 'text'
       ) WHERE total > ?1)`
  ).bind(MAX_CLIP_TEXT_BYTES).run();
}

async function cleanUp(env) {
  await pruneClipboard(env);
  await pruneClipboardText(env);
}

async function handleClipboardPost(request, env, ctx) {
  let body;
  try {
    body = await request.json();
  } catch {
    return json(400, { error: "bad_request", detail: "invalid json" });
  }
  if (!Array.isArray(body?.items) || body.items.length === 0 || body.items.length > MAX_CLIP_ITEMS) {
    return json(400, { error: "bad_request", detail: "items must be an array of 1..20 elements" });
  }
  for (const item of body.items) {
    const err = validateClip(item);
    if (err) return json(400, { error: "bad_request", detail: err });
  }
  const receivedAt = new Date().toISOString();
  const insert = env.DB.prepare(
    "INSERT OR IGNORE INTO clipboard (id,device,kind,payload,blob_size,received_at) VALUES (?1,?2,?3,?4,?5,?6)"
  );
  const results = await env.DB.batch(
    body.items.map((item) =>
      insert.bind(item.id, item.device, item.kind, item.payload, item.blob_size ?? 0, receivedAt)
    )
  );
  const accepted = results.reduce((sum, r) => sum + (r.meta?.changes ?? 0), 0);
  // 掃除で端末を待たせない。画像が増えたときだけ上限を見る（期限切れはときどきの掃除でも消える）
  if (body.items.some((item) => item.kind === "image")) {
    ctx.waitUntil(pruneClipboard(env).catch((err) => console.error("prune:", err?.message)));
  }
  return json(200, { accepted });
}

async function handleClipboardGet(request, env) {
  const params = new URL(request.url).searchParams;
  const after = Math.max(parseInt(params.get("after") ?? "0", 10) || 0, 0);
  const limit = Math.min(Math.max(parseInt(params.get("limit") ?? "", 10) || MAX_CLIP_ITEMS, 1), MAX_CLIP_ITEMS);
  // 自分が送った分は受け取らなくてよい
  const exclude = params.get("exclude") ?? "";

  // latest を先に読む（batch は書いた順に実行される）。後から読むと、間に入った行を端末が読み飛ばす
  // 1 件多く読んで、続きがあるか（more）を知る。端末は more が false のときだけ latest まで番号を進めてよい
  const [latest, rows] = await env.DB.batch([
    env.DB.prepare("SELECT MAX(seq) AS v FROM clipboard"),
    env.DB.prepare(
      `SELECT seq,id,device,kind,payload,blob_size FROM (
         SELECT *, SUM(LENGTH(payload)) OVER (ORDER BY seq) - LENGTH(payload) AS before FROM (
           SELECT * FROM clipboard WHERE seq > ?1 AND device <> ?2 AND received_at >= ?4 ORDER BY seq LIMIT ?3
         )
       ) WHERE before < ?5 ORDER BY seq`
    ).bind(after, exclude, limit + 1, clipCutoff(), MAX_CLIP_PAGE_LEN),
  ]);
  const items = rows.results.slice(0, limit);
  const size = items.reduce((sum, row) => sum + row.payload.length, 0);
  const more = rows.results.length > limit || size >= MAX_CLIP_PAGE_LEN;
  return json(200, { items, latest: latest.results[0]?.v ?? 0, more });
}

async function handleBlob(request, env, id) {
  if (!CLIP_ID.test(id)) return json(400, { error: "bad_request", detail: "invalid id" });
  if (request.method === "GET") {
    const blob = await env.CLIP_BLOBS.get(id, "stream");
    if (blob === null) return json(404, { error: "not_found" });
    return new Response(blob, { headers: { "Content-Type": "application/octet-stream" } });
  }
  if (request.method === "PUT") {
    const length = parseInt(request.headers.get("Content-Length") ?? "", 10);
    if (!Number.isInteger(length) || length <= 0) return json(411, { error: "length_required" });
    if (length > MAX_BLOB_BYTES) return json(413, { error: "too_large" });
    await env.CLIP_BLOBS.put(id, request.body, { expirationTtl: BLOB_TTL_SEC });
    return json(200, { ok: true });
  }
  return json(405, { error: "method_not_allowed" });
}

const BLOB_PREFIX = "/clipboard/blob/";

export default {
  async fetch(request, env, ctx) {
    try {
      const { pathname } = new URL(request.url);

      // 認証不要にして、トークン設定ミスとネットワーク到達性の問題を切り分けられるようにする。
      if (pathname === "/health" && request.method === "GET") {
        return json(200, { ok: true });
      }

      if (pathname === "/history") {
        const auth = checkAuth(request, env);
        if (auth === null) return json(503, { error: "token_not_configured" });
        if (auth === false) return json(401, { error: "unauthorized" });

        if (request.method === "POST") return await handleHistoryPost(request, env);
        if (request.method === "GET") return await handleHistoryGet(request, env);
        return json(405, { error: "method_not_allowed" });
      }

      if (pathname === "/changes" || pathname === "/clipboard" || pathname.startsWith(BLOB_PREFIX)) {
        const auth = checkAuth(request, env);
        if (auth === null) return json(503, { error: "token_not_configured" });
        if (auth === false) return json(401, { error: "unauthorized" });

        if (pathname.startsWith(BLOB_PREFIX)) {
          return await handleBlob(request, env, pathname.slice(BLOB_PREFIX.length));
        }
        if (pathname === "/changes" && request.method === "GET") return await handleChanges(env, ctx);
        if (pathname === "/clipboard" && request.method === "POST") return await handleClipboardPost(request, env, ctx);
        if (pathname === "/clipboard" && request.method === "GET") return await handleClipboardGet(request, env);
        return json(405, { error: "method_not_allowed" });
      }

      return json(404, { error: "not_found" });
    } catch (err) {
      // トークンなど機微な値が混ざらないよう、メッセージのみログに残す。
      console.error(err instanceof Error ? err.message : String(err));
      return json(500, { error: "internal" });
    }
  },
};
