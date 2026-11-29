"""
ユーザー辞書の取り込み・書き出しモジュール（純ロジック）

辞書（settings.yaml の replacements。各要素 {"from", "to", "enabled"}）を、
「聞き取られた表記 → 直したい表記」の 1 行 1 件のテキストと行き来させる。
AI（Claude・ChatGPT 等）が返した答えをそのまま貼れるよう、箇条書きの飾り・番号・
囲みの記号・Markdown の表もある程度読む。

UI（取り込みダイアログ）から独立させ、Mac 版と同じ仕様書（2-1〜2-4）どおりの挙動を
ユニットテストで固定するためにここへ分けている。通信・ファイル書き込みはしない。
"""

import re
import unicodedata
from dataclasses import dataclass
from typing import Dict, List, Optional, Sequence, Tuple

# 区切りの候補。行の中で「最初に現れた」ものを区切りにする（タブも区切り）
_SEPARATORS = ("→", "->", "=>", "⇒", "\t")

# 書き出しの先頭行（そのまま取り込むと「#」で始まる行として無視される）
EXPORT_HEADER = "# voicekey ユーザー辞書（聞き取られた表記 → 直したい表記）"
# 書き出しファイルの既定名
EXPORT_FILE_NAME = "voicekey-dictionary.txt"
# 取り込みでファイルから読む上限（これを超えるファイルは読まない）
MAX_FILE_BYTES = 1024 * 1024

# 行頭の飾り。箇条書きの記号 → 番号の順に 1 つずつ取る（「- 1. ボイスキー → voicekey」も読む。Mac 版と同じ 2 段）
_BULLET = re.compile(r"^(?:[-*•]\s+|・\s*)")
_NUMBER = re.compile(r"^\d+[.)]\s+")
# 表の罫線だけの行に使われる文字（| --- | :---: | のような行。先頭の | が無い形も AI は出す）
_TABLE_RULE_CHARS = frozenset("|-: \t")
# コードフェンスだけの行（```、````、```text のように言語名が付いたものも。言語名は英数字まで）
_FENCE = re.compile(r"^`{3,}[A-Za-z0-9_+\-]*$")

# 全体を囲む記号（開き, 閉じ）。1 重だけ取る。「**」は「*」より先に見る必要は無いが、長い方から並べておく
_QUOTES = (("**", "**"), ("「", "」"), ("『", "』"), ("`", "`"), ('"', '"'), ("'", "'"))

# 表の見出し行とみなすセルの文字（大小無視）
_HEADER_WORDS = {"聞き取られた表記", "直したい表記", "変換元", "変換先", "from", "to", "誤", "正"}

# 候補の状態
STATUS_NEW = "new"
STATUS_OVERWRITE = "overwrite"
STATUS_REGISTERED = "registered"
STATUS_SAME = "same"

# 注記（仕様書 2-2 の固定文言。Mac 版と同じ文）
NOTE_REGISTERED = "登録済みです。"
NOTE_SAME = "変換元と変換先が同じです。"
NOTE_SHORT = "短い語です。別の言葉の一部まで置き換えることがあります。"

# これ以下の文字数（書記素）の変換元は、部分一致で他の語を巻き込みやすいので既定で選ばない
SHORT_SOURCE_LENGTH = 2


def overwrite_note(current_to: str) -> str:
    """
    上書きになる候補の注記を返す（仕様書 2-2 の固定文言）。

    Args:
        current_to: いま辞書にある置き換え先

    Returns:
        注記の文
    """
    return f"いまは「{current_to}」に置き換えています。取り込むと上書きします。"


@dataclass(frozen=True)
class ParseResult:
    """
    取り込みテキストを読んだ結果。

    Attributes:
        pairs: 読めた (変換元, 変換先) の並び（同じ変換元は後の行だけ残す）
        unreadable: 読めなかった行の数（区切りが無い・変換元が空・表のセル数が合わない）
    """

    pairs: Tuple[Tuple[str, str], ...]
    unreadable: int


@dataclass(frozen=True)
class Candidate:
    """
    取り込み候補 1 件（既存の辞書と突き合わせた後）。

    Attributes:
        source: 変換元（聞き取られた表記）
        target: 変換先（直したい表記。空ならその語を消すルール）
        status: STATUS_NEW / STATUS_OVERWRITE / STATUS_REGISTERED / STATUS_SAME
        checked: 既定でチェックを入れるか
        selectable: 選べるか（登録済み・同じ文字は選べない）
        note: 画面に出す注記（無ければ空）
    """

    source: str
    target: str
    status: str
    checked: bool
    selectable: bool
    note: str


def grapheme_length(text: str) -> int:
    """
    見た目の 1 文字（書記素）で数えた長さを返す。

    標準ライブラリだけで数えるための近似。結合文字（濁点の結合形・アクセント）・異体字セレクタ・
    肌の色の修飾・ゼロ幅接合子（ZWJ）でつないだ絵文字・国旗（地域指示子 2 つ）を 1 文字に数える。
    Mac 版（Swift の String.count）と短い語の判定がずれないようにするため。

    Args:
        text: 数える文字列

    Returns:
        書記素の数
    """
    count = 0
    join_next = False  # 直前が ZWJ なら次の文字は同じ書記素
    regional = 0  # 連続した地域指示子の数（2 つで 1 つの国旗）
    for ch in text:
        code = ord(ch)
        if code == 0x200D:
            join_next = True
            continue
        if join_next:
            join_next = False
            continue
        if (
            unicodedata.combining(ch)
            or 0xFE00 <= code <= 0xFE0F
            or 0xE0100 <= code <= 0xE01EF
            or 0x1F3FB <= code <= 0x1F3FF
        ):
            continue
        if 0x1F1E6 <= code <= 0x1F1FF:
            regional += 1
            if regional % 2 == 0:
                continue
        else:
            regional = 0
        count += 1
    return count


def _unquote(value: str) -> str:
    """
    全体を囲む記号を 1 重だけ取る（「ボイスキー」→ ボイスキー）。

    囲みを外した後の前後の空白も取る（「" " → voicekey」を、空白 1 つの変換元として読まないため。
    空白だけの変換元を辞書に入れると、文中の空白がすべて置き換わる）。
    """
    for opening, closing in _QUOTES:
        if len(value) >= len(opening) + len(closing) and value.startswith(opening) and value.endswith(closing):
            return value[len(opening):len(value) - len(closing)].strip()
    return value


def _is_table_rule(line: str) -> bool:
    """表の罫線だけの行か（`-` と `|` を含み、`|` `-` `:` 空白だけでできている）。"""
    return "-" in line and "|" in line and all(ch in _TABLE_RULE_CHARS for ch in line)


def _split_pair(line: str) -> Optional[Tuple[str, str]]:
    """
    1 行を最初に現れた区切りで (変換元, 変換先) に分ける。

    Returns:
        区切りが無ければ None
    """
    best: Optional[Tuple[int, str]] = None
    for sep in _SEPARATORS:
        index = line.find(sep)
        if index >= 0 and (best is None or index < best[0]):
            best = (index, sep)
    if best is None:
        return None
    index, sep = best
    return line[:index].strip(), line[index + len(sep):].strip()


def _table_cells(line: str) -> List[str]:
    """Markdown の表の行をセルに分ける（両端の | を外して | で区切る）。"""
    inner = line
    if inner.startswith("|"):
        inner = inner[1:]
    if inner.endswith("|"):
        inner = inner[:-1]
    return [cell.strip() for cell in inner.split("|")]


def parse(text: str) -> ParseResult:
    """
    取り込みテキストを読む（仕様書 2-1）。

    1 行 1 件「聞き取られた表記 → 直したい表記」。空行・# で始まる行・表の罫線・
    コードフェンスは無視する。行頭の飾り（- * ・ • 1. 1)）と、値全体の囲み（` " ' 「」 『』 **）を
    1 重だけ取る。Markdown の表の 2 セルの行も読む（見出し行は無視）。

    Args:
        text: 貼り付けられた・ファイルから読んだテキスト

    Returns:
        読めた組と、読めなかった行の数
    """
    pairs: Dict[str, str] = {}
    unreadable = 0
    for raw_line in text.lstrip("﻿").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or _FENCE.match(line) or _is_table_rule(line):
            continue
        if line.startswith("|"):
            cells = [_unquote(cell) for cell in _table_cells(line)]
            if len(cells) != 2:
                unreadable += 1
                continue
            if any(cell.strip().lower() in _HEADER_WORDS for cell in cells):
                continue  # 見出し行
            source, target = cells
        else:
            line = _NUMBER.sub("", _BULLET.sub("", line, count=1), count=1)
            split = _split_pair(line)
            if split is None:
                unreadable += 1
                continue
            source, target = (_unquote(value) for value in split)
            # AI は答えの冒頭に書式の見本「聞き取られた表記 → 直したい表記」を復唱しがち。
            # 両側とも見出し語の行は候補にしない（読めなかった行にも数えない）
            if source.lower() in _HEADER_WORDS and target.lower() in _HEADER_WORDS:
                continue
        if not source:
            unreadable += 1
            continue
        # 同じ変換元は後の行を採用する（並びも後の行の位置にする）
        pairs.pop(source, None)
        pairs[source] = target
    return ParseResult(tuple(pairs.items()), unreadable)


def _first_rule_indexes(rules: Sequence[dict]) -> Dict[str, int]:
    """
    変換元 → 辞書の中で最初に出てくる行の位置の表を作る（重複していれば上の行＝先に当たる行）。

    候補ごとに辞書を先頭から探し直すと、件数の多い取り込みで件数の 2 乗の時間がかかるので表にして引く。
    照合は文字どおり（前後の空白も含める。置き換えの本体が変換元をそのまま探すため。Mac 版と同じ）。
    """
    indexes: Dict[str, int] = {}
    for index, rule in enumerate(rules):
        if isinstance(rule, dict):
            indexes.setdefault(str(rule.get("from", "")), index)
    return indexes


def classify(pairs: Sequence[Tuple[str, str]], rules: Sequence[dict]) -> List[Candidate]:
    """
    読めた組を既存の辞書と突き合わせ、状態・既定のチェック・注記を付ける（仕様書 2-2）。

    Args:
        pairs: parse() が返した (変換元, 変換先) の並び
        rules: いまの辞書（replacements）

    Returns:
        候補の並び（pairs と同じ順）
    """
    candidates: List[Candidate] = []
    indexes = _first_rule_indexes(rules)
    for source, target in pairs:
        if source == target:
            candidates.append(Candidate(source, target, STATUS_SAME, False, False, NOTE_SAME))
            continue
        index = indexes.get(source, -1)
        if index < 0:
            status, note = STATUS_NEW, ""
        else:
            current = str(rules[index].get("to", ""))
            if current == target:
                candidates.append(
                    Candidate(source, target, STATUS_REGISTERED, False, False, NOTE_REGISTERED)
                )
                continue
            status, note = STATUS_OVERWRITE, overwrite_note(current)
        checked = True
        if grapheme_length(source) <= SHORT_SOURCE_LENGTH:
            # 部分一致で別の語の一部まで置き換えやすい。選べるが既定では外しておく
            checked = False
            note = f"{note} {NOTE_SHORT}" if note else NOTE_SHORT
        candidates.append(Candidate(source, target, status, checked, True, note))
    return candidates


def apply(rules: Sequence[dict], selected: Sequence[Candidate]) -> List[dict]:
    """
    チェックされた候補を辞書へ反映した新しい一覧を返す（元の一覧は変えない）。

    新規は末尾に有効で足し、上書きは変換元が同じ最初の行の変換先を置き換えて有効にする。
    登録済み・同じ文字の候補は渡されても無視する。

    Args:
        rules: いまの辞書
        selected: 取り込む候補

    Returns:
        反映後の辞書（各要素は {"from", "to", "enabled"}）
    """
    result = [dict(rule) for rule in rules if isinstance(rule, dict)]
    indexes = _first_rule_indexes(result)
    for candidate in selected:
        if candidate.status not in (STATUS_NEW, STATUS_OVERWRITE):
            continue
        # 上書きは既存の行を直す。新規でも、同じ変換元の行がもうあればそれを直す（重複行を作らない）
        index = indexes.get(candidate.source, -1)
        if index >= 0:
            result[index]["to"] = candidate.target
            result[index]["enabled"] = True
        else:
            indexes[candidate.source] = len(result)
            result.append({"from": candidate.source, "to": candidate.target, "enabled": True})
    return result


def export_text(rules: Sequence[dict]) -> str:
    """
    辞書を取り込みと同じ書式のテキストにする（仕様書 2-4）。

    先頭に見出しの 1 行、続けて登録順に「from → to」を 1 行ずつ。無効の行は行頭に「# 」を付ける
    （取り込むと無視される）。変換元が空の行は書かない。

    Args:
        rules: いまの辞書

    Returns:
        書き出すテキスト（末尾は改行）
    """
    lines = [EXPORT_HEADER]
    for rule in rules:
        if not isinstance(rule, dict):
            continue
        source = str(rule.get("from", ""))
        if not source:
            continue
        prefix = "" if rule.get("enabled", True) else "# "
        lines.append(f"{prefix}{source} → {rule.get('to', '')}".rstrip())
    return "\n".join(lines) + "\n"


def export_count(rules: Sequence[dict]) -> int:
    """
    書き出しに載る件数（変換元が空でない行。無効の行も「# 」付きで載るので数える）。

    Args:
        rules: いまの辞書
    """
    return sum(1 for rule in rules if isinstance(rule, dict) and str(rule.get("from", "")))


def export_copied_message(count: int) -> str:
    """書き出しをコピーしたときの知らせ（Mac 版と同じ固定文言）。"""
    return f"辞書 {count} 件をコピーしました。"


def export_saved_message(count: int) -> str:
    """書き出しをファイルに保存したときの知らせ（Mac 版と同じ固定文言）。"""
    return f"辞書 {count} 件を保存しました。"


# 書き出しをファイルに保存できなかったときの知らせ（Mac 版と同じ固定文言）
EXPORT_FAILED_MESSAGE = "保存できませんでした。保存先を変えて試してください。"
# ファイルから読めなかったときの知らせ（Mac 版と同じ固定文言）
READ_FAILED_MESSAGE = "読めませんでした（UTF-8 のテキストで 1MB 以下のファイルだけ読めます）。"


def summary_text(candidate_count: int, selected_count: int, unreadable: int) -> str:
    """
    候補一覧の下に出す集計の 1 行（仕様書 2-3 の固定文言）。

    Args:
        candidate_count: 候補の数
        selected_count: チェックされている数
        unreadable: 読めなかった行の数
    """
    return f"候補 {candidate_count} 件（選択 {selected_count} 件）・読めなかった行 {unreadable} 行"


def import_button_label(selected_count: int) -> str:
    """取り込みボタンの文字（仕様書 2-3 の固定文言）。"""
    return f"{selected_count} 件を取り込む"


def decode_file(data: bytes) -> Optional[str]:
    """
    ファイルから読んだ中身をテキストにする（1MB 超・UTF-8 で読めないものは None）。

    Args:
        data: ファイルの中身

    Returns:
        テキスト。読まないときは None
    """
    if len(data) > MAX_FILE_BYTES:
        return None
    try:
        return data.decode("utf-8-sig")
    except UnicodeDecodeError:
        return None
