@echo off
rem Double-click to rebuild VSCodium against the latest stable VS Code.
rem Pass-through examples:  update_vscodium.cmd -DryRun   /   update_vscodium.cmd -Force
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0update_vscodium.ps1" %*
if errorlevel 1 (
  echo.
  echo Update failed - see output above ^(build log: build.log^).
  pause
)
