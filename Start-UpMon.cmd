@echo off
rem Double-click to start UpMon. Close the window (or Ctrl+C) to stop.
rem pushd (not cd) so this also works when the folder is on a \\server\share path.
pushd "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0UpMon.ps1" %*
popd
pause
