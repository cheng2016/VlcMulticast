@echo off
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0vlc-multicast.ps1"
if errorlevel 1 (
  echo.
  echo The controller could not complete. Review the error above.
  echo Only this PowerShell process uses RemoteSigned.
  echo Persistent system and user execution policies were not changed.
  pause
)
endlocal
