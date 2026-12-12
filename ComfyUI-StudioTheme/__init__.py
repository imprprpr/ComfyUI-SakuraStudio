import json
import os
import re
from io import BytesIO
from pathlib import Path
from aiohttp import web
from PIL import Image

NODE_CLASS_MAPPINGS = {}
NODE_DISPLAY_NAME_MAPPINGS = {}
WEB_DIRECTORY = "./web"

DEFAULT_CONFIG = {
    "enabled": True,
    "preset": "anime_glass",
    "accentColor": "#f472b6",
    "panelOpacity": 0.78,
    "blurPx": 16,
    "bgDim": 0.62,
    "bgBlurPx": 4,
    "hasCustomBg": False,
    "bgExt": "",
    "fontFamily": "default",
    "showStats": True,
    "originalWallpaper": False,
}


def _user_default_dir() -> Path:
    try:
        import folder_paths
        base = Path(folder_paths.get_user_directory())
    except Exception:
        base = Path(__file__).resolve().parents[2] / "user"
    d = base / "default"
    d.mkdir(parents=True, exist_ok=True)
    return d


def _config_path() -> Path:
    return _user_default_dir() / "studio_theme.json"


def _bg_path(ext: str = "png") -> Path:
    safe_ext = "".join(c for c in ext.lower() if c.isalnum()) or "png"
    return _user_default_dir() / f"studio_theme_bg.{safe_ext}"


def load_config() -> dict:
    p = _config_path()
    cfg = dict(DEFAULT_CONFIG)
    if p.exists():
        try:
            with open(p, "r", encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict):
                cfg.update(data)
        except Exception:
            pass
    if cfg.get("hasCustomBg") and cfg.get("bgExt"):
        if not _bg_path(cfg["bgExt"]).exists():
            cfg["hasCustomBg"] = False
            cfg["bgExt"] = ""
    return cfg


def save_config(cfg: dict) -> dict:
    merged = load_config()
    merged.update(cfg)
    p = _config_path()
    tmp = p.with_suffix(".json.tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(merged, f, ensure_ascii=False, indent=2)
    os.replace(tmp, p)
    return merged


def _get_hw_stats() -> dict:
    vram_used_gb = 0.0
    vram_total_gb = 0.0
    ram_used_gb = 0.0
    ram_total_gb = 0.0
    try:
        import torch
        if torch.cuda.is_available():
            free_b, total_b = torch.cuda.mem_get_info(0)
            vram_total_gb = round(total_b / (1024 ** 3), 2)
            vram_used_gb = round((total_b - free_b) / (1024 ** 3), 2)
    except Exception:
        pass
    try:
        import psutil
        vm = psutil.virtual_memory()
        ram_total_gb = round(vm.total / (1024 ** 3), 1)
        ram_used_gb = round((vm.total - vm.available) / (1024 ** 3), 1)
    except Exception:
        pass
    return {
        "vram_used": vram_used_gb,
        "vram_total": vram_total_gb,
        "ram_used": ram_used_gb,
        "ram_total": ram_total_gb,
    }


def _register_routes():
    try:
        from server import PromptServer
        routes = PromptServer.instance.routes
    except Exception:
        return

    @routes.get("/studio_theme/config")
    async def get_theme_config(request):
        return web.json_response(load_config())

    @routes.post("/studio_theme/config")
    async def post_theme_config(request):
        try:
            body = await request.json()
        except Exception:
            return web.json_response({"ok": False, "error": "Invalid JSON"}, status=400)
        if not isinstance(body, dict):
            raise web.HTTPBadRequest()
        changes = {}
        for key, value in body.items():
            if key not in DEFAULT_CONFIG or key in ("hasCustomBg", "bgExt"):
                continue
            default = DEFAULT_CONFIG[key]
            if isinstance(default, bool):
                valid = type(value) is bool
            elif isinstance(default, str):
                pattern = r"#[0-9a-fA-F]{6}" if key == "accentColor" else r"[a-z_]{1,32}"
                valid = isinstance(value, str) and re.fullmatch(pattern, value)
            else:
                valid = type(value) in (int, float) and 0 <= value <= (28 if "Blur" in key or key == "blurPx" else 1)
            if not valid:
                raise web.HTTPBadRequest(text=f"Invalid {key}")
            changes[key] = value
        cfg = save_config(changes)
        return web.json_response({"ok": True, "config": cfg})

    @routes.post("/studio_theme/upload_bg")
    async def upload_bg(request):
        reader = await request.multipart()
        field = await reader.next()
        if field is None:
            return web.json_response({"ok": False, "error": "No file"}, status=400)
        data = bytearray()
        limit = 32 * 1024 * 1024
        while chunk := await field.read_chunk():
            data.extend(chunk)
            if len(data) > limit:
                raise web.HTTPRequestEntityTooLarge(max_size=limit, actual_size=len(data))
        try:
            with Image.open(BytesIO(data), formats=["PNG", "JPEG", "WEBP"]) as image:
                ext = image.format.lower()
                image.verify()
        except (ValueError, OSError, SyntaxError, Image.DecompressionBombError):
            raise web.HTTPBadRequest(text="Invalid wallpaper")
        target = _bg_path(ext)
        tmp = target.with_suffix(".upload")
        tmp.write_bytes(data)
        os.replace(tmp, target)
        for old_ext in ("png", "jpg", "jpeg", "webp"):
            old_p = _bg_path(old_ext)
            if old_p != target and old_p.exists():
                try:
                    old_p.unlink()
                except Exception:
                    pass
        cfg = save_config({"hasCustomBg": True, "bgExt": ext})
        return web.json_response({"ok": True, "config": cfg})

    @routes.delete("/studio_theme/bg")
    async def delete_bg(request):
        for old_ext in ("png", "jpg", "jpeg", "webp"):
            old_p = _bg_path(old_ext)
            if old_p.exists():
                try:
                    old_p.unlink()
                except Exception:
                    pass
        cfg = save_config({"hasCustomBg": False, "bgExt": ""})
        return web.json_response({"ok": True, "config": cfg})

    @routes.get("/studio_theme/bg")
    async def serve_bg(request):
        cfg = load_config()
        if not cfg.get("hasCustomBg") or not cfg.get("bgExt"):
            return web.Response(status=404)
        p = _bg_path(cfg["bgExt"])
        if not p.exists():
            return web.Response(status=404)
        # Reuse the desktop splash image only while it matches this wallpaper.
        if request.query.get("preview") == "1" and p.suffix in (".png", ".jpg", ".jpeg"):
            preview = p.with_name("studio_startup_preview.jpg")
            if preview.is_file() and preview.stat().st_mtime_ns == p.stat().st_mtime_ns:
                p = preview
        return web.FileResponse(p, headers={"Cache-Control": "private, no-cache"})

    @routes.get("/studio_theme/stats")
    async def get_stats(request):
        return web.json_response(_get_hw_stats())


_register_routes()
