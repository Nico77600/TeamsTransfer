@echo off
setlocal
set POWERSHELL_TELEMETRY_OPTOUT=1
rem Teams Transfer console launcher: checks PowerShell 7.6+ and starts the console in STA mode (WPF needs it).
rem Extra arguments are passed on (for example -Demo for the offline demonstration with synthetic tenants, or -DevelopmentMode on a source tree).
set "PWSH=%~dp0powershell\pwsh.exe"
if not exist "%PWSH%" set "PWSH=pwsh.exe"
"%PWSH%" -NoLogo -NoProfile -Command "if ($PSVersionTable.PSVersion -lt [version]'7.6') { exit 1 }" >nul 2>&1
if errorlevel 1 (
  echo Teams Transfer needs PowerShell 7.6 or later ^(pwsh.exe^). Install or update it with: winget install Microsoft.PowerShell
  pause
  exit /b 1
)
if not exist "%~dp0Invoke-TeamsTransfer.ps1" (
  echo The package is incomplete: Invoke-TeamsTransfer.ps1 is missing. Extract the complete package before starting it.
  pause
  exit /b 1
)
if not exist "%~dp0lib\sqlite\Microsoft.Data.Sqlite.dll" (
  echo The engine libraries are missing: run tools\Get-TeamsTransferDependencies.ps1 or use the complete release package.
  pause
  exit /b 1
)
"%PWSH%" -NoLogo -NoProfile -STA -File "%~dp0Invoke-TeamsTransfer.ps1" -Gui %*
set "result=%errorlevel%"
if not "%result%"=="0" pause
exit /b %result%
