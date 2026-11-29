"""
「AI に提案をもらう」の依頼文（src/core/dictionary_suggestion.py）のテスト

仕様書 3-2 の書き方（raw の有無・改行・辞書が空・30,000 文字の上限）を固定する。
純ロジックだけを見るので、クリップボード・履歴ファイルには触らない。
"""

import unittest

from src.core import dictionary_suggestion as ds

# 仕様書 3-2 の依頼文をそのまま写したもの（実装側の定数と独立に持つ）
_SPEC_HEAD = (
    "これは音声入力アプリ voicekey の入力履歴です。音声認識の聞き間違いを見つけて、ユーザー辞書（置き換えルール）に足すとよい候補を提案してください。\n"
    "\n"
    "やること:\n"
    "- 履歴を読み、文脈から聞き間違い・誤変換だと判断できる語を探す（固有名詞・製品名・専門用語・人名・英単語がカタカナや別の漢字になったもの など）\n"
    "- 同じ間違いが 2 回以上出ているもの、または 1 回でも明らかなものだけを挙げる。自信が無いものは挙げない\n"
    "- 「聞き取られた表記」には、履歴に実際に出てくる文字列をそのまま使う\n"
    "- 置き換えは部分一致で行われる。別の言葉の一部に当たらないよう、「聞き取られた表記」は 3 文字以上で、その間違いにしか出てこない長さにする\n"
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
)


class TestBuildRequest(unittest.TestCase):
    def test_full_text_with_and_without_raw(self):
        """依頼文の全文。raw がある件は認識・入力の 2 行、無い件は本文だけ。辞書は有効な行だけ。"""
        history = [
            {"text": "voicekey を使う", "raw": "ボイスキーを使う"},
            {"text": "こんにちは"},
        ]
        rules = [
            {"from": "クロード", "to": "Claude", "enabled": True},
            {"from": "無効", "to": "x", "enabled": False},
        ]
        text, count = ds.build_request(history, rules)
        self.assertEqual(count, 2)
        self.assertEqual(
            text,
            _SPEC_HEAD.replace("{dictionary}", "クロード → Claude")
            + "1. 認識: ボイスキーを使う\n   入力: voicekey を使う\n2. こんにちは",
        )

    def test_empty_dictionary(self):
        """有効な辞書が 1 件も無ければ「（まだありません）」。"""
        text, _ = ds.build_request([{"text": "a"}], [{"from": "x", "to": "y", "enabled": False}])
        self.assertIn("いまの辞書:\n（まだありません）\n", text)

    def test_newlines_become_one_space(self):
        """本文中の改行（続く改行・CRLF も）は空白 1 つにする。"""
        text, _ = ds.build_request([{"text": "一行目\n\n二行目", "raw": "いち\r\nに"}], [])
        self.assertTrue(text.endswith("1. 認識: いち に\n   入力: 一行目 二行目"))

    def test_empty_history(self):
        """履歴が 0 件（空文字だけも含む）なら件数 0 で、依頼文は使わない。"""
        self.assertEqual(ds.build_request([], []), ("", 0))
        self.assertEqual(ds.build_request([{"text": "  "}], []), ("", 0))

    def test_limit_keeps_newest_and_never_cuts_an_item(self):
        """上限に収まる所まで新しい方から入れ、入らない件から先は入れない（途中で切らない）。"""
        head_length = len(_SPEC_HEAD.replace("{dictionary}", "（まだありません）"))
        history = [{"text": "あ" * 10}, {"text": "い" * 10}, {"text": "う"}]
        # 1 件目「1. ああ…」は 13 文字、2 件目は改行 1 つ＋13 文字
        text, count = ds.build_request(history, [], max_characters=head_length + 13 + 14)
        self.assertEqual(count, 2)
        self.assertEqual(len(text), head_length + 27)
        # 1 文字足りなければ 2 件目は丸ごと落ち、それより古い短い件も入れない
        text, count = ds.build_request(history, [], max_characters=head_length + 13 + 13)
        self.assertEqual(count, 1)
        self.assertTrue(text.endswith("1. " + "あ" * 10))
        self.assertNotIn("う", text.split("履歴（新しい順）:\n")[1])
        # 最初の 1 件も入らなければ 0 件
        self.assertEqual(ds.build_request(history, [], max_characters=head_length + 12), ("", 0))

    def test_default_limit_is_30000(self):
        """既定の上限は 30,000 文字で、大量の履歴でも超えない。"""
        self.assertEqual(ds.MAX_CHARACTERS, 30_000)
        history = [{"text": "長い履歴の文 " * 20, "raw": "ながいりれき " * 20} for _ in range(500)]
        text, count = ds.build_request(history, [])
        self.assertLessEqual(len(text), 30_000)
        self.assertGreater(count, 0)
        self.assertLess(count, 500)

    def test_fixed_messages(self):
        self.assertEqual(
            ds.copied_message(12),
            "履歴 12 件をコピーしました。Claude や ChatGPT に貼り、返ってきた答えを「取り込み」に貼ってください。",
        )
        self.assertEqual(ds.EMPTY_MESSAGE, "履歴がまだありません。音声入力をしばらく使ってから試してください。")
        self.assertEqual(
            ds.EXPLANATION,
            "音声入力の履歴をまとめてコピーします。AI に貼ると、よくある聞き間違いを辞書の形で提案してくれます。"
            "履歴の中身がその AI に送られます。",
        )


if __name__ == "__main__":
    unittest.main()
