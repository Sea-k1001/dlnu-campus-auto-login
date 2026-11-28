@echo off
setlocal
set "MODE=Run"
if /i "%~1"=="install" set "MODE=Install"
if /i "%~1"=="uninstall" set "MODE=Uninstall"
if /i "%~1"=="check" set "MODE=Check"
if not "%~1"=="" if "%MODE%"=="Run" (
    echo Usage: campus-auto-login.bat [install^|uninstall^|check]
    exit /b 2
)
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0campus-auto-login.ps1" -Mode %MODE%
set "RESULT=%ERRORLEVEL%"
if "%~1"=="" pause
exit /b %RESULT%
