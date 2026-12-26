# Updating VSCodium to the latest VS Code

## One command

```powershell
.\update_vscodium.ps1
```

or double-click `update_vscodium.cmd`.

It resolves the latest stable VS Code, ports the VSCodium customizations
onto it, rebuilds, and verifies the installer + portable ZIP in
`vscodium\assets\`. If you are already on the latest version it exits
without doing anything.

## Useful flags

| Command | Effect |
|---|---|
| `.\update_vscodium.ps1 -DryRun` | Show what would happen; change nothing. |
| `.\update_vscodium.ps1 -Force` | Rebuild even if already on the latest version. |
| `.\update_vscodium.ps1 -PortOnly` | Port customizations + write `dev\build.env`, skip the build (fast port check). |
| `.\update_vscodium.ps1 -Version 1.152.0` | Pin a specific VS Code version. |
| `.\update_vscodium.ps1 -UpdateVscodium` | Also fast-forward the VSCodium wrapper repo to `origin/master` and re-apply the local wrapper fixes. |

A full rebuild takes ~25 minutes. Progress is in `build.log`.

## What happens if a new VS Code breaks the port?

The script restores the previous patched tree and `dev\build.env`, prints
the conflicting files, and exits with code 2 — it never builds a broken
tree. Fix the port by hand (see the VSCodium `docs/howto-build.md`
"Patch Update Process"), then rerun with `-Force`.

## Files the script maintains

- `patches\customizations-<version>.patch` — customization port for each
  VS Code version built (regenerated after every successful build).
- `patches\vscodium-wrapper.patch` — the three local fixes to
  `build.sh` / `prepare_vscode.sh` / `undo_telemetry.sh`.
- `BUILD_INFO.txt` — versions and SHA256 hashes of the last build.
