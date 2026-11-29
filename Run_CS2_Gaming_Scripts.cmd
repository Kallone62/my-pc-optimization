@echo off
if /I "%~1"=="__KEEP_OPEN__" goto :MAIN
"%ComSpec%" /D /K CALL "%~f0" __KEEP_OPEN__
exit /b

:MAIN
setlocal EnableExtensions DisableDelayedExpansion
title Personal Windows Preferences
set "WIN_SCRIPT=%~dp0.scripts\CS2-GamingOnly-Pro-v1.0.9.ps1"
set "POWERSHELL_EXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%WIN_SCRIPT%" (
    echo [FAILED] Personal preferences script not found: "%WIN_SCRIPT%"
    exit /b 2
)
if not exist "%POWERSHELL_EXE%" (
    echo [FAILED] Windows PowerShell 5.1 not found.
    exit /b 3
)
echo Applying personal Windows preferences and EEE setting...
"%POWERSHELL_EXE%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%WIN_SCRIPT%"
set "RC=%ERRORLEVEL%"
if "%RC%"=="0" (
    echo [DONE] Personal preferences and EEE step completed.
) else (
    echo [FAILED] Personal preferences script returned %RC%.
)
exit /b %RC%
