# Sakura Mobile

Flutter 安卓客户端。手机在局域网上发送提示词和参数，Windows 电脑用现有 ComfyUI 生成。电脑继续使用本地的 Anima Turbo v1.2、Qwen 文本编码器、Qwen Image VAE 和 V5 LoRA。

## 下载和连接

从 [Sakura Mobile v0.8.2](https://github.com/imprprpr/ComfyUI-SakuraStudio/releases/tag/mobile-v0.8.2) 下载 ARM64 APK。安装要求为 Android 10 或以上。已装过使用调试证书签名的本地测试版时，需要卸载旧版再安装，卸载会清除 App 内设置。

### 局域网或 Tailscale

1. 启动电脑上的 ComfyUI，默认端口为 8188。使用便携版时，可将整个 `SakuraMobile` 目录放在 `ComfyUI_windows_portable` 同级。其他安装位置可向 Bridge 传入 `--comfy-dir`。
2. 双击 `Start-SakuraMobile.cmd`，查看配对码和主机地址。若使用独立 Python，请确保 Python 3.10+，并安装 Pillow 和 aiohttp 以启用图片处理及实时进度。
3. 手机上的「连接」页可扫描同一局域网，或输入电脑 IPv4 地址与端口。使用 Tailscale 时，在「远程 / 穿透」输入电脑的组网 IP 和端口。默认 TCP 8766，局域网发现另外使用 UDP 8766。

局域网使用 HTTP，只在受信任网络上使用。配对码持有者可以提交 GPU 任务、查看 Sakura Mobile 作品库并修改共享 LoRA 预设。配对码泄露时，先关闭 Bridge，再用启动脚本传入 `--rotate-token` 重启。

### Cloudflare Tunnel

双击 `Start-SakuraMobile-Remote.cmd`。该模式只监听 `127.0.0.1:8766`，并使用 Cloudflare 来源地址处理配对失败限流。配置 tunnel 指向 `http://127.0.0.1:8766`，手机输入自己的 HTTPS 域名。使用相同端口切换模式时先退出正在运行的 Bridge。不要直接将 Bridge 或 ComfyUI 端口暴露到公网。

## 出图与交互体验

| 工作流 | 调节项 |
|---|---|
| 简易 · V5 快速出图 | LoRA 配方（V5 预设 / 本地 LoRA 下拉组合与权重微调）、正负提示词、横竖方快捷尺寸和宽高。默认 Turbo 12 步、CFG 1、随机种子 |
| 专业 · V5 参数控制 | 以上功能加上采样器、步数、CFG 和固定种子。种子留空时随机 |

默认配方 **V5 原画 1.42**，也可选 **V5 均衡 1.10**、**自定义** 或关闭 LoRA。连接电脑后，App 会自动读取本地 ComfyUI 的 LoRA 加载器（`LoraLoaderModelOnly`），通过下拉框自由选择和叠加最多 8 个本地 LoRA，并通过物理弹簧胶囊滑块（按下自动加宽、边缘支持橡皮筋弹性拉伸与触觉反馈）、`±0.01` 按钮或点击数值精确微调每个 LoRA 的权重（`-2.00`～`2.00`）。是否拼接 `imprstyle` 和 V5 画风前缀可在配方卡片底部独立开关。正向框写人物、动作、场景和镜头即可。CFG 为 1 时，负向提示词通常不影响生成。

任务完成后会出现在「成图」。点图可通过过渡动画放大查看，点击「保存原图到相册」会把 PNG 保存到 Android 的 Pictures/Sakura。App 内按屏幕 DPR 限制解码尺寸并在退至后台或系统内存紧张时自动释放图像缓存，原图由电脑 ComfyUI 保存在 `output/SakuraMobile`。

## 作品库、反推与超分

- 作品库读取电脑的 `output/SakuraMobile`。可预览、保存到相册，并从带有生成参数的 PNG 复用提示词、种子和 LoRA 配方。配方可保存在手机和兼容的电脑端。
- 图片反推可选择本机检测到的 ToriiGate 或 WD14，支持从相册导入。
- 超分支持 Ultimate SD Upscale，以及本机安装了 Upscayl 时的独立升图。可选择作品库或相册图片，并调整倍率。功能是否显示由 Bridge 检测到的模型及节点决定。

## 外观

右上角的调色盘可以切换苔绿、雾蓝、暮樱和琥珀四套主题，选择深色、浅色或跟随系统。也可以输入 HEX 色值调整强调色。外观设置在手机上保存。

## 构建

支持 Android 10 及以上手机。Flutter 界面使用 SDK 控件和 Dart 自带网络库，Android 端通过 MediaStore 写相册。安装 Flutter 和 Android 工具链后，在本目录执行：

```powershell
.\Build-Android.ps1
```

Flutter 和 Android SDK 的安装方式见 [Flutter Android 开发环境](https://docs.flutter.dev/platform-integration/android/setup)。

发布签名通过环境变量 `SAKURA_SIGNING_KEYSTORE` 和 `SAKURA_SIGNING_PASSWORD` 提供，密钥别名为 `sakura-mobile`。没有签名配置时可使用调试构建在本机验证。

运行 Bridge 测试可执行 `python -m unittest discover -s test -v`。桌面管理器集成测试需要电脑的 StudioTheme 安装。
