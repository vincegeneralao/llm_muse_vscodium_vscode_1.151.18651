# llm_muse_vscodium_vscode_1.151.18651

VSCodium **1.151.18651** built from the source of VS Code **1.151.1**
(commit `5333c1dd678257d8b3d71cbd683e0923ad2d3d0d`, the latest stable
release at build time, 26 Dec 2026), using the VSCodium build scripts
from `VSCodium/vscodium` @ `822731d026fbdad499a488542b56c96c08e9e68d`.

This repo is a **source snapshot**, not a binary distribution. The
installer and portable ZIP are excluded (each is >100 MB, over the GitHub
file limit); see `BUILD_INFO.txt` for their SHA256 hashes. Rebuild them
from this tree with the scripts below.

## Layout

```
update_vscodium.ps1 / .cmd   Rebuild against the latest stable VS Code
UPDATE.md                    Update script usage
run_build.sh                 Build this tree as-is (./dev/build.sh -s -p)
patches/                     Customization port + wrapper fixes
vscodium/                    VSCodium wrapper (HEAD + local pnpm/SKIP_PATCHES
                             /ripgrep-universal fixes, dev/build.env included)
vscodium/vscode/             VS Code 1.151.1 with VSCodium customizations
                             ported and committed (clean, no build output)
```

## Why a ported patch?

VSCodium master's patch set still targets VS Code 1.143.1 and does not
apply to 1.151.1, so the customizations are carried as the single patch
`patches/customizations-1.151.1.patch` (also in
`vscodium/vscode/vscodium-build/`) and applied onto a pristine 1.151.1
checkout, with `SKIP_PATCHES=yes` during the build.

## Rebuild

Prerequisites (see VSCodium `docs/howto-build.md`): Git for Windows
(Git Bash), Node 24.22.3, Python 3.11, Rust, 7-Zip, jq, Inno Setup 6.

```powershell
.\update_vscodium.ps1          # latest stable VS Code
.\run_build.sh                 # via Git Bash, this exact version
```

Outputs go to `vscodium/assets/`: `VSCodiumUserSetup-x64-*.exe`,
`VSCodiumSetup-x64-*.exe` and `VSCodium-win32-x64-*.zip`.
