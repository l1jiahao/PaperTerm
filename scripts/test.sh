#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

"${ROOT_DIR}/scripts/build-mupdf.sh" >/dev/null

DEV_DIR="$(xcode-select -p)"
EXTRA_ARGS=(--build-system native)
if [[ "${DEV_DIR}" == *CommandLineTools* ]]; then
  EXTRA_ARGS+=(
    --disable-xctest
    --enable-swift-testing
    -Xswiftc "-F${DEV_DIR}/Library/Developer/Frameworks"
    -Xlinker "-F${DEV_DIR}/Library/Developer/Frameworks"
    -Xlinker -rpath -Xlinker "${DEV_DIR}/Library/Developer/Frameworks"
    -Xlinker -rpath -Xlinker "${DEV_DIR}/Library/Developer/usr/lib"
  )
fi

STDERR_LOG="$(mktemp)"
trap 'rm -f "${STDERR_LOG}"' EXIT

set +e
swift test "${EXTRA_ARGS[@]}" "$@" 2>"${STDERR_LOG}"
STATUS=$?
set -e

if [[ -s "${STDERR_LOG}" ]]; then
  cat "${STDERR_LOG}" >&2
fi

if [[ ${STATUS} -ne 0 ]]; then
  exit "${STATUS}"
fi

if grep -nE 'UNHANDLED EXCEPTION!|found duplicate fz_icc_link' "${STDERR_LOG}" >&2; then
  echo "FAIL: Forbidden MuPDF/runtime error detected in test stderr." >&2
  exit 1
fi
