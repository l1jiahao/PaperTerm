#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

if [[ "${1:-}" == "--fix" ]]; then
  exec swift format format --configuration .swift-format --in-place --recursive Sources Tests
else
  exec swift format lint --configuration .swift-format --strict --recursive Sources Tests
fi
