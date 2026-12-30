#!/bin/sh
set -eu

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN_DIR="${HOME}/.local/bin"
TARGET_BIN="${REPO_DIR}/ffmpeg-blood"
INSTALL_SHIMS=0

for arg in "$@"; do
  case "${arg}" in
    --replace-path-shims)
      INSTALL_SHIMS=1
      ;;
    -h|--help)
      echo "Usage: ./install.sh [--replace-path-shims]"
      echo ""
      echo "Builds ffmpeg-blood (with macOS AVFoundation shim), runs blood test,"
      echo "atomically installs ~/.local/bin/ffmpeg-blood, and links ~/.local/bin/ffprobe-blood."
      echo "Pass --replace-path-shims to also link ~/.local/bin/ffmpeg and ~/.local/bin/ffprobe."
      exit 0
      ;;
    *)
      echo "unknown option: ${arg}" >&2
      exit 1
      ;;
  esac
done

BLOOD_BIN="${BLOOD:-blood}"
if ! command -v "${BLOOD_BIN}" >/dev/null 2>&1; then
  if [ -x "${HOME}/.local/bin/blood" ]; then
    BLOOD_BIN="${HOME}/.local/bin/blood"
  elif [ -x "${HOME}/.blood/bin/blood" ]; then
    BLOOD_BIN="${HOME}/.blood/bin/blood"
  else
    echo "error: blood compiler not found on PATH (or ~/.blood/bin/blood)" >&2
    exit 1
  fi
fi

echo "[install] building release binary in ${REPO_DIR}..."
(cd "${REPO_DIR}" && ./build.sh && "${BLOOD_BIN}" test)

mkdir -p "${BIN_DIR}"
TMP_BIN="${BIN_DIR}/ffmpeg-blood.tmp.$$"
cp "${TARGET_BIN}" "${TMP_BIN}"
chmod +x "${TMP_BIN}"
mv -f "${TMP_BIN}" "${BIN_DIR}/ffmpeg-blood"
echo "[install] atomically installed ${BIN_DIR}/ffmpeg-blood"

ln -sfn "${BIN_DIR}/ffmpeg-blood" "${BIN_DIR}/ffprobe-blood"
echo "[install] linked ${BIN_DIR}/ffprobe-blood -> ${BIN_DIR}/ffmpeg-blood"

if [ "${INSTALL_SHIMS}" -eq 1 ]; then
  for name in ffmpeg ffprobe; do
    LINK_PATH="${BIN_DIR}/${name}"
    if [ -e "${LINK_PATH}" ] && [ ! -L "${LINK_PATH}" ]; then
      BAK="${LINK_PATH}.bak-$(date -u +%Y%m%dT%H%M%SZ)"
      echo "[install] backing up existing ${LINK_PATH} -> ${BAK}"
      mv "${LINK_PATH}" "${BAK}"
    fi
    ln -sfn "${BIN_DIR}/ffmpeg-blood" "${LINK_PATH}"
    echo "[install] linked ${LINK_PATH} -> ${BIN_DIR}/ffmpeg-blood"
  done
else
  echo "[install] existing ~/.local/bin/ffmpeg left untouched (pass --replace-path-shims to replace PATH shims)"
fi

"${BIN_DIR}/ffmpeg-blood" --ffmpeg-blood-info
