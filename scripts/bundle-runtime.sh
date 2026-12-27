#!/usr/bin/env bash
set -euo pipefail

# Builds a self-contained portable Node.js 22 + `@earendil-works/pi-coding-agent` runtime
# under `.vendor/runtime/` for embedding into `PaperTerm.app/Contents/Resources/Runtime/`.
# Zero Homebrew / system Node dependencies on target user machines.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NODE_VERSION="${PAPER_TERM_NODE_VERSION:-22.24.0}"
PI_VERSION="${PAPER_TERM_PI_VERSION:-1.7.0}"

HOST_ARCH="$(uname -m)"
case "${HOST_ARCH}" in
  arm64)
    NODE_ARCH="arm64"
    NODE_SHA256="3c50870c74752340f1413be9b5005f1b1d71dbbe8e1a890a9425568614a75b5b"
    TARGET_PREBUILD="darwin-arm64"
    ;;
  x86_64)
    NODE_ARCH="x64"
    NODE_SHA256="c31d8e8e0312aa534472f9bbc08745cc00df11ec32038a29a52c34a486478741"
    TARGET_PREBUILD="darwin-x64"
    ;;
  *)
    echo "Unsupported macOS architecture: ${HOST_ARCH}" >&2
    exit 1
    ;;
esac

VENDOR_DIR="${ROOT_DIR}/.vendor"
CACHE_DIR="${VENDOR_DIR}/cache"
OUT_DIR="${VENDOR_DIR}/runtime"
STAMP_FILE="${OUT_DIR}/.stamp"
EXPECTED_STAMP="node=${NODE_VERSION}|pi=${PI_VERSION}|arch=${NODE_ARCH}"

FORCE=0
if [[ "${1:-}" == "--force" ]]; then
  FORCE=1
fi

if [[ "${FORCE}" -eq 0 \
   && -f "${STAMP_FILE}" \
   && "$(cat "${STAMP_FILE}")" == "${EXPECTED_STAMP}" \
   && -x "${OUT_DIR}/bin/node" \
   && -x "${OUT_DIR}/bin/pi" \
   && -f "${OUT_DIR}/pi-agent/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js" ]]; then
  echo "Bundled runtime ready in ${OUT_DIR} (${EXPECTED_STAMP})"
  exit 0
fi

mkdir -p "${CACHE_DIR}"

NODE_DIST_NAME="node-v${NODE_VERSION}-darwin-${NODE_ARCH}"
NODE_TARBALL="${CACHE_DIR}/${NODE_DIST_NAME}.tar.gz"
NODE_URL="https://nodejs.org/dist/v${NODE_VERSION}/${NODE_DIST_NAME}.tar.gz"

if [[ ! -f "${NODE_TARBALL}" ]]; then
  echo "Downloading portable Node.js v${NODE_VERSION} (${NODE_ARCH})..."
  curl --http1.1 -fL --retry 3 --connect-timeout 20 -o "${NODE_TARBALL}.tmp" "${NODE_URL}"
  mv "${NODE_TARBALL}.tmp" "${NODE_TARBALL}"
fi

ACTUAL_NODE_SHA="$(shasum -a 256 "${NODE_TARBALL}" | awk '{print $1}')"
if [[ "${NODE_VERSION}" == "22.24.0" && "${ACTUAL_NODE_SHA}" != "${NODE_SHA256}" ]]; then
  echo "Checksum mismatch for ${NODE_TARBALL}: expected ${NODE_SHA256}, got ${ACTUAL_NODE_SHA}" >&2
  exit 1
fi

STAGE_DIR="$(mktemp -d "${VENDOR_DIR}/.runtime-stage.XXXXXX")"
trap 'rm -rf "${STAGE_DIR}"' EXIT

mkdir -p "${STAGE_DIR}/out/bin" "${STAGE_DIR}/out/pi-agent"

echo "Extracting standalone Node.js binary..."
tar -xzf "${NODE_TARBALL}" -C "${STAGE_DIR}" "${NODE_DIST_NAME}/bin/node"
cp "${STAGE_DIR}/${NODE_DIST_NAME}/bin/node" "${STAGE_DIR}/out/bin/node"
chmod 755 "${STAGE_DIR}/out/bin/node"

# Verify zero non-system dylib links (never ship a Homebrew-linked node binary).
if otool -L "${STAGE_DIR}/out/bin/node" | grep -E '/opt/homebrew|/usr/local|/nix' >/dev/null; then
  echo "ERROR: Node binary has non-system dynamic library dependencies:" >&2
  otool -L "${STAGE_DIR}/out/bin/node" >&2
  exit 1
fi

# Stage @earendil-works/pi-coding-agent production node_modules.
LOCAL_PI_REL="${HOME}/.pi/agent/install/releases/${PI_VERSION}"
if [[ -d "${LOCAL_PI_REL}/node_modules/@earendil-works/pi-coding-agent" \
   && -f "${LOCAL_PI_REL}/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js" \
   && "${PAPER_TERM_FORCE_NPM_INSTALL:-0}" != "1" ]]; then
  echo "Staging @earendil-works/pi-coding-agent@${PI_VERSION} from verified local release..."
  ditto "${LOCAL_PI_REL}/node_modules" "${STAGE_DIR}/out/pi-agent/node_modules"
else
  echo "Installing @earendil-works/pi-coding-agent@${PI_VERSION} via npm..."
  tar -xzf "${NODE_TARBALL}" -C "${STAGE_DIR}" "${NODE_DIST_NAME}"
  PORTABLE_BIN="${STAGE_DIR}/${NODE_DIST_NAME}/bin"
  cat > "${STAGE_DIR}/out/pi-agent/package.json" <<EOF
{
  "name": "paperterm-bundled-pi",
  "version": "${PI_VERSION}",
  "private": true,
  "dependencies": {
    "@earendil-works/pi-coding-agent": "${PI_VERSION}"
  },
  "overrides": {
    "protobufjs": "7.6.6"
  }
}
EOF
  (
    cd "${STAGE_DIR}/out/pi-agent"
    PATH="${PORTABLE_BIN}:${PATH}" npm install --omit=dev --no-audit --no-fund --loglevel=warn
  )
fi

if [[ ! -f "${STAGE_DIR}/out/pi-agent/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js" ]]; then
  echo "ERROR: Missing pi CLI entrypoint in staged runtime." >&2
  exit 1
fi

echo "Pruning source maps and foreign-OS native prebuilds..."
find "${STAGE_DIR}/out/pi-agent/node_modules" -type f -name "*.map" -delete

# Prune foreign-OS / foreign-arch native prebuild directories (keep only TARGET_PREBUILD).
while IFS= read -r -d '' prebuild_dir; do
  for sub in "${prebuild_dir}"/*; do
    [[ -d "${sub}" ]] || continue
    base="$(basename "${sub}")"
    if [[ "${base}" != "${TARGET_PREBUILD}" ]]; then
      rm -rf "${sub}"
    fi
  done
done < <(find "${STAGE_DIR}/out/pi-agent/node_modules" -type d -name "prebuilds" -print0)

# Remove now-empty foreign platform wrapper folders under pi-tui/native/{linux,win32}.
PI_TUI_NATIVE="${STAGE_DIR}/out/pi-agent/node_modules/@earendil-works/pi-tui/native"
if [[ -d "${PI_TUI_NATIVE}" ]]; then
  rm -rf "${PI_TUI_NATIVE}/linux" "${PI_TUI_NATIVE}/win32"
fi

# Generate self-contained POSIX launcher that always prefers sibling bundled `node`.
cat > "${STAGE_DIR}/out/bin/pi" <<'EOF'
#!/bin/sh
set -e
SCRIPT_PATH="$0"
while [ -L "$SCRIPT_PATH" ]; do
  LINK_TARGET=$(readlink "$SCRIPT_PATH")
  case "$LINK_TARGET" in
    /*) SCRIPT_PATH="$LINK_TARGET" ;;
    *) SCRIPT_PATH="$(dirname -- "$SCRIPT_PATH")/$LINK_TARGET" ;;
  esac
done
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)
RUNTIME_ROOT=$(dirname -- "$SCRIPT_DIR")
export PATH="$SCRIPT_DIR:$PATH"
exec "$SCRIPT_DIR/node" "$RUNTIME_ROOT/pi-agent/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js" "$@"
EOF
chmod 755 "${STAGE_DIR}/out/bin/pi"

# Remove any stray broken symlinks under node_modules/.bin that confuse codesign/notarization.
rm -rf "${STAGE_DIR}/out/pi-agent/node_modules/.bin"

# Smoke-verify the staged standalone runtime with a stripped PATH (no Homebrew/system node).
VER_OUT="$(PATH="/usr/bin:/bin" "${STAGE_DIR}/out/bin/pi" --version 2>&1 || true)"
if [[ -z "${VER_OUT}" ]]; then
  echo "ERROR: Staged bundled pi failed --version check." >&2
  exit 1
fi
echo "Verified staged bundled pi: ${VER_OUT}"

printf '%s\n' "${EXPECTED_STAMP}" > "${STAGE_DIR}/out/.stamp"

rm -rf "${OUT_DIR}"
mv "${STAGE_DIR}/out" "${OUT_DIR}"
echo "Bundled runtime ready in ${OUT_DIR} ($(du -sh "${OUT_DIR}" | awk '{print $1}'))"
