#!/bin/bash
# Tests for blood-guard.sh and blood-post-nudge.sh enforcement of ffmpeg-blood.
set -euo pipefail

GUARD="${BLOOD_GUARD_HOOK:-$HOME/.claude/hooks/blood-guard.sh}"
NUDGE="${BLOOD_NUDGE_HOOK:-$HOME/.claude/hooks/blood-post-nudge.sh}"
if [[ ! -f "$GUARD" || ! -f "$NUDGE" ]]; then
  echo "skip: blood hooks not installed at $GUARD / $NUDGE"
  exit 0
fi

FAIL=0
expect_guard() {
  local want=$1 desc=$2 cmd=$3 cwd=${4:-/tmp}
  local payload
  payload=$(jq -n --arg c "$cmd" --arg d "$cwd" '{tool_input:{command:$c},cwd:$d}')
  local out rc=0
  out=$(printf '%s' "$payload" | bash "$GUARD" 2>&1) || rc=$?
  if [[ "$want" == "deny" && "$rc" -ne 2 ]]; then
    echo "FAIL [expected deny(2), got $rc]: $desc :: $cmd" >&2
    FAIL=1
  elif [[ "$want" == "allow" && "$rc" -ne 0 ]]; then
    echo "FAIL [expected allow(0), got $rc]: $desc :: $cmd :: $out" >&2
    FAIL=1
  else
    echo "PASS [$want]: $desc"
  fi
}

expect_guard deny  "upstream homebrew ffmpeg"     "/opt/homebrew/bin/ffmpeg -i a.mp4 b.mp4"
expect_guard deny  "upstream homebrew ffprobe"    "/opt/homebrew/bin/ffprobe a.mp4"
expect_guard deny  "upstream opt ffmpeg"          "/opt/homebrew/opt/ffmpeg/bin/ffmpeg -version"
expect_guard deny  "ffmpeg passthrough env var"   "FFMPEG_BLOOD_PASSTHROUGH=1 ffmpeg -i a.mp4 b.mp4"
expect_guard deny  "ffmpeg raw env var"           "FFMPEG_RAW=1 ffmpeg -i a.mp4 b.mp4"
expect_guard deny  "wrapped shell upstream"       "sh -c '/opt/homebrew/bin/ffmpeg -i a.mp4 b.mp4'"
expect_guard allow "blood-native ffmpeg-blood"    "ffmpeg-blood probe a.mp4 --json"
expect_guard allow "blood-native ffprobe-blood"   "ffprobe-blood -v error -print_format json -show_format a.mp4"
expect_guard allow "blood-native ffmpeg symlink"  "ffmpeg -i a.mp4 b.mp4"
expect_guard allow "blood-native ffprobe symlink" "ffprobe -show_format a.mp4"

# Test blood-post-nudge.sh detects fresh ffmpeg-blood gap entries
TMP_HOME="$(mktemp -d)"
trap 'rm -rf "$TMP_HOME"' EXIT
mkdir -p "$TMP_HOME/.cache/ffmpeg-blood"
LOG="$TMP_HOME/.cache/ffmpeg-blood/fallbacks.jsonl"
SID="test-fb-nudge-$$"
rm -f "/tmp/blood-post-nudge-${UID}/${SID}.state"

touch "$LOG"
OUT1=$(printf '{"session_id":"%s"}' "$SID" | HOME="$TMP_HOME" bash "$NUDGE")
if [[ -n "$OUT1" ]]; then
  echo "FAIL [nudge should be silent on first run]: $OUT1" >&2
  FAIL=1
else
  echo "PASS [nudge]: silent on initial seed"
fi

echo '{"ts":1,"tool":"ffmpeg-blood","mode":"sw-plan","reason":"test_gap","summary":"-i .mp4","elapsed_ms":0}' >> "$LOG"
OUT2=$(printf '{"session_id":"%s"}' "$SID" | HOME="$TMP_HOME" bash "$NUDGE")
if echo "$OUT2" | jq -e '.hookSpecificOutput.additionalContext | contains("ffmpeg-blood") and contains("test_gap")' >/dev/null 2>&1; then
  echo "PASS [nudge]: emits ffmpeg-blood PR nudge on fresh gap"
else
  echo "FAIL [nudge]: missing expected additionalContext: $OUT2" >&2
  FAIL=1
fi

rm -f "/tmp/blood-post-nudge-${UID}/${SID}.state"
exit "$FAIL"
