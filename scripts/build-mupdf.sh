#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MUPDF_VERSION="1.28.7"
MUPDF_SHA256="4052527c5064dc15033f8c2d842665afd409be520c9f52945ef703e5dec9d3ea"
MUPDF_URL="https://mupdf.com/downloads/archive/mupdf-${MUPDF_VERSION}-source.tar.gz"

VENDOR_DIR="${ROOT_DIR}/.vendor"
CACHE_DIR="${VENDOR_DIR}/cache"
SRC_DIR="${VENDOR_DIR}/src/mupdf-${MUPDF_VERSION}-source"
OUT_DIR="${VENDOR_DIR}/mupdf"
TARBALL="${CACHE_DIR}/mupdf-${MUPDF_VERSION}-source.tar.gz"

if [[ -f "${OUT_DIR}/lib/libmupdf_all.a" && -f "${OUT_DIR}/include/mupdf/fitz.h" && "${1:-}" != "--force" ]]; then
  echo "MuPDF ${MUPDF_VERSION} already built at ${OUT_DIR}"
  exit 0
fi

mkdir -p "${CACHE_DIR}" "${VENDOR_DIR}/src"

if [[ ! -f "${TARBALL}" ]]; then
  echo "Downloading MuPDF ${MUPDF_VERSION}..."
  curl --http1.1 -fL --retry 3 --connect-timeout 20 -o "${TARBALL}.tmp" "${MUPDF_URL}"
  mv "${TARBALL}.tmp" "${TARBALL}"
fi

ACTUAL_SHA="$(shasum -a 256 "${TARBALL}" | awk '{print $1}')"
if [[ "${ACTUAL_SHA}" != "${MUPDF_SHA256}" ]]; then
  echo "Checksum mismatch for ${TARBALL}: expected ${MUPDF_SHA256}, got ${ACTUAL_SHA}" >&2
  exit 1
fi

if [[ ! -d "${SRC_DIR}" ]]; then
  echo "Extracting MuPDF ${MUPDF_VERSION}..."
  tar -xzf "${TARBALL}" -C "${VENDOR_DIR}/src"
fi

SDKROOT="$(xcrun --show-sdk-path)"
export SDKROOT
JOBS="$(sysctl -n hw.ncpu)"
echo "Building static MuPDF libraries with ${JOBS} jobs..."
make -C "${SRC_DIR}" \
  -j"${JOBS}" \
  build=release \
  CC="xcrun clang" \
  CXX="xcrun clang++ -isystem ${SDKROOT}/usr/include/c++/v1" \
  USE_SYSTEM_LIBS=no \
  HAVE_LIBCRYPTO=no \
  HAVE_SYS_LIBARCHIVE=no \
  HAVE_X11=no \
  HAVE_GLUT=no \
  HAVE_CURL=no \
  USE_TESSERACT=no \
  USE_LEPTONICA=no \
  HAVE_PTHREAD=yes \
  XCFLAGS="-O3 -fPIC -mmacosx-version-min=14.0 -isysroot ${SDKROOT}" \
  XCXXFLAGS="-O3 -fPIC -mmacosx-version-min=14.0 -isysroot ${SDKROOT}" \
  libs

rm -rf "${OUT_DIR}"
mkdir -p "${OUT_DIR}/lib" "${OUT_DIR}/include"
cp -R "${SRC_DIR}/include/mupdf" "${OUT_DIR}/include/"

# Combine libmupdf.a and libmupdf-third.a into a single self-contained archive.
STATIC_LIBS=()
for lib in libmupdf.a libmupdf-third.a libmupdf-pkcs7.a; do
  if [[ -f "${SRC_DIR}/build/release/${lib}" ]]; then
    STATIC_LIBS+=("${SRC_DIR}/build/release/${lib}")
  fi
done

libtool -static -o "${OUT_DIR}/lib/libmupdf_all.a" "${STATIC_LIBS[@]}"
echo "Built ${OUT_DIR}/lib/libmupdf_all.a ($(du -h "${OUT_DIR}/lib/libmupdf_all.a" | awk '{print $1}'))"
