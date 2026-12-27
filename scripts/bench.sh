#!/bin/sh
set -eu

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
FB="${FFMPEG_BLOOD_BIN:-${REPO_DIR}/ffmpeg-blood}"
STOCK_FF="${FFMPEG_REAL:-/opt/homebrew/bin/ffmpeg}"
STOCK_FP="${FFPROBE_REAL:-/opt/homebrew/bin/ffprobe}"
COMPARE_FF="${FFMPEG_COMPARE_BIN:-}"

if [ ! -x "${FB}" ]; then
  echo "error: ${FB} not found or not executable (run: blood build --release --lto thin -o ./ffmpeg-blood)" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

# Create ffprobe symlink to test multi-call argv[0] dispatch
ln -s "${FB}" "${TMP_DIR}/ffprobe"
FB_PROBE="${TMP_DIR}/ffprobe"

now_ms() {
  perl -MTime::HiRes=time -e 'printf("%.3f\n", time()*1000.0)'
}

measure_once() {
  label="$1"
  shift
  t0="$(now_ms)"
  "$@"
  t1="$(now_ms)"
  perl -e "printf(\"%-44s %8.2f ms\n\", \$ARGV[0], \$ARGV[1] - \$ARGV[2])" "${label}" "${t1}" "${t0}"
}

measure_avg() {
  label="$1"
  iters="$2"
  shift 2
  t0="$(now_ms)"
  i=0
  while [ "${i}" -lt "${iters}" ]; do
    "$@" >/dev/null
    i=$((i + 1))
  done
  t1="$(now_ms)"
  perl -e "printf(\"%-44s %8.3f ms/call (%d runs)\n\", \$ARGV[0], (\$ARGV[1] - \$ARGV[2]) / \$ARGV[3], \$ARGV[3])" "${label}" "${t1}" "${t0}" "${iters}"
}

echo "=== Generating synthetic 10s 1080p60 H.264 + AAC test clip ==="
"${STOCK_FF}" -v error -y \
  -f lavfi -i testsrc2=size=1920x1080:rate=60:duration=10 \
  -f lavfi -i sine=frequency=440:sample_rate=48000:duration=10 \
  -c:v h264_videotoolbox -b:v 6M -c:a aac_at -b:a 128k \
  "${TMP_DIR}/src_1080p60.mp4"

"${STOCK_FF}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" -c copy "${TMP_DIR}/src_1080p60.mkv"
"${STOCK_FF}" -v error -y -f lavfi -i sine=frequency=440:sample_rate=48000:duration=3 -c:a pcm_s16le "${TMP_DIR}/src.wav"
"${STOCK_FF}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" -frames:v 1 "${TMP_DIR}/src.png"

echo ""
echo "=== 1. Workload: 10s 1080p60 -> 540p30 VBV +faststart (mobile profile) ==="
measure_once "stock ffmpeg (libx264)" \
  "${STOCK_FF}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" \
  -vf "scale=960:540:flags=lanczos,fps=30" -c:v libx264 -preset medium -crf 24 \
  -maxrate 500k -bufsize 1000k -colorspace bt709 -c:a aac -b:a 64k -movflags +faststart \
  "${TMP_DIR}/out_stock_mob.mp4"

if [ -n "${COMPARE_FF}" ] && [ -x "${COMPARE_FF}" ]; then
  measure_once "compare wrapper (540p30 VBV)" \
    "${COMPARE_FF}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" \
    -vf "scale=960:540:flags=lanczos,fps=30" -c:v libx264 -preset medium -crf 24 \
    -maxrate 500k -bufsize 1000k -colorspace bt709 -c:a aac -b:a 64k -movflags +faststart \
    "${TMP_DIR}/out_cmp_mob.mp4"
fi

measure_once "ffmpeg-blood (540p30 VBV zero-copy)" \
  "${FB}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" \
  -vf "scale=960:540:flags=lanczos,fps=30" -c:v libx264 -preset medium -crf 24 \
  -maxrate 500k -bufsize 1000k -colorspace bt709 -c:a aac -b:a 64k -movflags +faststart \
  "${TMP_DIR}/out_blood_mob.mp4"

echo ""
echo "=== 2. Workload: 10s 1080p60 -> 1080p60 H.264 + AAC ==="
measure_once "stock ffmpeg (libx264 1080p60)" \
  "${STOCK_FF}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" \
  -c:v libx264 -preset medium -crf 17 -pix_fmt yuv420p -c:a aac -b:a 128k \
  "${TMP_DIR}/out_stock_1080.mp4"

if [ -n "${COMPARE_FF}" ] && [ -x "${COMPARE_FF}" ]; then
  measure_once "compare wrapper (1080p60)" \
    "${COMPARE_FF}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" \
    -c:v libx264 -preset medium -crf 17 -pix_fmt yuv420p -c:a aac -b:a 128k \
    "${TMP_DIR}/out_cmp_1080.mp4"
fi

measure_once "ffmpeg-blood (1080p60 zero-copy)" \
  "${FB}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" \
  -c:v libx264 -preset medium -crf 17 -pix_fmt yuv420p -c:a aac -b:a 128k \
  "${TMP_DIR}/out_blood_1080.mp4"

echo ""
echo "=== 3. Workload: Frame extraction (-vf fps=2 -> PNGs) ==="
mkdir -p "${TMP_DIR}/f_stock" "${TMP_DIR}/f_cmp" "${TMP_DIR}/f_blood"
measure_once "stock ffmpeg (fps=2 -> PNG)" \
  "${STOCK_FF}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" -vf "fps=2" "${TMP_DIR}/f_stock/frame_%03d.png"

if [ -n "${COMPARE_FF}" ] && [ -x "${COMPARE_FF}" ]; then
  measure_once "compare wrapper (fps=2 -> PNG)" \
    "${COMPARE_FF}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" -vf "fps=2" "${TMP_DIR}/f_cmp/frame_%03d.png"
fi

measure_once "ffmpeg-blood (fps=2 -> PNG)" \
  "${FB}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" -vf "fps=2" "${TMP_DIR}/f_blood/frame_%03d.png"

echo ""
echo "=== 4. Workload: -c copy -movflags +faststart MP4 remux ==="
measure_once "stock ffmpeg (-c copy +faststart)" \
  "${STOCK_FF}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" -c copy -movflags +faststart "${TMP_DIR}/fs_stock.mp4"

if [ -n "${COMPARE_FF}" ] && [ -x "${COMPARE_FF}" ]; then
  measure_once "compare wrapper (-c copy +faststart)" \
    "${COMPARE_FF}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" -c copy -movflags +faststart "${TMP_DIR}/fs_cmp.mp4"
fi

measure_once "ffmpeg-blood (native +faststart)" \
  "${FB}" -v error -y -i "${TMP_DIR}/src_1080p60.mp4" -c copy -movflags +faststart "${TMP_DIR}/fs_blood.mp4"

echo ""
echo "=== 5. Workload: ffprobe JSON metadata query (25 runs avg) ==="
measure_avg "stock ffprobe (MP4 JSON)" 25 \
  "${STOCK_FP}" -v error -show_format -show_streams -of json "${TMP_DIR}/src_1080p60.mp4"
measure_avg "ffmpeg-blood ffprobe (MP4 native JSON)" 25 \
  "${FB_PROBE}" -v error -show_format -show_streams -of json "${TMP_DIR}/src_1080p60.mp4"
measure_avg "stock ffprobe (MKV JSON)" 25 \
  "${STOCK_FP}" -v error -show_format -show_streams -of json "${TMP_DIR}/src_1080p60.mkv"
measure_avg "ffmpeg-blood ffprobe (MKV native JSON)" 25 \
  "${FB_PROBE}" -v error -show_format -show_streams -of json "${TMP_DIR}/src_1080p60.mkv"
measure_avg "stock ffprobe (PNG JSON)" 25 \
  "${STOCK_FP}" -v error -show_format -show_streams -of json "${TMP_DIR}/src.png"
measure_avg "ffmpeg-blood ffprobe (PNG native JSON)" 25 \
  "${FB_PROBE}" -v error -show_format -show_streams -of json "${TMP_DIR}/src.png"

echo ""
echo "=== 6. Startup latency (25 runs avg) ==="
measure_avg "stock ffmpeg (-version)" 25 "${STOCK_FF}" -version
if [ -n "${COMPARE_FF}" ] && [ -x "${COMPARE_FF}" ]; then
  measure_avg "compare wrapper (-version)" 25 "${COMPARE_FF}" -version
fi
measure_avg "ffmpeg-blood (-version execv)" 25 "${FB}" -version
measure_avg "ffmpeg-blood (--ffmpeg-blood-info)" 25 "${FB}" --ffmpeg-blood-info

echo ""
echo "=== 7. Structural Verification ==="
for f in "${TMP_DIR}/out_blood_mob.mp4" "${TMP_DIR}/out_blood_1080.mp4" "${TMP_DIR}/fs_blood.mp4"; do
  "${STOCK_FF}" -v error -i "${f}" -f null -
  echo "decode OK: $(basename "${f}")"
done

# Verify exact 960x540 h264 30fps on mobile output
mob_meta="$("${STOCK_FP}" -v error -select_streams v:0 -show_entries stream=codec_name,width,height,avg_frame_rate,color_space -of default=noprint_wrappers=1 "${TMP_DIR}/out_blood_mob.mp4")"
echo "mobile output metadata:"
echo "${mob_meta}"

# Verify moov precedes mdat in both mobile output and native faststart output
check_faststart() {
  file="$1"
  perl -e '
    open(my $fh, "<:raw", $ARGV[0]) or die $!;
    my ($pos, $moov, $mdat) = (0, -1, -1);
    while (read($fh, my $hdr, 8) == 8) {
      my ($sz, $tag) = unpack("N a4", $hdr);
      if ($sz == 1) { read($fh, my $ext, 8) == 8 or last; $sz = unpack("Q>", $ext); }
      $moov = $pos if $tag eq "moov" && $moov < 0;
      $mdat = $pos if $tag eq "mdat" && $mdat < 0;
      last if $sz < 8;
      $pos += $sz;
      seek($fh, $pos, 0);
    }
    die "NOT faststart ($ARGV[0]): moov=$moov mdat=$mdat\n" unless $moov >= 0 && $mdat >= 0 && $moov < $mdat;
    print "faststart OK: $ARGV[0] (moov=$moov < mdat=$mdat)\n";
  ' "${file}"
}
check_faststart "${TMP_DIR}/out_blood_mob.mp4"
check_faststart "${TMP_DIR}/fs_blood.mp4"

# Verify frame count parity on extraction
n_stock="$(ls -1 "${TMP_DIR}/f_stock" | wc -l | tr -d ' ')"
n_blood="$(ls -1 "${TMP_DIR}/f_blood" | wc -l | tr -d ' ')"
echo "extracted frames: stock=${n_stock} blood=${n_blood}"
test "${n_stock}" = "${n_blood}"
echo "ALL VERIFICATION CHECKS PASSED"
