"""
ユーザー辞書の取り込み・書き出し（src/core/dictionary_import.py）のテスト

仕様書 2-1（書式）・2-2（既存の辞書との突き合わせ）・2-4（書き出しと往復）の規則を固定する。
純ロジックだけを見るので、設定ファイル・クリップボード・ネットワークには触らない。
"""

import unittest

from src.core import dictionary_import as di


class TestParse(unittest.TestCase):
    """2-1: 取り込みテキストの読み方。"""

    def _pairs(self, text):
        return list(di.parse(text).pairs)

    def test_all_separators_and_tab(self):
        """→ -> => ⇒ とタブを区切りとして読み、前後の空白を取る。"""
        text = "a1 → b1\na2->b2\na3  =>  b3\na4⇒b4\na5\tb5"
        self.assertEqual(
            self._pairs(text),
            [("a1", "b1"), ("a2", "b2"), ("a3", "b3"), ("a4", "b4"), ("a5", "b5")],
        )

    def test_earliest_separator_wins(self):
        """行の中で最初に現れた区切りで分ける（後ろの区切りは変換先の一部）。"""
        self.assertEqual(self._pairs("x -> y → z"), [("x", "y → z")])
        self.assertEqual(self._pairs("x → y -> z"), [("x", "y -> z")])

    def test_ignored_lines(self):
        """空行・# の行・表の罫線・コードフェンスは無視し、読めなかった行にも数えない。"""
        text = "\n# メモ\n```\n```text\n|---|---|\n| :--- | ---: |\nボイスキー → voicekey\n```\n   \n"
        result = di.parse(text)
        self.assertEqual(result.pairs, (("ボイスキー", "voicekey"),))
        self.assertEqual(result.unreadable, 0)

    def test_leading_decoration_removed(self):
        """行頭の - * ・ • と番号（1. 1)）を取る。"""
        text = "- a → 1\n* b → 2\n・c → 3\n• d → 4\n1. e → 5\n12) f → 6"
        self.assertEqual(
            self._pairs(text),
            [("a", "1"), ("b", "2"), ("c", "3"), ("d", "4"), ("e", "5"), ("f", "6")],
        )

    def test_quotes_removed_once(self):
        """変換元・変換先それぞれ、全体の囲みを 1 重だけ取る。"""
        text = (
            "`ぼいす` → `voice`\n"
            '"あ1" → "b1"\n'
            "'あ2' → 'b2'\n"
            "「ボイスキー」 → 『voicekey』\n"
            "**クロード** → **Claude**\n"
            "「「二重」」 → x"
        )
        self.assertEqual(
            self._pairs(text),
            [
                ("ぼいす", "voice"),
                ("あ1", "b1"),
                ("あ2", "b2"),
                ("ボイスキー", "voicekey"),
                ("クロード", "Claude"),
                ("「二重」", "x"),
            ],
        )

    def test_markdown_table(self):
        """2 セルの表の行を読み、見出し行（大小無視）と罫線は無視する。"""
        text = (
            "| 聞き取られた表記 | 直したい表記 |\n"
            "|---|---|\n"
            "| ボイスキー | voicekey |\n"
            "| `クロード` | Claude |\n"
            "| FROM | TO |\n"
            "| 誤 | 正 |\n"
        )
        result = di.parse(text)
        self.assertEqual(result.pairs, (("ボイスキー", "voicekey"), ("クロード", "Claude")))
        self.assertEqual(result.unreadable, 0)

    def test_table_with_wrong_cell_count_is_unreadable(self):
        """セルが 2 つでない表の行は読めなかった行に数える。"""
        result = di.parse("| a | b | c |\n| a |\n| x | y |")
        self.assertEqual(result.pairs, (("x", "y"),))
        self.assertEqual(result.unreadable, 2)

    def test_unreadable_lines(self):
        """区切りが無い行・変換元が空の行は捨てて数だけ返す。"""
        result = di.parse("区切りなし\n → 先だけ\n「」 → x\nok → fine")
        self.assertEqual(result.pairs, (("ok", "fine"),))
        self.assertEqual(result.unreadable, 3)

    def test_format_example_line_is_skipped(self):
        """AI が復唱した書式の見本行は候補にも、読めなかった行にも数えない。"""
        result = di.parse(
            "聞き取られた表記 → 直したい表記\nボイスキー → voicekey\nfrom -> to"
        )
        self.assertEqual(result.pairs, (("ボイスキー", "voicekey"),))
        self.assertEqual(result.unreadable, 0)
        # 片側だけ見出し語なら普通の候補として読む
        self.assertEqual(di.parse("誤 → 語").pairs, (("誤", "語"),))

    def test_empty_target_is_allowed(self):
        """変換先が空でもよい（その語を消すルール）。"""
        self.assertEqual(self._pairs("えーと →\nあの → "), [("えーと", ""), ("あの", "")])

    def test_duplicate_source_uses_later_line(self):
        """同じ変換元が複数あれば後の行を採用する。"""
        self.assertEqual(self._pairs("a → 1\nb → 2\na → 3"), [("b", "2"), ("a", "3")])

    def test_parser_matches_mac(self):
        """Mac 版と読み方が食い違っていた形（2.7.0 の配布前レビュー）。Mac 側のテストにも同じ入力を置く。"""
        # 記号と番号が両方付いた行は、記号 → 番号の 2 段で取る
        self.assertEqual(self._pairs("- 1. a → 1\n* 2) b → 2"), [("a", "1"), ("b", "2")])
        # 先頭の | が無い罫線・間に空白のある罫線・バッククォート 4 個以上のフェンスは無視する
        result = di.parse("--- | ---\n| - - | - |\n````\n````markdown\nボイスキー → voicekey")
        self.assertEqual(result.pairs, (("ボイスキー", "voicekey"),))
        self.assertEqual(result.unreadable, 0)
        # フェンスの言語名は英数字まで（日本語が続く行はフェンスではない＝読めなかった行）
        self.assertEqual(di.parse("```メモ").unreadable, 1)
        # 囲みを外した後の前後の空白も取る
        self.assertEqual(self._pairs('" a " → 「 b 」\n| ` c ` | " d " |'), [("a", "b"), ("c", "d")])
        # 囲みの中が空白だけの変換元は読めなかった行（空白 1 つを置き換えるルールを作らない）
        result = di.parse('" " → voicekey\n| ` ` | x |')
        self.assertEqual(result.pairs, ())
        self.assertEqual(result.unreadable, 2)

    def test_many_lines(self):
        """行数が多くても読める（同じ変換元は後の行だけ・並びは後の行の位置）。"""
        lines = [f"語{i} → 先{i}" for i in range(50000)] + ["語0 → 上書き"]
        pairs = di.parse("\n".join(lines)).pairs
        self.assertEqual(len(pairs), 50000)
        self.assertEqual(pairs[0], ("語1", "先1"))
        self.assertEqual(pairs[-1], ("語0", "上書き"))

    def test_bom_and_crlf(self):
        """ファイル先頭の BOM と CRLF の改行でも読める。"""
        self.assertEqual(self._pairs("﻿a → 1\r\nb → 2\r\n"), [("a", "1"), ("b", "2")])


class TestClassify(unittest.TestCase):
    """2-2: 既存の辞書との突き合わせ。"""

    RULES = [
        {"from": "ボイスキー", "to": "voicekey", "enabled": True},
        {"from": "クロード", "to": "Claude", "enabled": False},
    ]

    def test_four_statuses(self):
        """新規・上書き・登録済み・同じ文字の状態・既定のチェック・注記。"""
        pairs = [
            ("ジェミニ", "Gemini"),
            ("クロード", "Claude Code"),
            ("ボイスキー", "voicekey"),
            ("API", "API"),
        ]
        new, overwrite, registered, same = di.classify(pairs, self.RULES)

        self.assertEqual((new.status, new.checked, new.selectable, new.note), (di.STATUS_NEW, True, True, ""))
        self.assertEqual(overwrite.status, di.STATUS_OVERWRITE)
        self.assertTrue(overwrite.checked and overwrite.selectable)
        self.assertEqual(overwrite.note, "いまは「Claude」に置き換えています。取り込むと上書きします。")
        self.assertEqual(
            (registered.status, registered.checked, registered.selectable, registered.note),
            (di.STATUS_REGISTERED, False, False, "登録済みです。"),
        )
        self.assertEqual(
            (same.status, same.checked, same.selectable, same.note),
            (di.STATUS_SAME, False, False, "変換元と変換先が同じです。"),
        )

    def test_existing_rule_is_matched_exactly(self):
        """既存の行とは文字どおりに照合する（前後に空白のある行は別のルール。Mac 版と同じ）。"""
        rules = [{"from": " foo ", "to": "x", "enabled": True}]
        candidates = di.classify([("foo", "bar")], rules)
        self.assertEqual(candidates[0].status, di.STATUS_NEW)
        self.assertEqual(
            di.apply(rules, candidates),
            [{"from": " foo ", "to": "x", "enabled": True}, {"from": "foo", "to": "bar", "enabled": True}],
        )

    def test_duplicate_existing_rules_use_first_line(self):
        """辞書に同じ変換元が重なっていれば上の行と突き合わせ、取り込みも上の行を直す。"""
        rules = [
            {"from": "ボイスキー", "to": "1", "enabled": False},
            {"from": "ボイスキー", "to": "2", "enabled": True},
        ]
        candidates = di.classify([("ボイスキー", "3")], rules)
        self.assertEqual(candidates[0].status, di.STATUS_OVERWRITE)
        self.assertEqual(candidates[0].note, di.overwrite_note("1"))
        self.assertEqual(
            di.apply(rules, candidates),
            [
                {"from": "ボイスキー", "to": "3", "enabled": True},
                {"from": "ボイスキー", "to": "2", "enabled": True},
            ],
        )

    def test_short_source_is_unchecked_but_selectable(self):
        """2 文字以下の新規・上書きは既定で外し、短い語の注記を出す（選ぶことはできる）。"""
        rules = [{"from": "あい", "to": "x", "enabled": True}]
        new, overwrite, three = di.classify([("ai", "AI"), ("あい", "愛"), ("あいう", "y")], rules)
        self.assertEqual((new.checked, new.selectable), (False, True))
        self.assertEqual(new.note, "短い語です。別の言葉の一部まで置き換えることがあります。")
        self.assertEqual((overwrite.checked, overwrite.selectable), (False, True))
        self.assertEqual(
            overwrite.note,
            "いまは「x」に置き換えています。取り込むと上書きします。 短い語です。別の言葉の一部まで置き換えることがあります。",
        )
        self.assertTrue(three.checked)
        self.assertEqual(three.note, "")

    def test_short_is_counted_by_grapheme(self):
        """文字数は書記素で数える（結合文字・絵文字の合成・国旗は 1 文字）。"""
        self.assertEqual(di.grapheme_length("がぎ"), 2)  # 結合濁点
        self.assertEqual(di.grapheme_length("👨‍👩‍👧"), 1)  # ZWJ の家族
        self.assertEqual(di.grapheme_length("🇯🇵🇺🇸"), 2)  # 国旗 2 つ
        self.assertEqual(di.grapheme_length("👍🏽"), 1)  # 肌の色
        # Python の len では 5 だが見た目は 2 文字 → 短い語として扱う
        (candidate,) = di.classify([("👨‍👩‍👧が", "家族が")], [])
        self.assertFalse(candidate.checked)


class TestApply(unittest.TestCase):
    """2-2: 取り込みの適用。"""

    def test_new_is_appended_and_overwrite_replaces(self):
        """新規は末尾に有効で足し、上書きは既存行の変換先を置き換えて有効にする。元の一覧は変えない。"""
        rules = [
            {"from": "クロード", "to": "Claude", "enabled": False},
            {"from": "ボイスキー", "to": "voicekey", "enabled": True},
        ]
        candidates = di.classify(
            [("クロード", "Claude Code"), ("ジェミニ", "Gemini"), ("ボイスキー", "voicekey")], rules
        )
        result = di.apply(rules, candidates)
        self.assertEqual(
            result,
            [
                {"from": "クロード", "to": "Claude Code", "enabled": True},
                {"from": "ボイスキー", "to": "voicekey", "enabled": True},
                {"from": "ジェミニ", "to": "Gemini", "enabled": True},
            ],
        )
        self.assertEqual(rules[0], {"from": "クロード", "to": "Claude", "enabled": False})

    def test_registered_and_same_are_ignored(self):
        """登録済み・同じ文字の候補が渡されても何も足さない。"""
        rules = [{"from": "a1", "to": "b1", "enabled": True}]
        candidates = di.classify([("a1", "b1"), ("same", "same")], rules)
        self.assertEqual(di.apply(rules, candidates), rules)


class TestExport(unittest.TestCase):
    """2-4: 書き出しと、取り込みへの往復。"""

    RULES = [
        {"from": "ボイスキー", "to": "voicekey", "enabled": True},
        {"from": "えーと", "to": "", "enabled": True},
        {"from": "クロード", "to": "Claude", "enabled": False},
        {"from": "", "to": "空", "enabled": True},
    ]

    def test_export_format(self):
        """見出し 1 行＋登録順の from → to。無効の行は # 付き、変換元が空の行は書かない。"""
        self.assertEqual(
            di.export_text(self.RULES),
            "# voicekey ユーザー辞書（聞き取られた表記 → 直したい表記）\n"
            "ボイスキー → voicekey\n"
            "えーと →\n"
            "# クロード → Claude\n",
        )
        self.assertEqual(di.EXPORT_FILE_NAME, "voicekey-dictionary.txt")

    def test_round_trip(self):
        """書き出したものをそのまま取り込むと、有効な行がそのまま戻り、全部登録済みになる。"""
        result = di.parse(di.export_text(self.RULES))
        self.assertEqual(result.unreadable, 0)
        self.assertEqual(result.pairs, (("ボイスキー", "voicekey"), ("えーと", "")))
        candidates = di.classify(result.pairs, self.RULES)
        self.assertTrue(all(c.status == di.STATUS_REGISTERED for c in candidates))
        # 空の辞書へ取り込めば、有効な行がそのまま再現される
        rebuilt = di.apply([], di.classify(result.pairs, []))
        self.assertEqual(
            rebuilt,
            [
                {"from": "ボイスキー", "to": "voicekey", "enabled": True},
                {"from": "えーと", "to": "", "enabled": True},
            ],
        )


class TestLabelsAndFile(unittest.TestCase):
    """2-3: 集計・ボタンの文言と、ファイルの読み込み。"""

    def test_fixed_texts(self):
        self.assertEqual(di.summary_text(3, 2, 1), "候補 3 件（選択 2 件）・読めなかった行 1 行")
        self.assertEqual(di.import_button_label(0), "0 件を取り込む")
        self.assertEqual(di.import_button_label(5), "5 件を取り込む")

    def test_decode_file(self):
        """UTF-8（BOM 付きも）は読み、1MB 超と UTF-8 でないものは読まない。"""
        self.assertEqual(di.decode_file("a → b".encode("utf-8")), "a → b")
        self.assertEqual(di.decode_file(b"\xef\xbb\xbfa -> b"), "a -> b")
        self.assertIsNone(di.decode_file("あ".encode("shift_jis")))
        self.assertIsNone(di.decode_file(b"a" * (1024 * 1024 + 1)))
        self.assertIsNotNone(di.decode_file(b"a" * (1024 * 1024)))


if __name__ == "__main__":
    unittest.main()
