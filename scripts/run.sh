#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

CONFIG="debug"
ARGS=()
for arg in "$@"; do
  if [[ "${arg}" == "--release" ]]; then
    CONFIG="release"
  else
    ARGS+=("${arg}")
  fi
done

"${ROOT_DIR}/scripts/build.sh" -c "${CONFIG}"

BUILD_DIR="$(swift build --build-system native --show-bin-path -c "${CONFIG}")"
APP_DIR="${ROOT_DIR}/PaperTerm.app"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
INFO_TEMPLATE="${ROOT_DIR}/Resources/Info.plist.template"

if [[ ! -f "${INFO_TEMPLATE}" ]]; then
  echo "Missing Info.plist template at ${INFO_TEMPLATE}" >&2
  exit 1
fi

APP_VERSION="${PAPER_TERM_VERSION:-0.1.0}"
APP_VERSION="${APP_VERSION#v}"
APP_BUILD="${PAPER_TERM_BUILD:-1}"

rm -rf "${APP_DIR}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BUILD_DIR}/PaperTermApp" "${MACOS_DIR}/PaperTermApp"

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

# Bundle LXGW WenKai Mono fonts into Contents/Resources/Fonts/ (registered via ATSApplicationFontsPath).
if [[ "${PAPER_TERM_SKIP_BUNDLED_FONTS:-0}" != "1" ]]; then
  "${ROOT_DIR}/scripts/bundle-fonts.sh"
  mkdir -p "${RESOURCES_DIR}/Fonts"
  cp "${ROOT_DIR}/.vendor/fonts/"*.ttf "${RESOURCES_DIR}/Fonts/"
fi

# Bundle self-contained Node.js 22 + pi CLI runtime into Contents/Resources/Runtime/.
if [[ "${PAPER_TERM_SKIP_BUNDLED_RUNTIME:-0}" != "1" ]]; then
  "${ROOT_DIR}/scripts/bundle-runtime.sh"
  ditto "${ROOT_DIR}/.vendor/runtime" "${RESOURCES_DIR}/Runtime"
  rm -f "${RESOURCES_DIR}/Runtime/.stamp"
fi

# Bundle optional app icon and license files when present.
for optional_res in \
  "${ROOT_DIR}/Resources/AppIcon.icns" \
  "${ROOT_DIR}/LICENSE" \
  "${ROOT_DIR}/THIRD_PARTY_LICENSES.md"; do
  if [[ -f "${optional_res}" ]]; then
    cp "${optional_res}" "${RESOURCES_DIR}/"
  fi
done

# Render Contents/Info.plist from template.
sed \
  -e "s|__VERSION__|${APP_VERSION}|g" \
  -e "s|__BUILD__|${APP_BUILD}|g" \
  "${INFO_TEMPLATE}" > "${CONTENTS_DIR}/Info.plist"
plutil -lint "${CONTENTS_DIR}/Info.plist" >/dev/null

# Ensure every bundled resource is owner-writable so `xattr -dr com.apple.quarantine` never hits EACCES.
chmod -R u+w "${APP_DIR}"

# Remove any Finder/quarantine detritus before signing.
xattr -cr "${APP_DIR}" 2>/dev/null || true

is_macho_file() {
  file -b "$1" 2>/dev/null | grep -q "Mach-O"
}

# Clean inside-out ad-hoc signing (never use --deep when signing; fail fast on error).
sign_inside_out_adhoc() {
  local app_bundle="$1"
  local contents="${app_bundle}/Contents"

  if [[ -d "${contents}/Frameworks" ]]; then
    while IFS= read -r -d '' item; do
      if [[ -d "${item}" ]] || is_macho_file "${item}"; then
        codesign --force --sign - "${item}"
      fi
    done < <(find "${contents}/Frameworks" -depth \( -name "*.dylib" -o -name "*.so" -o -name "*.framework" \) -print0)
  fi

  if [[ -d "${contents}/Resources" ]]; then
    while IFS= read -r -d '' bin; do
      if is_macho_file "${bin}"; then
        codesign --force --sign - "${bin}"
      fi
    done < <(find "${contents}/Resources" -type f \( -name "*.dylib" -o -name "*.so" -o -name "*.node" -o -path "*/Runtime/bin/node" \) -print0)

    while IFS= read -r -d '' nested_bundle; do
      codesign --force --sign - "${nested_bundle}"
    done < <(find "${contents}/Resources" -maxdepth 2 -type d -name "*.bundle" -print0)
  fi

  codesign --force --sign - "${app_bundle}"
}

sign_inside_out_adhoc "${APP_DIR}"
codesign --verify --deep --strict --verbose=2 "${APP_DIR}"

if [[ "${PAPER_TERM_BUNDLE_ONLY:-0}" == "1" ]]; then
  echo "Bundled ${APP_DIR} (${APP_VERSION} build ${APP_BUILD})"
  exit 0
fi

if [[ ${#ARGS[@]} -gt 0 ]]; then
  exec "${MACOS_DIR}/PaperTermApp" "${ARGS[@]}"
else
  exec "${MACOS_DIR}/PaperTermApp"
fi
