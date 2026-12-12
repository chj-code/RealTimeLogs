@echo off
setlocal
cd /d "%~dp0"
echo Installing Microsoft runtimes. Allow administrator access if requested.
start /wait "" "prerequisites\vc_redist.x64.exe" /install /passive /norestart
set "VC_RESULT=%ERRORLEVEL%"
if "%VC_RESULT%"=="3010" goto reboot
if "%VC_RESULT%"=="1638" goto webview
if not "%VC_RESULT%"=="0" goto failed
:webview
start /wait "" "prerequisites\MicrosoftEdgeWebView2RuntimeInstallerX64.exe" /install
if errorlevel 1 goto failed
echo Setup finished. You can now open FlutterAppConsole.exe.
pause
exit /b 0
:reboot
echo Windows restart required. Restart, then run this script again to finish setup.
pause
exit /b 3010
:failed
echo Runtime installation failed or was cancelled. Use the full Setup EXE if needed.
pause
exit /b 1
