#!/usr/bin/env bash
set -euo pipefail

# Prepares bundled LXGW WenKai Mono (v1.501, SIL OFL 1.1) font files in `.vendor/fonts/`
# for embedding into `PaperTerm.app/Contents/Resources/Fonts/`.
# Uses verified local copies when present, otherwise downloads from the official GitHub Release.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FONT_VERSION="v1.501"
OUT_DIR="${ROOT_DIR}/.vendor/fonts"
BASE_URL="https://github.com/lxgw/LxgwWenKai/releases/download/${FONT_VERSION}"

FORCE=0
if [[ "${1:-}" == "--force" ]]; then
  FORCE=1
fi

mkdir -p "${OUT_DIR}"

ensure_font() {
  local filename="$1"
  local expected_sha="$2"
  local dest="${OUT_DIR}/${filename}"

  if [[ "${FORCE}" -eq 0 && -f "${dest}" ]]; then
    local existing_sha
    existing_sha="$(shasum -a 256 "${dest}" | awk '{print $1}')"
    if [[ "${existing_sha}" == "${expected_sha}" ]]; then
      return 0
    fi
  fi

  # Fast path: reuse verified local font if already installed on the build machine.
  local local_candidates=(
    "${HOME}/Library/Fonts/${filename}"
    "/Library/Fonts/${filename}"
  )
  for candidate in "${local_candidates[@]}"; do
    if [[ -f "${candidate}" ]]; then
      local local_sha
      local_sha="$(shasum -a 256 "${candidate}" | awk '{print $1}')"
      if [[ "${local_sha}" == "${expected_sha}" ]]; then
        cp "${candidate}" "${dest}.tmp"
        mv "${dest}.tmp" "${dest}"
        echo "Staged verified local font ${filename} -> ${dest}"
        return 0
      fi
    fi
  done

  echo "Downloading ${filename} (${FONT_VERSION})..."
  curl --http1.1 -fL --retry 3 --connect-timeout 20 \
    -o "${dest}.tmp" "${BASE_URL}/${filename}"

  local actual_sha
  actual_sha="$(shasum -a 256 "${dest}.tmp" | awk '{print $1}')"
  if [[ "${actual_sha}" != "${expected_sha}" ]]; then
    rm -f "${dest}.tmp"
    echo "Checksum mismatch for ${filename}: expected ${expected_sha}, got ${actual_sha}" >&2
    exit 1
  fi
  mv "${dest}.tmp" "${dest}"
  echo "Downloaded verified font ${filename} -> ${dest}"
}

ensure_font "LXGWWenKaiMono-Regular.ttf" "d4346b94028c1f2bb44c7cd330afc5433a0cf810f742cd31ea9eea7348796fbc"
ensure_font "LXGWWenKaiMono-Medium.ttf"  "68074a00377051c93b1e9d552321a1da788ad2abe84f3ee4dba03d8be4836808"

echo "Bundled fonts ready in ${OUT_DIR} ($(du -sh "${OUT_DIR}" | awk '{print $1}'))"
