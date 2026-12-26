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

exec swift test "${EXTRA_ARGS[@]}" "$@"
