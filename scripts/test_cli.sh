#!/bin/bash
# End-to-end CLI smoke test & benchmark for ffmpeg-blood native media subcommands.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${FFMPEG_BLOOD_BIN:-$ROOT/ffmpeg-blood}"
if [[ ! -x "$BIN" ]]; then
  echo "error: binary not found at $BIN" >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/frames" "$TMP/extracted"

# Generate 3 valid synthetic PNG frames using Python stdlib only (no PIL/ffmpeg).
python3 - <<PY
import struct, zlib, os
def write_png(path, w, h, rgb):
    raw = bytearray()
    row = bytes(rgb) * w
    for _ in range(h):
        raw.append(0)
        raw.extend(row)
    def chunk(tag, data):
        c = tag + data
        return struct.pack(">I", len(data)) + c + struct.pack(">I", zlib.crc32(c) & 0xffffffff)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw), 6)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)

write_png("$TMP/frames/f0.png", 640, 480, (220, 40, 40))
write_png("$TMP/frames/f1.png", 640, 480, (40, 200, 60))
write_png("$TMP/frames/f2.png", 640, 480, (40, 80, 230))
PY

echo "1) --version & --help"
"$BIN" --version | grep -q "ffmpeg-blood"
"$BIN" --help | grep -q "stitch"

echo "2) stitch PNGs -> H.264 MP4"
T0=$(python3 -c 'import time; print(int(time.time()*1000))')
STITCH_OUT=$("$BIN" stitch "$TMP/frames" -o "$TMP/out.mp4" --fps 1 --hold-sec 1.0 --width 640 --height 480)
T1=$(python3 -c 'import time; print(int(time.time()*1000))')
echo "   $STITCH_OUT (wall=$((T1 - T0))ms)"
echo "$STITCH_OUT" | jq -e '.ok == true and .images == 3 and .bytes > 500' >/dev/null
test -s "$TMP/out.mp4"

echo "3) probe MP4 --json"
T2=$(python3 -c 'import time; print(int(time.time()*1000))')
PROBE_OUT=$("$BIN" probe "$TMP/out.mp4" --json)
T3=$(python3 -c 'import time; print(int(time.time()*1000))')
echo "   wall=$((T3 - T2))ms"
echo "$PROBE_OUT" | jq -e '.format.duration and any(.streams[]; .codec_type == "video" and .width == 640 and .height == 480)' >/dev/null

echo "4) ffprobe drop-in mode via symlink"
ln -sfn "$BIN" "$TMP/ffprobe-blood"
FFP_OUT=$("$TMP/ffprobe-blood" -v error -print_format json -show_format -show_streams "$TMP/out.mp4")
echo "$FFP_OUT" | jq -e '.format.duration and any(.streams[]; .codec_type == "video" and .width == 640 and .height == 480)' >/dev/null

echo "5) frames extract -> 3 scaled JPEGs"
T4=$(python3 -c 'import time; print(int(time.time()*1000))')
FRAMES_OUT=$("$BIN" frames "$TMP/out.mp4" --out-dir "$TMP/extracted" --count 3 --max-dim 320 --quality 85 --json)
T5=$(python3 -c 'import time; print(int(time.time()*1000))')
echo "   $FRAMES_OUT (wall=$((T5 - T4))ms)"
echo "$FRAMES_OUT" | jq -e '.ok == true and .count == 3 and (.frames | length) == 3' >/dev/null
for f in frame_00.jpg frame_01.jpg frame_02.jpg; do
  test -s "$TMP/extracted/$f"
done

echo "6) convert PNG -> resized JPEG"
CONV_OUT=$("$BIN" convert "$TMP/frames/f0.png" -o "$TMP/conv.jpg" --max-dim 320 --quality 85)
echo "   $CONV_OUT"
echo "$CONV_OUT" | jq -e '.ok == true and .width == 320 and .height == 240 and .bytes > 500' >/dev/null
test -s "$TMP/conv.jpg"

echo "7) drop-in single-frame JPEG shim (-ss ... -vframes 1)"
"$BIN" -y -nostdin -loglevel error -ss 1.0 -i "$TMP/out.mp4" -vframes 1 -vf "scale='min(320,iw)':-2" -q:v 3 "$TMP/shim.jpg"
test -s "$TMP/shim.jpg"

echo "8) synthetic WAV -> audio extraction shim & gap-report/fallback-stats"
python3 - <<PY
import struct, math, wave
with wave.open("$TMP/tone.wav", "w") as w:
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(16000)
    samples = [int(12000 * math.sin(2 * math.pi * 440 * i / 16000)) for i in range(16000)]
    w.writeframes(struct.pack("<" + "h" * len(samples), *samples))
PY
AUD_OUT=$("$BIN" audio "$TMP/tone.wav" -o "$TMP/out_16k.wav" --rate 16000 --channels 1 --max-sec 5)
echo "   $AUD_OUT"
echo "$AUD_OUT" | jq -e '.ok == true and .bytes > 1000 and .rate == 16000 and .channels == 1' >/dev/null

FFMPEG_BLOOD_FALLBACK_LOG="$TMP/gaps.jsonl" "$BIN" gap-report --json | jq -e '.total == 0' >/dev/null
FFMPEG_BLOOD_FALLBACK_LOG="$TMP/gaps.jsonl" "$BIN" fallback-stats --json | jq -e '.total == 0' >/dev/null
FFMPEG_BLOOD_FALLBACK_LOG="$TMP/gaps.jsonl" "$BIN" gaps --json | jq -e '.total == 0' >/dev/null

echo "ALL ffmpeg-blood CLI tests PASSED (stitch=$((T1-T0))ms, probe=$((T3-T2))ms, frames=$((T5-T4))ms, total=$((T5-T0))ms)"
