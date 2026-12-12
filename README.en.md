# ComfyUI Sakura Studio

[简体中文](README.md) · [Installation](#installation) · [Tech stack](#tech-stack)

Sakura Studio is an independent Windows desktop launcher and theme extension for [ComfyUI Portable](https://github.com/Comfy-Org/ComfyUI). It opens your existing installation in a WebView2 window and keeps your workflows, models and output paths in place.

![Sakura Studio startup stages and timer](docs/splash.png)

Follow five startup stages based on backend logs, switch between six themes, set a local wallpaper and monitor RAM and VRAM. Press F11 for full screen. The desktop window and backend initialize in parallel. The launcher reuses an existing local server when available.

## Installation

Development preview for Windows 10/11. Requires a working portable installation, Microsoft Edge WebView2 Runtime and VBScript. The launcher and theme controls are currently in Chinese.

1. Close ComfyUI. [Download the source ZIP](https://github.com/imprprpr/ComfyUI-SakuraStudio/archive/refs/heads/main.zip) and extract it alongside `ComfyUI_windows_portable`.
2. Run `Install.cmd`. If prompted, enter the root folder containing both `ComfyUI` and `python_embeded`. The installer uses the embedded Python to install pywebview from pip if missing. This requires internet access.
3. Open the installed `ComfyUI_windows_portable\SakuraStudio\Start.vbs`. Use **主题** in the top bar to customize the workspace or open the output folder. Wallpapers can be PNG, JPEG or WebP up to 32 MiB.

For multiple installations, specify a target from Command Prompt with `Install.cmd "D:\AI\ComfyUI_windows_portable"`.

## Tech stack

| Layer | Technologies |
| --- | --- |
| Desktop window and process management | Python, pywebview, Microsoft Edge WebView2 |
| Startup screen | HTML, CSS animations, JavaScript, Shadow DOM |
| Workspace | JavaScript ES modules, ComfyUI frontend extension API, CSS container queries |
| Local routes and metrics | aiohttp, Pillow, PyTorch, psutil from the existing ComfyUI environment |
| Setup and launch | Windows Batch, VBScript |

## Operation and removal

Use only with a trusted local backend at `127.0.0.1:8188`. Save your work and wait for the queue to finish before closing the window. Closing stops a backend launched by Sakura Studio and leaves an existing server running. Check `comfyui_studio_backend.log` and `comfyui_studio_client.log` under `ComfyUI/user` for startup errors.

The installer refuses to overwrite existing directories. To uninstall, close ComfyUI and move both `SakuraStudio` and `ComfyUI/custom_nodes/ComfyUI-StudioTheme` outside the portable root. To upgrade, run the new installer afterwards. Settings, wallpapers and Python dependencies are retained.

ComfyUI, models, third-party nodes and personal wallpapers are excluded. Layout can vary with frontend and extension versions. Licensed under [GNU GPL v3.0](LICENSE).
