@echo off
rem Korean patch setup window. A game folder dropped onto this file is used as the install folder.
if not exist "%~dp0setup\KoSetup.ps1" (
  echo setup\KoSetup.ps1 not found. Extract the whole ZIP file first, then run this file from the extracted folder.
  echo.
  pause
  exit /b 1
)
set "KOSETUP_DIR=%~1"
start "" "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0setup\KoSetup.ps1" -Focus install -Game 0
