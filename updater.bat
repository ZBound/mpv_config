@echo off
chcp 65001 >nul
setlocal
pushd "%~dp0"
if not exist "%~dp0installer\updater.ps1" (
    echo [ERROR] installer\updater.ps1 not found.
    pause
    exit /b 1
)
where pwsh >nul 2>nul
if %errorlevel% equ 0 (
    pwsh -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0installer\updater.ps1" %*
) else (
    powershell -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0installer\updater.ps1" %*
)
set "EXIT_CODE=%errorlevel%"
popd
if not "%EXIT_CODE%"=="0" (
    echo.
    echo [ERROR] Updater exited with code %EXIT_CODE%. Check installer\update.log.
    pause
    exit /b %EXIT_CODE%
)
exit /b 0
