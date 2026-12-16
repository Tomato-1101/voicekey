"""
整形の指示文（既定のプロンプト）の出来を見本で確かめるスクリプト。

`format_style_cases.json` の見本（話し言葉の文字起こし）を、アプリと同じ送り方
（`src/core/text_formatter.build_request_body`）で Groq に 1 件ずつ送り、整形結果をファイルへ書く。
合否は自動で付けない（見出し・箇条書き・口調は目で読んで判断する）。

使い方:
    python benchmark/format_style_bench.py <出力ファイル> [モデル] [見本の id をカンマ区切り] [指示文ファイル]

    指示文ファイルを省くと、いまの既定の指示（DEFAULT_FORMAT_PROMPT）で送る。

注意（Groq の無料枠）:
    qwen/qwen3.8-27b は入力が毎分 8000 トークン・1 日 100 回（2026-12-16 に応答ヘッダーで確認。12-12 までは
    1 日 1000 回だった。使った分は約 14 分に 1 回ずつ戻る）。指示文つきの 1 回が約 1650 トークン。
    使い切るとその日はアプリの整形も失敗して原文のまま貼られる（2026-12-11 に実際に使い切った）。
    まわす前に本数を数え、本人が毎日使う分（2〜14 回）を残すこと。見本 26 本の通しは 1 日に 1 回まで。
    送信間隔は FORMAT_INTERVAL=14 にする（既定の 9 秒だと毎分の上限に当たる）。
    鍵は環境変数 GROQ_API_KEY → 中央 Keychain の順に読み、値は表示しない。
"""
import json
import os
import pathlib
import subprocess
import sys
import time

import httpx

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
from src.core.text_formatter import build_request_body  # noqa: E402

# 毎分の入力上限（7000 トークン）に当たらない送信間隔（1 回 約 1000 トークン）。
# 指示文が長い案を試す時は環境変数 FORMAT_INTERVAL で延ばす
INTERVAL_SEC = int(os.environ.get("FORMAT_INTERVAL", "9"))
ENDPOINT = "https://api.groq.com/openai/v1/chat/completions"


def load_key() -> str:
    """Groq の鍵を環境変数 → 中央 Keychain の順に読む（値は表示しない）。"""
    key = os.environ.get("GROQ_API_KEY", "").strip()
    if key:
        return key
    done = subprocess.run(
        ["/usr/bin/security", "find-generic-password", "-s", "GROQ_API_KEY", "-a", "shared", "-w"],
        capture_output=True, text=True,
    )
    return done.stdout.strip()


def main() -> int:
    """見本を順に送り、結果を出力ファイルへ書く。"""
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    out_path = sys.argv[1]
    model = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else "qwen/qwen3.8-27b"
    only = set(sys.argv[3].split(",")) if len(sys.argv) > 3 and sys.argv[3] else None
    prompt = pathlib.Path(sys.argv[4]).read_text(encoding="utf-8").strip() if len(sys.argv) > 4 else ""
    key = load_key()
    if not key:
        print("GROQ_API_KEY が見つかりません")
        return 1
    # 見本ファイルは環境変数 FORMAT_CASES で差し替えられる（試作中の見本を別の場所に置くため）
    cases_path = os.environ.get("FORMAT_CASES") or str(pathlib.Path(__file__).parent / "format_style_cases.json")
    cases = json.loads(pathlib.Path(cases_path).read_text(encoding="utf-8"))
    cases = [c for c in cases if not only or c["id"] in only]
    print(f"{len(cases)} 本を送ります（入力 約 {len(cases) * 1000} トークン・約 {len(cases) * INTERVAL_SEC} 秒）")
    with open(out_path, "w", encoding="utf-8") as out:
        for case in cases:
            body = build_request_body(case["t"], model, prompt)
            started = time.perf_counter()
            resp = httpx.post(ENDPOINT, headers={"Authorization": f"Bearer {key}"}, json=body, timeout=30)
            ms = int((time.perf_counter() - started) * 1000)
            if resp.status_code == 429:
                # 再試行しない（1 日の上限に当たっていると、待っても通らず枠だけ削る）。残りは送らずに終える
                out.write(f"=== {case['id']}  [HTTP 429] {resp.text[:300]}\n")
                print("429（回数の上限）。残りは送らずに終えます")
                return 1
            if resp.status_code != 200:
                result, usage = f"[HTTP {resp.status_code}] {resp.text[:200]}", {}
            else:
                data = resp.json()
                result = data["choices"][0]["message"]["content"].strip()
                usage = data.get("usage", {})
                if data["choices"][0].get("finish_reason") == "length":
                    result += "\n[途中で切れた]"
            out.write(
                f"=== {case['id']}  {ms}ms  in={usage.get('prompt_tokens')} out={usage.get('completion_tokens')}\n"
                f"原文: {case['t']}\n整形:\n{result}\n\n"
            )
            out.flush()
            time.sleep(INTERVAL_SEC)
    print("done", out_path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
