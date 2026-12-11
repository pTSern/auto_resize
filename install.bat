@echo off
setlocal
echo ====================================================
echo Launching Auto-Resize Installer...
echo ====================================================

if /I "%~1"=="--local" (
    if exist "%~dp0install.ps1" (
        powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1"
        goto :check_exit
    )
)

set "LATEST_PS1=%TEMP%\install_auto_resize.ps1"
if exist "%LATEST_PS1%" del /f /q "%LATEST_PS1%" >nul 2>&1

echo Fetching latest installer from GitHub...
powershell -NoProfile -ExecutionPolicy Bypass -Command "[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; $u = 'https://raw.githubusercontent.com/pTSern/auto_resize/master/install.ps1?ts=' + [DateTime]::UtcNow.Ticks; Invoke-WebRequest -Uri $u -Headers @{ 'Cache-Control' = 'no-cache' } -OutFile '%LATEST_PS1%' -UseBasicParsing"

if not errorlevel 1 if exist "%LATEST_PS1%" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%LATEST_PS1%"
    goto :check_exit
)

if exist "%~dp0install.ps1" (
    echo [WARN] Could not download latest installer. Falling back to local install.ps1...
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1"
) else (
    echo [ERROR] Failed to download installer and no local install.ps1 found.
    pause
    exit /b 1
)

:check_exit
if errorlevel 1 (
    echo.
    echo Installer exited with error code %errorlevel%.
    pause
)
endlocal
