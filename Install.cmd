@echo off
setlocal
pushd "%~dp0" || exit /b 1
set "ROOT=%~1"
if not defined ROOT if exist "..\ComfyUI\main.py" set "ROOT=.."
if not defined ROOT if exist "..\ComfyUI_windows_portable\ComfyUI\main.py" set "ROOT=..\ComfyUI_windows_portable"
if not defined ROOT set /p "ROOT=Enter the full path to ComfyUI_windows_portable: "
if not defined ROOT goto invalid
set "ROOT=%ROOT:"=%"
for %%I in ("%ROOT%") do set "ROOT=%%~fI"
set "PY=%ROOT%\python_embeded\python.exe"
if not exist "%PY%" goto invalid
if not exist "%ROOT%\python_embeded\pythonw.exe" goto invalid
if not exist "%ROOT%\ComfyUI\main.py" goto invalid
set "APP=%ROOT%\SakuraStudio"
set "THEME=%ROOT%\ComfyUI\custom_nodes\ComfyUI-StudioTheme"
if exist "%APP%" goto conflict
if exist "%THEME%" goto conflict
echo Installing Sakura Studio into "%ROOT%"
"%PY%" -s -c "import webview" 2>nul
if errorlevel 1 "%PY%" -s -m pip install --disable-pip-version-check -r SakuraStudio\requirements.txt
if errorlevel 1 goto failed
"%PY%" -s -c "import webview, PIL, aiohttp" || goto failed
mkdir "%APP%" || goto failed
mkdir "%THEME%\web" || goto failed
for %%F in (Start.vbs comfyui_client.py splash.js requirements.txt) do copy /y "SakuraStudio\%%F" "%APP%\" >nul || goto failed
copy /y "ComfyUI-StudioTheme\__init__.py" "%THEME%\" >nul || goto failed
for %%F in (studio.css studio_theme.js) do copy /y "ComfyUI-StudioTheme\web\%%F" "%THEME%\web\" >nul || goto failed
echo Installed. Start with "%APP%\Start.vbs"
popd
if "%~1"=="" pause
exit /b 0
:invalid
echo Cannot find a Windows portable ComfyUI installation.
goto failed
:conflict
echo SakuraStudio or ComfyUI-StudioTheme already exists. No files overwritten.
:failed
popd
if "%~1"=="" pause
exit /b 1
