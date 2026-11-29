"""
「AI に提案をもらう」の依頼文を組み立てるモジュール（純ロジック）

音声入力の履歴（認識の原文 raw があれば添える）と、いまの辞書から、Claude や ChatGPT に
貼るための依頼文を作る。AI の答えは辞書の取り込み（dictionary_import）にそのまま貼れる形を頼む。

ここは文字列を組み立てるだけで、通信もクリップボードへの書き込みもしない（UI 層が行う）。
文言・件数の数え方は Mac 版と同じ仕様書（3-2）どおり。
"""

import re
from typing import Sequence, Tuple

from .dictionary_import import grapheme_length

# 依頼文全体の上限（文字）。AI のチャット欄に一度に貼れる長さに収めるため
MAX_CHARACTERS = 30_000

# 辞書が 1 件も無いときに差し込む文字
_EMPTY_DICTIONARY = "（まだありません）"

# 依頼文（仕様書 3-2 の固定文言。{dictionary} と {history} を差し込む）
_TEMPLATE = (
    "これは音声入力アプリ voicekey の入力履歴です。音声認識の聞き間違いを見つけて、"
    "ユーザー辞書（置き換えルール）に足すとよい候補を提案してください。\n"
    "\n"
    "やること:\n"
    "- 履歴を読み、文脈から聞き間違い・誤変換だと判断できる語を探す"
    "（固有名詞・製品名・専門用語・人名・英単語がカタカナや別の漢字になったもの など）\n"
    "- 同じ間違いが 2 回以上出ているもの、または 1 回でも明らかなものだけを挙げる。自信が無いものは挙げない\n"
    "- 「聞き取られた表記」には、履歴に実際に出てくる文字列をそのまま使う\n"
    "- 置き換えは部分一致で行われる。別の言葉の一部に当たらないよう、"
    "「聞き取られた表記」は 3 文字以上で、その間違いにしか出てこない長さにする\n"
    "- すでに辞書にあるものは挙げない\n"
    "- 「認識」と「入力」が両方ある項目は、「認識」が音声認識そのまま、「入力」が整形したあと実際に入力された文\n"
    "\n"
    "答えの形（この形だけで答える。1 行に 1 件。補足は「#」で始まる行に書く）:\n"
    "聞き取られた表記 → 直したい表記\n"
    "\n"
    "いまの辞書:\n"
    "{dictionary}\n"
    "\n"
    "履歴（新しい順）:\n"
    "{history}"
)

# 成功・履歴なしのときに出す知らせ（仕様書 3-2 の固定文言）
EMPTY_MESSAGE = "履歴がまだありません。音声入力をしばらく使ってから試してください。"
# 常時出す説明（仕様書 3-2 の固定文言）
EXPLANATION = (
    "音声入力の履歴をまとめてコピーします。AI に貼ると、よくある聞き間違いを辞書の形で提案してくれます。"
    "履歴の中身がその AI に送られます。"
)


def copied_message(count: int) -> str:
    """コピーできたときの知らせ（仕様書 3-2 の固定文言）。"""
    return f"履歴 {count} 件をコピーしました。Claude や ChatGPT に貼り、返ってきた答えを「取り込み」に貼ってください。"


def _one_line(text: str) -> str:
    """本文中の改行（続く改行もまとめて）を空白 1 つにする（1 件 1 項目の形を崩さないため）。"""
    return re.sub(r"[\r\n]+", " ", text)


def _format_item(number: int, item: dict) -> str:
    """
    履歴 1 件を依頼文の書き方にする。

    Args:
        number: 1 から始まる通し番号
        item: 履歴の 1 件（"text" と任意の "raw"）
    """
    text = _one_line(str(item.get("text", "")))
    raw = item.get("raw")
    if raw:
        return f"{number}. 認識: {_one_line(str(raw))}\n   入力: {text}"
    return f"{number}. {text}"


def _dictionary_text(rules: Sequence[dict]) -> str:
    """有効な辞書の行だけを「from → to」で並べる（無ければ「（まだありません）」）。"""
    lines = [
        f"{rule.get('from', '')} → {rule.get('to', '')}"
        for rule in rules
        if isinstance(rule, dict) and rule.get("enabled", True) and rule.get("from")
    ]
    return "\n".join(lines) if lines else _EMPTY_DICTIONARY


def build_request(
    history: Sequence[dict], rules: Sequence[dict], max_characters: int = MAX_CHARACTERS
) -> Tuple[str, int]:
    """
    AI へ貼る依頼文を組み立てる（仕様書 3-2）。

    履歴は新しい順のまま、全体が上限を超えない所まで新しい方から入れる。1 件が途中で
    切れないよう、入らない件が出たらそこから先（それより古い件）は入れない。
    文字数は見た目の 1 文字（書記素）で数える（Mac 版の String.count と揃える）。

    Args:
        history: 自端末の履歴（新しい順。各要素は "text" と任意の "raw"）
        rules: いまの辞書（replacements）
        max_characters: 全体の上限

    Returns:
        (依頼文, 入れた履歴の件数)。件数が 0 なら依頼文は使わない（コピーしない）
    """
    # 履歴は末尾に差し込む。辞書の中身に「{history}」の文字があっても巻き込まないよう、先に切り分ける
    head = _TEMPLATE.split("{history}")[0].replace("{dictionary}", _dictionary_text(rules))
    used = grapheme_length(head)
    entries = []
    for item in history:
        if not str(item.get("text", "")).strip():
            continue
        entry = _format_item(len(entries) + 1, item)
        # 2 件目からは前の件との間の改行 1 つぶんも数える
        cost = grapheme_length(entry) + (1 if entries else 0)
        if used + cost > max_characters:
            break
        entries.append(entry)
        used += cost
    if not entries:
        return "", 0
    return head + "\n".join(entries), len(entries)
