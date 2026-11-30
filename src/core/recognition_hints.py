"""
辞書の言葉を認識エンジンへ渡す単語リストにするモジュール

辞書の置き換えは、聞き間違えた後で文字を直す仕組み。こちらはその手前で、変換先の言葉を
ヒントとして渡し、エンジンが最初からその言葉として聞き取りやすくする（2026-12-01 本人指示）。
渡せるのは Soniox（context.terms）・OpenAI（gpt-transcribe の keywords[]）・Groq（prompt）だけ。
通信の往復は増えない。Soniox と OpenAI は渡した言葉の分だけ料金がかかるので、
設定のスイッチ（recognition_hints_enabled）は既定でオフにしてある（オンにするのは本人）。
規則は Mac 版 RecognitionHints.swift と同じ（片方だけ変えない）。
"""

import unicodedata
from typing import Iterable, List, Sequence

# 1 語の長さの上限。文や長い言い回しはヒントに向かない（Soniox の文書も文を入れないよう書いている）
MAX_TERM_LENGTH = 40
# Groq の prompt の上限（UTF-8 のバイト数）。1 バイトでも超えると HTTP 400 で認識ごと失敗する
# （2026-12-01 実測。896 は通り 897 は「prompt length must be 896 characters or fewer」）
GROQ_PROMPT_BYTE_LIMIT = 896
# Soniox の context は 8,000 トークンまで（超えると invalid_request で認識ごと失敗する）。
# 1 トークンは 1 バイト以上なので、スロットのプロンプトと合わせたバイト数で余裕を持って止める
SONIOX_CONTEXT_BYTE_LIMIT = 6000
# OpenAI の keywords[] に入れる合計の上限（UTF-8 のバイト数）。件数・長さの上限は公式の文書に
# 書かれていない（2026-12-01 確認）ので、料金と失敗を避けるため控えめに止める
OPENAI_KEYWORD_BYTE_LIMIT = 2000
# 1 語ごとに上乗せして数えるバイト数（Soniox・OpenAI）。送るときは語のほかに区切りや欄の分が付くので、
# 1〜2 文字の短い語が大量に並んでも件数が膨らんで上限を超えないようにする
PER_TERM_OVERHEAD_BYTES = 4

# 単語リストを渡せるエンジンの id
_SUPPORTED_ENGINES = ("soniox", "openai", "groq")
# 言葉を並べるときの区切り
_SEPARATOR = "、"
# 改行として扱う文字（OpenAI は改行を含む言葉があると要求ごと拒否する）
_NEWLINES = "\n\r\x0b\x0c\x85\u2028\u2029"


def _size(text: str) -> int:
    """UTF-8 にしたときのバイト数。"""
    return len(text.encode("utf-8"))


def supports(engine_id: str) -> bool:
    """単語リストを渡せるエンジンかを返す。"""
    return engine_id in _SUPPORTED_ENGINES


def is_usable(term: str) -> bool:
    """
    ヒントとして渡してよい言葉かを返す。

    空（その語を消す行）・長い文・文字を含まないもの（数字や記号だけ）・アドレスの類は渡さない。
    改行やタブなどの制御文字を含む言葉も渡さない（エンジンが要求ごと拒否すると認識そのものが失敗する）。
    """
    if not term or len(term) > MAX_TERM_LENGTH:
        return False
    if not any(ch.isalpha() for ch in term):
        return False
    if any(ch in _NEWLINES or unicodedata.category(ch) == "Cc" for ch in term):
        return False
    return not any(mark in term for mark in ("@", "://", "<", ">"))


def terms(rules: Iterable) -> List[str]:
    """
    辞書から、エンジンへ渡す言葉を取り出す（有効な行の変換先。上から順・重複なし）。

    Args:
        rules: 辞書（settings.yaml の replacements）

    Returns:
        渡す言葉の一覧
    """
    result: List[str] = []
    seen = set()
    for rule in rules or []:
        # 置き換えの本体（app._apply_replacements）と同じ条件の行だけを使う。
        # 設定ファイルが手編集されていても落ちないよう型を緩く扱う
        if not isinstance(rule, dict) or not rule.get("enabled", True) or not rule.get("from", ""):
            continue
        target = rule.get("to", "")
        if not isinstance(target, str):
            continue
        term = target.strip()
        if not is_usable(term) or term in seen:
            continue
        seen.add(term)
        result.append(term)
    return result


def fitting(words: Sequence[str], byte_budget: int, separator_bytes: int = 0) -> List[str]:
    """上から順に、合計が上限に収まるところまでを返す（1 語ごとに区切りのぶんも数える）。"""
    used = 0
    result: List[str] = []
    for word in words:
        cost = _size(word) + (separator_bytes if result else 0)
        if used + cost > byte_budget:
            break
        used += cost
        result.append(word)
    return result


def appending(words: Sequence[str], base: str, byte_limit: int) -> str:
    """文の後ろに言葉を「、」区切りで足す。合計が上限を超える手前で止める（1 語も入らなければ元の文のまま）。"""
    lead = " " if base else ""
    budget = byte_limit - _size(base) - _size(lead)
    fitted = fitting(words, budget, _size(_SEPARATOR))
    return base + lead + _SEPARATOR.join(fitted) if fitted else base


def truncated(text: str, byte_limit: int) -> str:
    """上限のバイト数に収まるよう、文字の切れ目で後ろを切る。"""
    if _size(text) <= byte_limit:
        return text
    # 多バイト文字の途中で切れた端は捨てる
    return text.encode("utf-8")[:byte_limit].decode("utf-8", errors="ignore")


def soniox_terms(words: Sequence[str], prompt: str) -> List[str]:
    """Soniox の context.terms に入れる言葉（スロットのプロンプトと合わせて上限に収まる分だけ）。"""
    return fitting(words, SONIOX_CONTEXT_BYTE_LIMIT - _size(prompt), PER_TERM_OVERHEAD_BYTES)


def openai_keywords(words: Sequence[str]) -> List[str]:
    """OpenAI（gpt-transcribe）の keywords[] に入れる言葉。"""
    return fitting(words, OPENAI_KEYWORD_BYTE_LIMIT, PER_TERM_OVERHEAD_BYTES)
