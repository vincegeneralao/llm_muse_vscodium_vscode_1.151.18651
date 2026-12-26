#!/usr/bin/env bash
# VSCodium 1.151.1 (VS Code 1.151.1, commit 5333c1dd678257d8b3d71cbd683e0923ad2d3d0d)
# build: vscode tree is pre-ported (customizations-1.151.1.patch applied + committed),
# so patch application is skipped; deps use pnpm (VS Code 1.151 switched from npm).
# Run from Git Bash with the build PATH (node 24.22.3 + tools\bin + python + cargo + Inno Setup 6).
set -o pipefail

export SKIP_PATCHES="yes"
# Skip WiX/MSI packaging (we want the Inno Setup .exe installers + portable zip)
export SHOULD_BUILD_MSI="no"
export SHOULD_BUILD_MSI_NOUP="no"

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT_DIR/vscodium" || exit 1

./dev/build.sh -s -p 2>&1 | tee "$ROOT_DIR/build.log"
exit ${PIPESTATUS[0]}
