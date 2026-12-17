@echo off
setlocal
cd /d "%~dp0"
set "WVKEY=SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}"
if not exist "prerequisites\vc_redist.x64.exe" goto webview
start /wait "" "prerequisites\vc_redist.x64.exe" /install /passive /norestart
set "VC_RESULT=%ERRORLEVEL%"
if "%VC_RESULT%"=="3010" goto reboot
if "%VC_RESULT%"=="1641" goto reboot
if "%VC_RESULT%"=="1638" goto webview
if not "%VC_RESULT%"=="0" goto failed
:webview
call :checkWebView
if not errorlevel 1 goto ready
set "WV=prerequisites\MicrosoftEdgeWebView2RuntimeInstallerX64.exe"
if exist "%WV%" goto install
set "WV=prerequisites\MicrosoftEdgeWebview2Setup.exe"
echo WebView2 is missing. Internet access is required to install it.
:install
if not exist "%WV%" goto failed
start /wait "" "%WV%" /install
set "WV_RESULT=%ERRORLEVEL%"
if "%WV_RESULT%"=="3010" goto reboot
if "%WV_RESULT%"=="1641" goto reboot
if not "%WV_RESULT%"=="0" goto failed
call :checkWebView
if errorlevel 1 goto failed
:ready
echo Setup finished. You can now open FlutterAppConsole.exe.
pause
exit /b 0
:checkWebView
for /f "tokens=3" %%V in ('reg query "HKLM\%WVKEY%" /v pv /reg:32 2^>nul') do if not "%%V"=="0.0.0.0" exit /b 0
for /f "tokens=3" %%V in ('reg query "HKCU\%WVKEY%" /v pv 2^>nul') do if not "%%V"=="0.0.0.0" exit /b 0
exit /b 1
:reboot
echo Windows restart required. Restart, then run this script again to finish setup.
pause
exit /b 3010
:failed
echo Runtime installation failed or was cancelled. Check your connection or use the offline setup.
pause
exit /b 1
