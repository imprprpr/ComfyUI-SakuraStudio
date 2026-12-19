@echo off
setlocal
chcp 65001 >nul
cd /d "%~dp0"
echo [Sakura Mobile] 远程穿透模式（已开启代理来源限流保护）
echo 配合 Cloudflare Tunnel 使用示例:
echo   cloudflared tunnel --url http://127.0.0.1:8766
echo   或固定域名隧道指向 http://127.0.0.1:8766
echo.
set "PY=%~dp0..\ComfyUI_windows_portable\python_embeded\python.exe"
if exist "%PY%" (
    "%PY%" -X utf8 bridge.py --trust-proxy --bind 127.0.0.1 %*
) else (
    py -3 -X utf8 bridge.py --trust-proxy --bind 127.0.0.1 %*
)
pause
