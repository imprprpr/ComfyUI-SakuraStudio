import base64
import io
import json
import os
import re
import threading
import subprocess
import time
import traceback
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection
from pathlib import Path
STARTED = int(time.time() * 1000)

import webview

PORTABLE_ROOT = Path(__file__).resolve().parents[1]
PYTHON_EXE = PORTABLE_ROOT / "python_embeded" / "python.exe"
COMFY_MAIN = PORTABLE_ROOT / "ComfyUI" / "main.py"
OUTPUT_DIR = PORTABLE_ROOT / "ComfyUI" / "output"
LOG_FILE = PORTABLE_ROOT / "ComfyUI" / "user" / "comfyui_studio_backend.log"
CLIENT_LOG_FILE = PORTABLE_ROOT / "ComfyUI" / "user" / "comfyui_studio_client.log"
WEBVIEW_DATA_DIR = PORTABLE_ROOT / "ComfyUI" / "user" / "sakura_webview_data"
COMFY_HOST = "127.0.0.1"
COMFY_PORT = 8188
COMFY_URL = f"http://{COMFY_HOST}:{COMFY_PORT}"

THEME_DIR = PORTABLE_ROOT / "ComfyUI" / "user" / "default"
SPLASH_JS = Path(__file__).with_name("splash.js").read_text(encoding="utf-8")
owned_proc = None
closing = threading.Event()
process_lock = threading.Lock()


def splash_options():
    try:
        theme = json.loads((THEME_DIR / "studio_theme.json").read_text(encoding="utf-8"))
        if not isinstance(theme, dict):
            theme = {}
    except (OSError, ValueError):
        theme = {}
    accent = str(theme.get("accentColor", ""))
    if not re.fullmatch(r"#[0-9a-fA-F]{6}", accent):
        accent = "#f472b6"
    ext = str(theme.get("bgExt", "png")).lower()
    source = THEME_DIR / f"studio_theme_bg.{ext}"
    if not theme.get("hasCustomBg") or ext not in ("png", "jpg", "jpeg", "webp") or not source.is_file():
        return {"image": "", "accent": accent, "started": STARTED}

    # WebView2 limits NavigateToString to 2 MB. Cache a screen-sized copy.
    preview = THEME_DIR / "studio_startup_preview.jpg"
    image = ""
    try:
        if not preview.exists() or preview.stat().st_mtime_ns != source.stat().st_mtime_ns:
            from PIL import Image, ImageOps
            with Image.open(source) as original:
                original.thumbnail((1920, 1200))
                rgb = ImageOps.exif_transpose(original).convert("RGB")
                buffer = io.BytesIO()
                rgb.save(buffer, format="JPEG", quality=88)
                if buffer.tell() > 1100000:
                    rgb.thumbnail((1280, 800))
                    buffer = io.BytesIO()
                    rgb.save(buffer, format="JPEG", quality=75)
            preview.write_bytes(buffer.getvalue())
            os.utime(preview, ns=(source.stat().st_atime_ns, source.stat().st_mtime_ns))
        image = "data:image/jpeg;base64," + base64.b64encode(preview.read_bytes()).decode()
    except (OSError, ValueError, ImportError):
        pass
    return {"image": image, "accent": accent, "started": STARTED}


def install_workspace_splash(window, options):
    # Keep the same screen across navigation until ComfyUI removes its own loader.
    from System import Action
    script = f"""
    (() => {{
        if (window !== window.top || location.origin !== '{COMFY_URL}') return;
        {SPLASH_JS}
        const show = () => showStudioSplash({json.dumps(dict(options, workspace=True))});
        if (document.documentElement) show();
        else {{
            const observer = new MutationObserver(() => {{
                if (!document.documentElement) return;
                observer.disconnect();
                show();
            }});
            observer.observe(document, {{childList: true}});
        }}
    }})();
    """
    browser = window.native.webview
    task = None

    def register():
        nonlocal task
        task = browser.CoreWebView2.AddScriptToExecuteOnDocumentCreatedAsync(script)

    browser.Invoke(Action(register))
    task.Wait(2500)


class StudioAPI:
    def __init__(self):
        self._window = None

    def set_window(self, window):
        self._window = window

    def toggle_fullscreen(self):
        if self._window is not None:
            self._window.toggle_fullscreen()

    def open_output_folder(self):
        OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
        os.startfile(str(OUTPUT_DIR))

    def open_log_file(self, client=False):
        path = CLIENT_LOG_FILE if client else LOG_FILE
        if path.exists():
            os.startfile(str(path))


F11_BIND_JS = """
(() => {
  if (window.__comfyStudioF11Bound) return;
  window.__comfyStudioF11Bound = true;
  window.addEventListener('keydown', (e) => {
    if (e.key === 'F11' && !e.repeat) {
      e.preventDefault();
      e.stopPropagation();
      window.pywebview?.api?.toggle_fullscreen();
    }
  }, true);
})();
"""


def on_loaded(window):
    try:
        window.evaluate_js(F11_BIND_JS)
    except Exception:
        pass


def style_title_bar(window):
    # Windows 11 caption and text colors are COLORREF (BGR). Older Windows ignores them.
    try:
        from webview.platforms.winforms import DwmSetWindowAttribute
        hwnd = window.native.Handle.ToInt32()
        DwmSetWindowAttribute(hwnd, 35, 0x251923)
        DwmSetWindowAttribute(hwnd, 36, 0xF1E0FF)
    except (AttributeError, ImportError, OSError):
        pass


def is_comfy_ready() -> bool:
    conn = HTTPConnection(COMFY_HOST, COMFY_PORT, timeout=0.15)
    try:
        try:
            conn.connect()
        except (ConnectionRefusedError, TimeoutError):
            return False
        conn.sock.settimeout(2)
        conn.request("GET", "/system_stats")
        with conn.getresponse() as response:
            if response.status == 200 and "system" in json.load(response):
                return True
        raise RuntimeError(f"{COMFY_PORT} 端口已被其他服务使用")
    finally:
        conn.close()


def start_backend():
    global owned_proc
    if is_comfy_ready():
        return
    LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
    with process_lock:
        if closing.is_set():
            return
        with LOG_FILE.open("w", encoding="utf-8") as log:
            owned_proc = subprocess.Popen(
                [str(PYTHON_EXE), "-s", "-u", str(COMFY_MAIN),
                 "--windows-standalone-build", "--disable-auto-launch"],
                cwd=str(PORTABLE_ROOT),
                stdout=log,
                stderr=subprocess.STDOUT,
                env={**os.environ, "PIP_DISABLE_PIP_VERSION_CHECK": "1", "PYTHONIOENCODING": "utf-8"},
                creationflags=subprocess.CREATE_NO_WINDOW,
            )


def progress_from_log(log):
    if "Starting server" in log:
        return 3, "正在连接本地服务", "等待推理内核响应"
    if "Import times for custom nodes:" in log or "Seeder start" in log:
        return 3, "正在准备本地服务", "初始化数据库与模型索引"
    if "[Prompt Server] web root" in log or "### Loading:" in log:
        detail = "加载扩展及其依赖"
        for marker, name in [
            ("[ComfyUI-Easy-Use]", "Easy Use"),
            ("### Loading: ComfyUI-Impact-Pack", "Impact Pack"),
            ("### Loading: ComfyUI-Inspire-Pack", "Inspire Pack"),
            ("[LoRA-Manager] Initialized", "LoRA Manager"),
            ("### Loading: ComfyUI-Manager", "ComfyUI Manager"),
            ("### [START] ComfyUI AlekPet", "AlekPet"),
            ("[rgthree-comfy] Loaded", "rgthree"),
            ("[TIPO-KGen]", "TIPO KGen"),
        ]:
            if marker in log:
                detail = "最近加载的扩展 · " + name
        return 2, "正在加载自定义节点", detail
    if "Prestartup times" in log or "Total VRAM" in log:
        device = re.search(r"Device: (.+?)(?: : |[\r\n])", log)
        return 1, "正在初始化推理环境", device[1] if device else "检测显卡与可用显存"
    if "Security scan" in log:
        return 0, "正在检查启动环境", "检查扩展与依赖"
    return 0, "正在启动推理内核", "正在启动本地 Python 进程"


def wait_and_load(window, options, startup):
    stage = 0

    def update(title, detail, failed=False, client_error=False):
        if not closing.is_set():
            args = json.dumps([stage, title, detail, failed, client_error])
            window.run_js(f"window.studioProgress?.(...{args})")

    try:
        startup.result()
        if owned_proc is not None:
            previous = None
            started = time.monotonic()
            while not closing.is_set():
                status = progress_from_log(LOG_FILE.read_text(encoding="utf-8", errors="replace"))
                elapsed = time.monotonic() - started
                slow = elapsed > 180
                if (status, slow) != previous:
                    stage, title, detail = status
                    if slow:
                        title = "启动耗时较长，仍在等待内核响应"
                    update(title, detail)
                    previous = (status, slow)
                if (stage >= 3 or elapsed > 15) and is_comfy_ready():
                    break
                if owned_proc.poll() is not None:
                    update("推理内核启动失败", f"进程已退出 · 退出码 {owned_proc.returncode}", True)
                    return
                closing.wait(2 if slow else 0.25)
        if closing.is_set():
            return
        stage = 4
        update("正在打开工作流", "加载界面与扩展")
        try:
            install_workspace_splash(window, options)
        except Exception:
            CLIENT_LOG_FILE.write_text(traceback.format_exc(), encoding="utf-8")
        if not closing.is_set():
            window.load_url(COMFY_URL)
    except Exception:
        if not closing.is_set():
            CLIENT_LOG_FILE.write_text(traceback.format_exc(), encoding="utf-8")
            update("客户端启动失败", "请查看 comfyui_studio_client.log", True, True)


def on_closing():
    closing.set()
    with process_lock:
        proc = owned_proc
    if proc is not None and proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=8)
        except subprocess.TimeoutExpired:
            proc.kill()


def activate_existing_window():
    import ctypes
    user32 = ctypes.windll.user32
    hwnd = user32.FindWindowW(None, "Sakura Studio")
    if not hwnd:
        return False
    name = ctypes.create_unicode_buffer(128)
    user32.GetClassNameW(hwnd, name, len(name))
    if not name.value.startswith("WindowsForms10.Window."):
        return False
    if user32.IsIconic(hwnd) or not user32.IsWindowVisible(hwnd):
        user32.ShowWindowAsync(hwnd, 9)  # SW_RESTORE
    user32.SetForegroundWindow(hwnd)
    return True


def main():
    if activate_existing_window():
        return
    pool = ThreadPoolExecutor(max_workers=1)
    try:
        startup = pool.submit(start_backend)
        options = splash_options()
        html = ("<!doctype html><html lang='zh-CN'><meta charset='utf-8'>"
                "<body style='background:#150f1a'><script>" + SPLASH_JS +
                f"\nshowStudioSplash({json.dumps(options)})</script></body></html>")
        api = StudioAPI()
        window = webview.create_window(
            "Sakura Studio",
            html=html,
            width=1440,
            height=900,
            min_size=(1024, 680),
            background_color="#150f1a",
            js_api=api,
        )
        api.set_window(window)
        window.events.before_show += lambda: style_title_bar(window)
        window.events.loaded += lambda: on_loaded(window)
        window.events.closing += on_closing
        WEBVIEW_DATA_DIR.mkdir(parents=True, exist_ok=True)
        webview.start(
            wait_and_load,
            (window, options, startup),
            gui="edgechromium",
            private_mode=False,
            storage_path=str(WEBVIEW_DATA_DIR),
        )
    except Exception:
        CLIENT_LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
        with open(CLIENT_LOG_FILE, "w", encoding="utf-8") as f:
            f.write(traceback.format_exc())
        raise
    finally:
        on_closing()
        pool.shutdown(wait=True)


if __name__ == "__main__":
    main()
