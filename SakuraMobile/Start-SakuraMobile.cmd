@echo off
setlocal
chcp 65001 >nul
cd /d "%~dp0"
set "PY=%~dp0..\ComfyUI_windows_portable\python_embeded\python.exe"
if exist "%PY%" (
    "%PY%" -X utf8 bridge.py %*
) else (
    py -3 -X utf8 bridge.py %*
)
pause
