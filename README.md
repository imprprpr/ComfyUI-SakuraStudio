# ComfyUI Sakura Studio

[![License GPL v3](docs/badges/license.svg)](LICENSE)
![Windows 10 / 11](docs/badges/windows.svg)
![Python Portable](docs/badges/python.svg)
![pywebview 6.2.1](docs/badges/desktop.svg)
![Edge WebView2](docs/badges/engine.svg)
![Frontend JS + CSS](docs/badges/frontend.svg)
![HTTP aiohttp](docs/badges/http.svg)

[English](README.en.md) · [安装](#安装) · [许可证](LICENSE)

Sakura Studio 是面向 [ComfyUI Windows 便携版](https://github.com/Comfy-Org/ComfyUI) 的第三方桌面客户端和主题扩展。双击打开独立窗口，查看启动进度，再进入原有的工作流。模型、节点和输出目录沿用本机安装。

![Sakura Studio 启动页，展示加载阶段与计时器](docs/splash.png)

## 功能

- **启动进度**　根据后端日志显示启动检查、推理环境、自定义节点、本地服务和工作流五个阶段，可直接打开日志。
- **工作台外观**　内置六套主题，可调整强调色、面板透明度、模糊度和壁纸。窄窗口下工具栏自动重新排列。
- **桌面操作**　按 F11 切换全屏，从「主题」面板打开输出目录，在顶栏查看显存和内存用量。
- **启动优化**　窗口和后端并行初始化，复用已运行的本地服务，为自定义壁纸缓存启动预览。

## Android 手机端

Sakura Mobile 支持手机配对电脑上的 ComfyUI，可提交出图任务、管理 LoRA 配方、浏览和保存作品，以及调用电脑上的图片反推与超分。支持 Android 10+、ARM64。

[下载 APK](https://github.com/imprprpr/ComfyUI-SakuraStudio/releases/tag/mobile-v0.8.2) · [连接与构建指南](SakuraMobile/README.md)

## 安装

开发预览版，适用于 Windows 10/11。请先确认 ComfyUI 便携版可以正常运行，系统已安装 Microsoft Edge WebView2 Runtime，并允许运行 VBScript。界面扩展目前使用中文。

1. 退出 ComfyUI。[下载源码 ZIP](https://github.com/imprprpr/ComfyUI-SakuraStudio/archive/refs/heads/main.zip)，解压到与 `ComfyUI_windows_portable` 同级的目录。
2. 双击解压目录中的 `Install.cmd`。如果没有自动找到安装目录，请输入包含 `ComfyUI` 和 `python_embeded` 的便携版根目录。缺少 pywebview 时，安装程序会通过便携版 Python 的 pip 联网安装依赖。
3. 双击安装后的 `ComfyUI_windows_portable\SakuraStudio\Start.vbs`。可将它的快捷方式发送到桌面。
4. 进入工作台后，点击右上角「主题」切换预设或选择本地壁纸。支持 PNG、JPEG、WebP，单张上限 32 MiB。

有多套便携版时，可在解压目录的命令提示符中指定目标路径。

```bat
Install.cmd "D:\AI\ComfyUI_windows_portable"
```

安装脚本使用 Windows Batch 和 VBScript。壁纸处理使用 Pillow，资源统计使用 PyTorch 和 psutil。

安装脚本仅在缺少 pywebview 时尝试安装它。其余 Python 库沿用现有 ComfyUI 环境。资源统计依赖可用的 CUDA 设备和 psutil，缺失的指标会隐藏。

## 使用与维护

- **服务端口**　默认连接本机 `127.0.0.1:8188`。仅在受信任的本地环境使用。退出窗口会终止本次由客户端启动的后端，请先等待队列完成并保存工作流。已在运行的外部后端会保留。
- **启动异常**　检查 `ComfyUI/user/comfyui_studio_backend.log` 和 `ComfyUI/user/comfyui_studio_client.log`。如果扩展未显示，请确认启动的是安装目标目录中的 ComfyUI。
- **更新和卸载**　安装程序遇到同名目录会停止。退出程序，将下列两个目录移到便携版之外即可卸载。更新时再运行新版安装脚本。主题配置、壁纸和 Python 依赖会保留。

```text
ComfyUI_windows_portable/
├── SakuraStudio/
└── ComfyUI/custom_nodes/ComfyUI-StudioTheme/
```

本项目不附带 ComfyUI 本体、模型、第三方节点或个人壁纸。前端版本和第三方插件可能影响布局。采用 [GNU GPL v3.0](LICENSE) 许可证。
