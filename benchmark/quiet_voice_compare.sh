#!/bin/zsh
# 保存した録音を「そのまま」と「10 倍に増幅」で認識させて聞き比べる（小さい声の原因調べ・2026-12-16）。
#
# 設定「言語・マイク・キー › 認識の調査」のスイッチで保存した録音
# （~/Library/Application Support/voicekey/recent-recordings/*.wav）が対象。
#
# 使い方:
#   benchmark/quiet_voice_compare.sh <出力フォルダ> <wav>...            # Apple ローカルだけ（無料）
#   SONIOX=1 benchmark/quiet_voice_compare.sh <出力フォルダ> <wav>...   # Soniox も（課金。1 本につき 2 回送る）
#
# 注意:
#   - SONIOX=1 は課金 API を叩く（リアルタイム約 $0.12/時。20 秒の録音 1 本で 2 回 ≈ $0.0013）。本人の承認を取ってから。
#   - 出力のログには認識した文章（本人の発話）が入る。リポジトリの外に置き、コミットしない・外へ出さない。
#   - 認識は常用アプリ（本体フォルダの macos/dist/voicekey.app）を別プロセスで起動して行う。動いている voicekey は止めない。
set -eu

OUT="$1"; shift
APP="${VOICEKEY_APP:-/Users/tomato/Project/voicekey/macos/dist/voicekey.app}"
PY="${VOICEKEY_PY:-/Users/tomato/Project/voicekey/venv/bin/python}"
mkdir -p "$OUT"

for WAV in "$@"; do
  NAME="${WAV:t:r}"
  # 形式を 16kHz・1ch・32bit float に揃えてから読む（afconvert は macOS 標準。Python 側に音声のライブラリを足さないため）
  afconvert -f WAVE -d LEF32@16000 -c 1 "$WAV" "$OUT/${NAME}_raw.wav"
  "$PY" - "$OUT/${NAME}_raw.wav" "$OUT/${NAME}_x10.wav" <<'PYEOF'
import struct
import sys
import numpy as np
raw = open(sys.argv[1], "rb").read()
# RIFF のチャンクを順にたどって data を探す（afconvert は data の前に FLLR などを挟むことがある）
pos = 12
while raw[pos:pos + 4] != b"data":
    pos += 8 + struct.unpack("<I", raw[pos + 4:pos + 8])[0]
size = struct.unpack("<I", raw[pos + 4:pos + 8])[0]
x = np.frombuffer(raw[pos + 8:pos + 8 + size], dtype="<f4")
rms = 20 * np.log10(max(float(np.sqrt(np.mean(x ** 2))), 1e-9))
peak = 20 * np.log10(max(float(np.max(np.abs(x))), 1e-9))
# 10 倍（+20dB）はアプリの音量正規化のゲイン上限と同じ。±1 を超える分は切る
y = np.clip(x * 10, -1, 1).astype("<f4").tobytes()
# 32bit float（形式タグ 3）・16kHz・1ch の WAV ヘッダー
head = b"RIFF" + struct.pack("<I", 36 + len(y)) + b"WAVEfmt " + struct.pack("<IHHIIHH", 16, 3, 1, 16000, 64000, 4, 32)
open(sys.argv[2], "wb").write(head + b"data" + struct.pack("<I", len(y)) + y)
print("%s  %.1fs  RMS %.1f dBFS  peak %.1f dBFS" % (sys.argv[1].split("/")[-1], len(x) / 16000, rms, peak))
PYEOF
  for KIND in raw x10; do
    open -n -W "$APP" --args --local-stt-test "$OUT/${NAME}_${KIND}.wav" --log-file "$OUT/${NAME}_${KIND}_apple.log"
    if [ "${SONIOX:-0}" = "1" ]; then
      open -n -W "$APP" --args --rest-stt-test "$OUT/${NAME}_${KIND}.wav" --backend soniox --log-file "$OUT/${NAME}_${KIND}_soniox.log"
    fi
  done
done

# 結果を並べる（[TEXT] の行が認識結果）
for LOG in "$OUT"/*.log; do
  echo "== ${LOG:t:r}"
  grep "\[TEXT\]" "$LOG" | tail -1 || echo "(認識結果なし)"
done
