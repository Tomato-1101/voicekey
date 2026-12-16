"""
小さい声の認識の実測（音を大きくすると認識が良くなるかを確かめる道具）。

録音しながら送るエンジン（Apple ローカル・Soniox）には音量の正規化が掛からない。そこへ増幅を足す前に、
増幅で認識が本当に良くなるかを測るために作った（2026-12-16）。合成音声を小さくして雑音を足した試験音声を作り、
そのままの音と 10 倍にした音を同じエンジンで認識させ、原稿との食い違いを比べる。

使い方:
    1. 元の音声を作る:  say -v Kyoko -o short.wav --data-format=LEI16@16000 -f benchmark/audio/short_ja.txt
    2. 試験音声を作る:  python benchmark/quiet_voice_test.py make short.wav short_s-58_raw.wav -58 -62 1
                        python benchmark/quiet_voice_test.py make short.wav short_s-58_x10.wav -58 -62 10
       （引数は 元・出力・発話の大きさ dBFS・雑音の大きさ dBFS・倍率）
    3. 認識させる（Apple ローカルは無料。ログに [TEXT] の行が出る）:
       open -n -W macos/dist/voicekey.app --args --local-stt-test <wav の絶対パス> --log-file <log の絶対パス>
    4. 食い違いを出す:  python benchmark/quiet_voice_test.py score '*.log'
       （ログの名前の先頭〔short・hard2 など〕で benchmark/audio/<名前>_ja.txt を原稿として使う）

結果（2026-12-16・Apple ローカル認識）: 発話 -40〜-74dBFS のどれでも誤り率は 2.7〜7.1% で、10 倍にしても変わらなかった。
合成音声なので、本物の小声（ささやき・はっきりしない発音）の再現ではない。確かめたのは「音の大きさだけ」の影響。
"""
import glob
import pathlib
import re
import sys
import unicodedata
import wave

AUDIO_DIR = pathlib.Path(__file__).resolve().parent / "audio"


def make(src: str, dst: str, speech_db: float, noise_db: float, gain: float) -> None:
    """
    合成音声を指定の大きさに下げ、一定の雑音を足し、倍率を掛けて 16kHz・16bit で保存する。

    Args:
        src: 元の音声（16kHz・モノラル・16bit の wav）
        dst: 出力先
        speech_db: 発話部分の RMS（dBFS）
        noise_db: 足す白色雑音の RMS（dBFS。マイクの雑音の代わり）
        gain: 最後に掛ける倍率（1 = そのまま、10 = アプリの正規化の上限と同じ +20dB）
    """
    import numpy as np

    with wave.open(src) as w:
        x = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float64) / 32768
    # 無音を除いた発話部分だけで RMS を測り、狙いの大きさに合わせる
    active = x[np.abs(x) > 0.01]
    x = x * (10 ** (speech_db / 20) / np.sqrt(np.mean(active ** 2)))
    # 前後に 0.5 秒の無音を付ける（実際の録音と同じく、話し始めの前に間がある形にする）
    x = np.concatenate([np.zeros(8000), x, np.zeros(8000)])
    # 乱数の種を固定する（そのままの音と増幅した音で、同じ雑音を使うため）
    x = x + np.random.default_rng(1).normal(0, 10 ** (noise_db / 20), x.size)
    x = np.clip(x * gain, -1, 1)
    with wave.open(dst, "wb") as o:
        o.setnchannels(1)
        o.setsampwidth(2)
        o.setframerate(16000)
        o.writeframes((x * 32767).astype(np.int16).tobytes())
    print(dst, "全体RMS %.1f dBFS" % (20 * np.log10(np.sqrt(np.mean(x ** 2)))))


def _normalize(text: str) -> str:
    """句読点・空白・全角半角の違いを比べる対象から外す。"""
    return re.sub(r"[\s、。，．,.!?！？「」『』（）()・:：\-ー]", "", unicodedata.normalize("NFKC", text))


def _edit_distance(a: str, b: str) -> int:
    """文字単位の編集距離（置き換え・抜け・余分を 1 ずつ数える）。"""
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i]
        for j, cb in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb)))
        prev = cur
    return prev[-1]


def score(pattern: str) -> None:
    """
    認識テストのログから最後の [TEXT] 行を取り、原稿との食い違いの割合を出す。

    Args:
        pattern: ログのファイル名のパターン（例: '*.log'）
    """
    for log in sorted(glob.glob(pattern)):
        name = pathlib.Path(log).name.split("_")[0]
        ref = _normalize((AUDIO_DIR / f"{name}_ja.txt").read_text(encoding="utf-8"))
        hyp = ""
        for line in open(log, encoding="utf-8", errors="ignore"):
            if "[TEXT]" in line:
                hyp = line.split("[TEXT]", 1)[1]
        hyp = _normalize(hyp)
        rate = 100 * _edit_distance(ref, hyp) / len(ref)
        print("%-28s 誤り率 %5.1f%%  (原稿 %d 字 / 認識 %d 字)" % (pathlib.Path(log).stem, rate, len(ref), len(hyp)))


if __name__ == "__main__":
    if len(sys.argv) == 7 and sys.argv[1] == "make":
        make(sys.argv[2], sys.argv[3], float(sys.argv[4]), float(sys.argv[5]), float(sys.argv[6]))
    elif len(sys.argv) == 3 and sys.argv[1] == "score":
        score(sys.argv[2])
    else:
        print(__doc__)
        sys.exit(1)
