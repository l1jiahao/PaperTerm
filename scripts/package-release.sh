#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

VERSION="${PAPER_TERM_VERSION:-0.1.0}"
BUILD_NUM="${PAPER_TERM_BUILD:-1}"
OUTPUT_DIR="dist"
SKIP_BUILD=0

usage() {
  cat <<'EOF'
Usage: scripts/package-release.sh [options]

Options:
  --version <semver>    Release version string (default: 0.1.0)
  --build <num>         CFBundleVersion build number (default: 1)
  --output-dir <dir>    Output directory for artifacts (default: dist)
  --skip-build          Reuse existing release binary without running scripts/build.sh
  -h, --help            Show this help message

Signing & Notarization Environment Variables (optional):
  DEVELOPER_ID_IDENTITY   Codesign identity (e.g. "Developer ID Application: Name (TEAMID)")
                          When unset, signs cleanly inside-out ad-hoc ("-") for preview builds.
  APPLE_NOTARY_KEY_PATH   Path to App Store Connect API .p8 private key (enables notarytool + stapler)
  APPLE_NOTARY_KEY_ID     App Store Connect API Key ID
  APPLE_NOTARY_ISSUER_ID  App Store Connect API Issuer UUID
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || { echo "Missing value for --version" >&2; exit 2; }
      VERSION="$2"
      shift 2
      ;;
    --build)
      [[ $# -ge 2 ]] || { echo "Missing value for --build" >&2; exit 2; }
      BUILD_NUM="$2"
      shift 2
      ;;
    --output-dir)
      [[ $# -ge 2 ]] || { echo "Missing value for --output-dir" >&2; exit 2; }
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

VERSION="${VERSION#v}"
ARCH="$(uname -m)"

if [[ "${OUTPUT_DIR}" != /* ]]; then
  OUTPUT_DIR="${ROOT_DIR}/${OUTPUT_DIR}"
fi

INFO_TEMPLATE="${ROOT_DIR}/Resources/Info.plist.template"
ENTITLEMENTS="${ROOT_DIR}/Resources/PaperTerm.release.entitlements"
NODE_ENTITLEMENTS="${ROOT_DIR}/Resources/PaperTerm.node.entitlements"

if [[ ! -f "${INFO_TEMPLATE}" ]]; then
  echo "Missing Info.plist template at ${INFO_TEMPLATE}" >&2
  exit 1
fi
if [[ ! -f "${ENTITLEMENTS}" ]]; then
  echo "Missing release entitlements at ${ENTITLEMENTS}" >&2
  exit 1
fi

if [[ "${SKIP_BUILD}" -eq 0 ]]; then
  echo "==> Building PaperTerm (release)..."
  "${ROOT_DIR}/scripts/build.sh" -c release
fi

BUILD_DIR="$(swift build --build-system native --show-bin-path -c release)"
BIN_SRC="${BUILD_DIR}/PaperTermApp"
if [[ ! -x "${BIN_SRC}" ]]; then
  echo "Release binary not found at ${BIN_SRC}" >&2
  exit 1
fi

mkdir -p "${OUTPUT_DIR}"

APP_DIR="${OUTPUT_DIR}/PaperTerm.app"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
DSYM_PATH="${OUTPUT_DIR}/PaperTerm-${VERSION}-${ARCH}.dSYM"
DMG_PATH="${OUTPUT_DIR}/PaperTerm-${VERSION}-${ARCH}.dmg"
ZIP_PATH="${OUTPUT_DIR}/PaperTerm-${VERSION}-${ARCH}.zip"
SUMS_PATH="${OUTPUT_DIR}/SHA256SUMS.txt"

rm -rf "${APP_DIR}" "${DSYM_PATH}" "${DMG_PATH}" "${ZIP_PATH}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

echo "==> Assembling ${APP_DIR} (${VERSION} build ${BUILD_NUM}, ${ARCH})..."
cp "${BIN_SRC}" "${MACOS_DIR}/PaperTermApp"

echo "==> Extracting dSYM and stripping release binary..."
dsymutil "${MACOS_DIR}/PaperTermApp" -o "${DSYM_PATH}"
strip -x "${MACOS_DIR}/PaperTermApp"

# Strip any machine-specific CommandLineTools or Xcode LC_RPATH entries so the app is portable.
while IFS= read -r rpath; do
  [[ -n "${rpath}" ]] || continue
  case "${rpath}" in
    /Library/Developer/CommandLineTools/*|*Xcode*.app/*|/Applications/Xcode*)
      echo "    Removing toolchain LC_RPATH: ${rpath}"
      install_name_tool -delete_rpath "${rpath}" "${MACOS_DIR}/PaperTermApp"
      ;;
  esac
done < <(
  otool -l "${MACOS_DIR}/PaperTermApp" | awk '
    /cmd LC_RPATH/ { in_rpath = 1; next }
    in_rpath && /^[[:space:]]*path / {
      line = $0
      sub(/^[[:space:]]*path /, "", line)
      sub(/ \(offset [0-9]+\)$/, "", line)
      print line
      in_rpath = 0
    }
  '
)

# Copy SwiftPM resource bundles ONLY into Contents/Resources/ (never into PaperTerm.app/ root).
shopt -s nullglob
for bundle in "${BUILD_DIR}"/*.bundle; do
  cp -R "${bundle}" "${RESOURCES_DIR}/"
done
shopt -u nullglob

# Bundle the PaperTerm pi extension inside Contents/Resources/PiExtension.
if [[ -d "${ROOT_DIR}/Resources/PiExtension" ]]; then
  cp -R "${ROOT_DIR}/Resources/PiExtension" "${RESOURCES_DIR}/"
fi

# Bundle LXGW WenKai Mono fonts into Contents/Resources/Fonts/.
if [[ "${PAPER_TERM_SKIP_BUNDLED_FONTS:-0}" != "1" ]]; then
  echo "==> Staging bundled LXGW WenKai Mono fonts..."
  "${ROOT_DIR}/scripts/bundle-fonts.sh"
  mkdir -p "${RESOURCES_DIR}/Fonts"
  cp "${ROOT_DIR}/.vendor/fonts/"*.ttf "${RESOURCES_DIR}/Fonts/"
fi

# Bundle self-contained Node.js 22 + pi CLI runtime into Contents/Resources/Runtime/.
if [[ "${PAPER_TERM_SKIP_BUNDLED_RUNTIME:-0}" != "1" ]]; then
  echo "==> Staging self-contained Node.js + pi runtime..."
  "${ROOT_DIR}/scripts/bundle-runtime.sh"
  ditto "${ROOT_DIR}/.vendor/runtime" "${RESOURCES_DIR}/Runtime"
  rm -f "${RESOURCES_DIR}/Runtime/.stamp"
fi

# Bundle icon and open-source license files into Contents/Resources/.
for optional_res in \
  "${ROOT_DIR}/Resources/AppIcon.icns" \
  "${ROOT_DIR}/LICENSE" \
  "${ROOT_DIR}/THIRD_PARTY_LICENSES.md"; do
  if [[ -f "${optional_res}" ]]; then
    cp "${optional_res}" "${RESOURCES_DIR}/"
  fi
done

# Render Contents/Info.plist from template and validate.
sed \
  -e "s|__VERSION__|${VERSION}|g" \
  -e "s|__BUILD__|${BUILD_NUM}|g" \
  "${INFO_TEMPLATE}" > "${CONTENTS_DIR}/Info.plist"
plutil -lint "${CONTENTS_DIR}/Info.plist" >/dev/null

# Ensure every bundled resource is owner-writable so `xattr -dr com.apple.quarantine` never hits EACCES.
chmod -R u+w "${APP_DIR}"

# Strip Finder/quarantine detritus prior to codesign.
xattr -cr "${APP_DIR}" 2>/dev/null || true

SIGN_IDENTITY="${DEVELOPER_ID_IDENTITY:-}"
IS_DEVELOPER_ID=0
if [[ -n "${SIGN_IDENTITY}" ]]; then
  IS_DEVELOPER_ID=1
fi

is_macho_file() {
  file -b "$1" 2>/dev/null | grep -q "Mach-O"
}

sign_code_item() {
  local target="$1"
  local is_macho_or_runtime="$2"
  local extra_entitlements="${3:-}"
  if [[ "${IS_DEVELOPER_ID}" -eq 1 ]]; then
    if [[ "${is_macho_or_runtime}" == "1" ]]; then
      if [[ -n "${extra_entitlements}" && -f "${extra_entitlements}" ]]; then
        codesign --force --options runtime --timestamp --entitlements "${extra_entitlements}" --sign "${SIGN_IDENTITY}" "${target}"
      else
        codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${target}"
      fi
    else
      codesign --force --timestamp --sign "${SIGN_IDENTITY}" "${target}"
    fi
  else
    codesign --force --sign - "${target}"
  fi
}

echo "==> Signing ${APP_DIR} ($([[ "${IS_DEVELOPER_ID}" -eq 1 ]] && echo "Developer ID: ${SIGN_IDENTITY}" || echo "ad-hoc preview"))..."

# Inside-out signing: nested frameworks/dylibs/Mach-O binaries/bundles first, app bundle last (NO --deep).
if [[ -d "${CONTENTS_DIR}/Frameworks" ]]; then
  while IFS= read -r -d '' item; do
    if [[ -d "${item}" ]] || is_macho_file "${item}"; then
      sign_code_item "${item}" "1"
    fi
  done < <(find "${CONTENTS_DIR}/Frameworks" -depth \( -name "*.dylib" -o -name "*.so" -o -name "*.framework" \) -print0)
fi

if [[ -d "${RESOURCES_DIR}" ]]; then
  while IFS= read -r -d '' bin; do
    if is_macho_file "${bin}"; then
      if [[ "${bin}" == */Runtime/bin/node ]]; then
        sign_code_item "${bin}" "1" "${NODE_ENTITLEMENTS}"
      else
        sign_code_item "${bin}" "1"
      fi
    fi
  done < <(find "${RESOURCES_DIR}" -type f \( -name "*.dylib" -o -name "*.so" -o -name "*.node" -o -path "*/Runtime/bin/node" \) -print0)

  while IFS= read -r -d '' nested_bundle; do
    if [[ -d "${nested_bundle}/Contents/MacOS" ]]; then
      sign_code_item "${nested_bundle}" "1"
    else
      sign_code_item "${nested_bundle}" "0"
    fi
  done < <(find "${RESOURCES_DIR}" -maxdepth 2 -type d -name "*.bundle" -print0)
fi

if [[ "${IS_DEVELOPER_ID}" -eq 1 ]]; then
  codesign --force --options runtime --timestamp \
    --entitlements "${ENTITLEMENTS}" \
    --sign "${SIGN_IDENTITY}" \
    "${APP_DIR}"
else
  codesign --force --sign - "${APP_DIR}"
fi

echo "==> Verifying signature..."
codesign --verify --deep --strict --verbose=2 "${APP_DIR}"

SHOULD_NOTARIZE=0
if [[ "${IS_DEVELOPER_ID}" -eq 1 \
   && -n "${APPLE_NOTARY_KEY_PATH:-}" \
   && -n "${APPLE_NOTARY_KEY_ID:-}" \
   && -n "${APPLE_NOTARY_ISSUER_ID:-}" ]]; then
  SHOULD_NOTARIZE=1
fi

STAGING_TMP="$(mktemp -d "${OUTPUT_DIR}/.paperterm-stage.XXXXXX")"
trap 'rm -rf "${STAGING_TMP}"' EXIT

if [[ "${SHOULD_NOTARIZE}" -eq 1 ]]; then
  echo "==> Submitting app bundle for Apple notarization..."
  NOTARY_APP_ZIP="${STAGING_TMP}/PaperTerm-notary.zip"
  ditto -c -k --keepParent "${APP_DIR}" "${NOTARY_APP_ZIP}"
  xcrun notarytool submit "${NOTARY_APP_ZIP}" \
    --key "${APPLE_NOTARY_KEY_PATH}" \
    --key-id "${APPLE_NOTARY_KEY_ID}" \
    --issuer "${APPLE_NOTARY_ISSUER_ID}" \
    --wait
  echo "==> Stapling notarization ticket to ${APP_DIR}..."
  xcrun stapler staple "${APP_DIR}"
  xcrun stapler validate "${APP_DIR}"
fi

echo "==> Creating ${ZIP_PATH}..."
ditto -c -k --keepParent "${APP_DIR}" "${ZIP_PATH}"

echo "==> Creating ${DMG_PATH}..."
DMG_STAGE="${STAGING_TMP}/dmg"
mkdir -p "${DMG_STAGE}"
ditto "${APP_DIR}" "${DMG_STAGE}/PaperTerm.app"
ln -s /Applications "${DMG_STAGE}/Applications"

if [[ "${IS_DEVELOPER_ID}" -eq 0 ]]; then
  cat > "${DMG_STAGE}/首次打开说明 (First Launch).txt" <<'EOF'
PaperTerm 预览版首次打开说明 / First Launch Note
================================================

1. 将 PaperTerm.app 拖入右侧 Applications（应用程序）文件夹。
   Drag PaperTerm.app into the Applications folder.

2. 如果 macOS 弹出“无法打开 PaperTerm”或“文件已损坏，无法打开”提示：
   这是因为当前预览版尚未进行 Apple Developer ID 公证。
   打开「终端 (Terminal)」，复制并运行以下命令一次即可正常打开：

   xattr -dr com.apple.quarantine /Applications/PaperTerm.app

   If macOS Gatekeeper says "PaperTerm is damaged and can't be opened",
   this preview build is ad-hoc signed (not yet Apple notarized).
   Run this command once in Terminal after copying to /Applications:

   xattr -dr com.apple.quarantine /Applications/PaperTerm.app
EOF
fi

hdiutil create \
  -volname "PaperTerm ${VERSION}" \
  -srcfolder "${DMG_STAGE}" \
  -ov \
  -format ULFO \
  "${DMG_PATH}"

if [[ "${IS_DEVELOPER_ID}" -eq 1 ]]; then
  codesign --force --timestamp --sign "${SIGN_IDENTITY}" "${DMG_PATH}"
  if [[ "${SHOULD_NOTARIZE}" -eq 1 ]]; then
    echo "==> Notarizing and stapling ${DMG_PATH}..."
    xcrun notarytool submit "${DMG_PATH}" \
      --key "${APPLE_NOTARY_KEY_PATH}" \
      --key-id "${APPLE_NOTARY_KEY_ID}" \
      --issuer "${APPLE_NOTARY_ISSUER_ID}" \
      --wait
    xcrun stapler staple "${DMG_PATH}"
    xcrun stapler validate "${DMG_PATH}"
  fi
fi

echo "==> Generating ${SUMS_PATH}..."
(
  cd "${OUTPUT_DIR}"
  shasum -a 256 "$(basename "${DMG_PATH}")" "$(basename "${ZIP_PATH}")" > "${SUMS_PATH}"
)

echo "==> Release packaging complete:"
echo "    App:      ${APP_DIR}"
echo "    dSYM:     ${DSYM_PATH}"
echo "    DMG:      ${DMG_PATH}"
echo "    ZIP:      ${ZIP_PATH}"
echo "    SHA256:   ${SUMS_PATH}"
