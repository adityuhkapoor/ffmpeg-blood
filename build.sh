#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"

OUT="${OUT:-./ffmpeg-blood}"
BLOOD_BIN="${BLOOD:-blood}"
if ! command -v "$BLOOD_BIN" >/dev/null 2>&1; then
  if [[ -x "$HOME/.local/bin/blood" ]]; then
    BLOOD_BIN="$HOME/.local/bin/blood"
  elif [[ -x "$HOME/.blood/bin/blood" ]]; then
    BLOOD_BIN="$HOME/.blood/bin/blood"
  else
    echo "error: blood compiler not found on PATH (or ~/.local/bin/blood)" >&2
    exit 1
  fi
fi

mkdir -p .build/lib
clang -O2 -fobjc-arc -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations \
  -mmacosx-version-min=14.0 -c c/macos_media.m -o .build/lib/macos_media.o
ar rcs .build/lib/libffmpeg_blood_macos.a .build/lib/macos_media.o

BLOOD_CPU=native "$BLOOD_BIN" build --release --opt 3 --lto thin -o "$OUT"
chmod +x "$OUT"
echo "Built $OUT"
