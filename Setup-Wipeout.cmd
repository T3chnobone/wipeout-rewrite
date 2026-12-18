@echo off
setlocal
set "SETUP_DIR=%~dp0"

powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SETUP_DIR%Setup-Wipeout.ps1" %*
set "SETUP_EXIT=%ERRORLEVEL%"

echo.
if not "%SETUP_EXIT%"=="0" (
    echo Setup or update failed. Review the message above.
) else (
    echo Setup or update check completed.
)
pause
exit /b %SETUP_EXIT%
