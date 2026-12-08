@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Convertir.ps1"
set "RESULTADO=%ERRORLEVEL%"
echo.
pause
exit /b %RESULTADO%
