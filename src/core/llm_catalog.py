"""
整形に使う LLM モデルのカタログ（Groq）

選べるモデル・表示名・注記と、モデルごとに要るリクエストの追加パラメータをまとめる。
中身は Mac 版 `LLMModelCatalog.swift` と同じ（表示名と注記は Mac の文言のまま）。
"""

from dataclasses import dataclass
from typing import Any, Dict, Tuple


@dataclass(frozen=True)
class LLMModel:
    """
    整形モデル 1 つ分の定義。

    Attributes:
        id: Groq に渡すモデル名
        name: 表示名
        note: 選ぶときの目安（速さ・向き不向き）
        recommended: おすすめ（既定）か
    """

    id: str
    name: str
    note: str
    recommended: bool = False


# 整形の既定モデル
RECOMMENDED_MODEL: str = "qwen/qwen3.8-27b"

MODELS: Tuple[LLMModel, ...] = (
    LLMModel(RECOMMENDED_MODEL, "Qwen3.8 27B", "最速（約 220ms）で質も良好", recommended=True),
    LLMModel("openai/gpt-oss-120b", "gpt-oss 120B", "最も自然な文章・少し遅い（約 400ms）"),
    LLMModel("openai/gpt-oss-20b", "gpt-oss 20B", "速い（約 280〜460ms）"),
    LLMModel("allam-2-7b", "ALLaM 2 7B", "アラビア語向け。日本語は崩れやすい"),
)

# 1 回の応答で受け取る出力トークンの上限
_MAX_COMPLETION_TOKENS_CAP: int = 8192

# 入力の文字数に足す余裕。考える過程を出すモデル（gpt-oss など）は、その分もこの上限に数えられる
_THINKING_HEADROOM: int = 512
# 考える動作を切ってあるモデル（qwen3）は、整形・翻訳の本文の分だけあればよい
_PLAIN_HEADROOM: int = 128


def is_retired(model: str) -> bool:
    """
    Groq での提供が終わったモデルかを返す。

    残したままだと整形が毎回失敗して原文のまま貼られ続けるので、設定の読み込み時に
    おすすめへ読み替える判定に使う（Mac 版 isKnownRetired と同じ条件）。

    Args:
        model: モデル名

    Returns:
        提供が終わっていれば True
    """
    lower = model.lower()
    return (
        lower.startswith("llama")
        or lower.startswith("meta-llama/")
        or lower == "moonshotai/kimi-k2-instruct"
    )


def normalize_model(model: Any) -> str:
    """
    保存されていた整形モデル名を、いま使える名前に読み替える。

    空と提供の終わったモデルはおすすめへ寄せ、それ以外（利用者が選んだ別のモデル）は残す。

    Args:
        model: 保存されていたモデル名

    Returns:
        使うモデル名
    """
    text = str(model or "").strip()
    if not text or is_retired(text):
        return RECOMMENDED_MODEL
    return text


def extra_parameters(model: str) -> Dict[str, Any]:
    """
    リクエストに足すモデル別のパラメータを返す。

    推論モデルは既定のままだと考える過程のトークンを出して遅く・高くなる（整形には要らない）。
    gpt-oss は "none" を受け付けないので "low" にして考える過程を応答に含めず、qwen3 は考える動作そのものを切る。

    Args:
        model: モデル名

    Returns:
        リクエスト本体へ混ぜる辞書（要らないモデルは空）
    """
    lower = model.lower()
    if lower.startswith("openai/gpt-oss"):
        return {"reasoning_effort": "low", "include_reasoning": False}
    if lower.startswith("qwen/qwen3"):
        return {"reasoning_effort": "none"}
    return {}


def max_completion_tokens(input_chars: int, model: str = "") -> int:
    """
    入力の長さとモデルから出力トークンの上限を決める。

    大きく取りすぎない。Groq は「この 1 分に使った出力トークン＋ここで指定した上限」が毎分の枠
    （無料の枠で 1000）を超えると HTTP 429 で断るので、旧式（文字数 × 3 + 512）では 133 文字の整形を
    続けて 4 回送っただけで断られ、原文のまま貼られていた（2026-11-29 実測）。
    実際に使う量は日本語で 1 文字 0.4〜0.5 トークン（133 文字 → 61、548 文字 → 216）、英語はその半分。
    ほかの言語の整形は 1 文字 0.20〜0.60（韓・タイ・ヒンディー・アラビア・露・中・西・越）、翻訳は入力 1 文字あたり最大 0.92（中国語 → スペイン語）で、どれも「文字数 + 余裕」に収まる（2026-11-30 実測）。
    gpt-oss は考える過程の分が 100〜200 乗る（133 文字 → 182、548 文字 → 407）。
    そこで「文字数 + 余裕」にし、余裕は考える動作を切ってある qwen3 だけ小さくする。

    Args:
        input_chars: 入力の文字数
        model: モデル名（空・知らないモデルは、考える過程を出すものとして余裕を大きく取る）

    Returns:
        max_completion_tokens に渡す値
    """
    headroom = _PLAIN_HEADROOM if model.lower().startswith("qwen/qwen3") else _THINKING_HEADROOM
    return min(max(0, input_chars) + headroom, _MAX_COMPLETION_TOKENS_CAP)
