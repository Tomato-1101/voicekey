"""
辞書の言葉を認識エンジンへ単語リストとして渡す機能のテスト

- 辞書からどの言葉を選ぶか（有効な行の変換先だけ・重複なし・文やアドレスは渡さない）
- エンジンごとの送り方（Soniox=context.terms / OpenAI=keywords[] / Groq=prompt の後ろ）
- 上限（Groq の prompt は 896 バイトを超えると認識ごと失敗するので、絶対に超えない）
- スイッチの既定はオフ（Soniox と OpenAI は料金が増えるので、オンにするのは本人）

すべてオフライン（送る内容を組み立てて中身を見るだけ・通信しない）。中身は Mac 版 RecognitionHintsTests と同じ。
"""

import json
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import httpx
import numpy as np

from src.app import VoicekeyApp
from src.config.constants import DEFAULT_CONFIG
from src.core import api_transcriber, recognition_hints
from src.core.api_transcriber import (
    ElevenLabsTranscriber,
    GroqTranscriber,
    OpenAITranscriber,
    create_transcriber,
)
from src.core.streaming_transcriber import (
    OpenAILiveStreamer,
    SonioxStreamer,
    SonioxTranscriber,
    create_streamer,
)

_HINT = api_transcriber._NUMERAL_STYLE_PROMPT


def _rule(source: str, target: str, enabled: bool = True) -> dict:
    return {"from": source, "to": target, "enabled": enabled}


def _sent(transcriber, response: httpx.Response) -> dict:
    """transcribe を偽の通信で 1 回動かし、_post に渡したキーワード引数を返す。"""
    captured = {}

    def fake_post(client, path, **kwargs):
        captured.update(kwargs)
        return response

    with patch.object(transcriber, "_get_client", return_value=object()), \
            patch.object(transcriber, "_post", side_effect=fake_post):
        transcriber.transcribe(np.full(1600, 0.1, dtype=np.float32))
    return captured


class _FakeConfig:
    """ConfigManager の代わり（get だけ持つ）。"""

    def __init__(self, values: dict) -> None:
        self._values = values

    def get(self, key, default=None):
        return self._values.get(key, default)


class TestTerms(unittest.TestCase):
    """辞書からどの言葉を選ぶか。"""

    def test_enabled_targets_in_order_without_duplicates(self):
        rules = [
            _rule("ボイスキー", " voicekey "),
            _rule("グロック", "Groq"),
            _rule("ぐろっく", "Groq"),                 # 同じ変換先は 1 回だけ
            _rule("キャディ", "Caddy", enabled=False),  # 無効な行は使わない
            _rule("", "Soniox"),                       # 変換元が空の行は置き換えにも使われない
        ]
        self.assertEqual(recognition_hints.terms(rules), ["voicekey", "Groq"])

    def test_unsuitable_targets_are_skipped(self):
        rules = [
            _rule("えーと", ""),                        # その語を消す行
            _rule("いち", "1"),                         # 数字だけ
            _rule("やじるし", "→"),                     # 記号だけ
            _rule("めーる", "someone@example.com"),     # アドレス
            _rule("さいと", "https://example.com"),
            _rule("たぐ", "<b>"),                       # OpenAI が要求ごと拒否する文字
            _rule("かいぎょう", "a\nb"),
            _rule("たぶ", "a\tb"),  # 制御文字
            _rule("ながい", "あ" * (recognition_hints.MAX_TERM_LENGTH + 1)),
            _rule("おーけー", "AC-42"),                 # 文字を含めば数字・記号まじりでも渡す
        ]
        self.assertEqual(recognition_hints.terms(rules), ["AC-42"])

    def test_broken_rows_do_not_crash(self):
        # 設定ファイルを手で直して形が崩れていても落ちない
        rules = ["文字列", None, {"from": "a"}, {"from": "a", "to": 3}, _rule("ぐろっく", "Groq")]
        self.assertEqual(recognition_hints.terms(rules), ["Groq"])
        self.assertEqual(recognition_hints.terms(None), [])

    def test_supports_only_engines_that_accept_terms(self):
        for engine_id in ("soniox", "openai", "groq"):
            self.assertTrue(recognition_hints.supports(engine_id))
        for engine_id in ("openai_live", "elevenlabs", "azure_mai"):
            self.assertFalse(recognition_hints.supports(engine_id))


class TestGroqPrompt(unittest.TestCase):
    """Groq は Whisper の prompt の後ろに足す。"""

    def test_terms_follow_user_prompt(self):
        t = GroqTranscriber("m", "ja", prompt="会議の話", terms=["voicekey", "Groq"])
        self.assertEqual(_sent(t, httpx.Response(200, text="x"))["data"]["prompt"],
                         f"{_HINT} 会議の話 voicekey、Groq")

    def test_without_terms_prompt_is_unchanged(self):
        t = GroqTranscriber("m", "ja")
        self.assertEqual(_sent(t, httpx.Response(200, text="x"))["data"]["prompt"], _HINT)

    def test_prompt_never_exceeds_limit(self):
        # 超えると Groq が HTTP 400 を返し、認識ごと失敗する
        words = [f"用語その{i}" for i in range(200)]
        prompt = GroqTranscriber("m", terms=words)._whisper_prompt()
        self.assertLessEqual(len(prompt.encode("utf-8")), recognition_hints.GROQ_PROMPT_BYTE_LIMIT)
        self.assertTrue(prompt.startswith(f"{_HINT} 用語その0、用語その1"))
        # 途中で切れた言葉を入れない（最後の言葉も丸ごと入っている）
        self.assertIn(prompt.split("、")[-1], words)

    def test_overlong_user_prompt_is_truncated(self):
        # 利用者のプロンプトだけで上限を超えるときは、文字の切れ目で後ろを切る（言葉は足さない）
        prompt = GroqTranscriber("m", prompt="あ" * 400, terms=["voicekey"])._whisper_prompt()
        self.assertLessEqual(len(prompt.encode("utf-8")), recognition_hints.GROQ_PROMPT_BYTE_LIMIT)
        self.assertNotIn("voicekey", prompt)
        self.assertTrue(prompt.endswith("あ"))

    def test_other_whisper_style_engines_get_no_terms(self):
        # 単語リストを足すのは Groq だけ（クラスを直接作っても混ざらない）
        # 長いプロンプトも切らない（上限が違うので今までどおり）
        t = ElevenLabsTranscriber("m", prompt="あ" * 400, terms=["voicekey"])
        self.assertEqual(t._whisper_prompt(), f"{_HINT} " + "あ" * 400)


class TestOpenAIKeywords(unittest.TestCase):
    """OpenAI（gpt-transcribe）は keywords[] で 1 語ずつ渡す。"""

    def test_keywords_are_sent_beside_user_prompt(self):
        t = OpenAITranscriber("gpt-transcribe", "ja", prompt="会議の話", terms=["voicekey", "Groq"])
        data = _sent(t, httpx.Response(200, json={"text": "x"}))["data"]
        self.assertEqual(data["keywords[]"], ["voicekey", "Groq"])
        # 利用者のプロンプトはそのまま（言葉を混ぜない）
        self.assertEqual(data["prompt"], "会議の話")

    def test_without_terms_no_keywords(self):
        data = _sent(OpenAITranscriber("gpt-transcribe", "ja"), httpx.Response(200, json={"text": "x"}))["data"]
        self.assertNotIn("keywords[]", data)

    def test_list_value_becomes_repeated_fields(self):
        # httpx は値がリストなら同じ名前の欄を繰り返して送る（公式の curl 例と同じ形になる）
        request = httpx.Request(
            "POST", "https://example.invalid/x",
            data={"model": "gpt-transcribe", "keywords[]": ["voicekey", "Groq"]},
            files={"file": ("audio.wav", b"RIFF", "audio/wav")},
        )
        body = request.read()
        self.assertEqual(body.count(b'name="keywords[]"'), 2)
        self.assertIn(b'name="keywords[]"\r\n\r\nvoicekey\r\n', body)
        self.assertIn(b'name="keywords[]"\r\n\r\nGroq\r\n', body)

    def test_keywords_stay_within_budget(self):
        words = [f"用語その{i}" for i in range(500)]
        fitted = recognition_hints.openai_keywords(words)
        self.assertLessEqual(sum(len(w.encode("utf-8")) for w in fitted),
                             recognition_hints.OPENAI_KEYWORD_BYTE_LIMIT)
        self.assertEqual(words[:len(fitted)], fitted)
        self.assertTrue(fitted)

    def test_short_terms_do_not_inflate_count(self):
        """1 文字の語が大量にあっても件数が膨らまない（1 語ごとに区切りや欄の分を上乗せして数える）。"""
        words = ["A"] * 10000
        per_term = 1 + recognition_hints.PER_TERM_OVERHEAD_BYTES
        self.assertLessEqual(
            len(recognition_hints.openai_keywords(words)),
            recognition_hints.OPENAI_KEYWORD_BYTE_LIMIT // per_term + 1,
        )
        self.assertLessEqual(
            len(recognition_hints.soniox_terms(words, "")),
            recognition_hints.SONIOX_CONTEXT_BYTE_LIMIT // per_term + 1,
        )


class TestSonioxContext(unittest.TestCase):
    """Soniox は context.terms で渡す。"""

    def _context(self, prompt: str, words):
        frame = SonioxStreamer("stt-rt-v5", "ja", prompt, terms=words)._opening_frames("K")[0]
        return json.loads(frame).get("context")

    def test_terms_beside_prompt(self):
        self.assertEqual(self._context("会議の話", ["voicekey", "Groq"]),
                         {"text": "会議の話", "terms": ["voicekey", "Groq"]})

    def test_only_terms(self):
        self.assertEqual(self._context("", ["voicekey"]), {"terms": ["voicekey"]})

    def test_without_terms_and_prompt_no_context(self):
        # 今までと同じ（context ごと送らない）
        self.assertIsNone(self._context("", []))

    def test_terms_stay_within_context_budget(self):
        words = [f"用語その{i}" for i in range(2000)]
        prompt = "あ" * 1000  # 3000 バイト
        fitted = recognition_hints.soniox_terms(words, prompt)
        total = len(prompt.encode("utf-8")) + sum(len(w.encode("utf-8")) for w in fitted)
        self.assertLessEqual(total, recognition_hints.SONIOX_CONTEXT_BYTE_LIMIT)
        self.assertTrue(fitted)
        # プロンプトだけで上限を超えるなら、言葉は 1 つも足さない
        self.assertEqual(recognition_hints.soniox_terms(words, "あ" * 3000), [])

    def test_replay_passes_terms(self):
        # 録音全体を流し直す経路（退避先）でも同じ言葉を渡す
        t = SonioxTranscriber("stt-rt-v5", "ja", "", terms=["voicekey"])
        self.assertEqual(t.terms, ["voicekey"])


class TestFactories(unittest.TestCase):
    """作る関数は、渡せないエンジンには足さない。"""

    def test_create_transcriber(self):
        self.assertEqual(create_transcriber("groq", "m", terms=["voicekey"]).terms, ["voicekey"])
        self.assertEqual(create_transcriber("openai", "m", terms=["voicekey"]).terms, ["voicekey"])
        self.assertEqual(create_transcriber("soniox", "m", terms=["voicekey"]).terms, ["voicekey"])
        # OpenAI ライブの退避先（gpt-transcribe）と、渡せないエンジンには足さない
        self.assertEqual(create_transcriber("openai_live", "m", terms=["voicekey"]).terms, [])
        self.assertEqual(create_transcriber("elevenlabs", "m", terms=["voicekey"]).terms, [])
        self.assertEqual(create_transcriber("azure_mai", "m", terms=["voicekey"]).terms, [])

    def test_create_streamer(self):
        soniox = create_streamer("soniox", "stt-rt-v5", terms=["voicekey"])
        self.assertIs(type(soniox), SonioxStreamer)
        self.assertEqual(soniox.terms, ["voicekey"])
        live = create_streamer("openai_live", "gpt-live-transcribe", terms=["voicekey"])
        self.assertIs(type(live), OpenAILiveStreamer)
        self.assertEqual(live.terms, [])


class TestSwitch(unittest.TestCase):
    """スイッチの既定はオフ。オンで、渡せるエンジンのときだけ言葉を出す。"""

    _RULES = [_rule("グロック", "Groq")]

    def _terms(self, config: dict, backend: str):
        return VoicekeyApp._hint_terms(SimpleNamespace(_config=_FakeConfig(config)), backend)

    def test_default_is_off(self):
        self.assertIs(DEFAULT_CONFIG["recognition_hints_enabled"], False)
        self.assertEqual(self._terms({"replacements": self._RULES}, "groq"), [])

    def test_on_gives_terms_only_to_supported_engines(self):
        config = {"recognition_hints_enabled": True, "replacements": self._RULES}
        for backend in ("soniox", "openai", "groq"):
            self.assertEqual(self._terms(config, backend), ["Groq"])
        for backend in ("openai_live", "elevenlabs", "azure_mai"):
            self.assertEqual(self._terms(config, backend), [])


if __name__ == "__main__":
    unittest.main()
