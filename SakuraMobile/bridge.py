"""LAN endpoint for the Sakura Mobile Flutter client. ComfyUI stays on loopback."""
import argparse
import asyncio
import base64
import copy
import hmac
import io
import ipaddress
import json
import math
import os
import re
import secrets
import shutil
import socket
import struct
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import parse_qs, quote, unquote, urlencode, urlsplit
from urllib.request import Request, urlopen

try:
    import aiohttp
except ImportError:
    aiohttp = None

try:
    from PIL import Image
except ImportError:
    Image = None

ROOT = Path(__file__).resolve().parent
PROFILES = {
    "quick": {"label": "简易 · V5 快速出图", "steps": 12, "cfg": 1, "sampler": "er_sde"},
    "studio": {"label": "专业 · V5 参数控制", "steps": 12, "cfg": 1, "sampler": "er_sde"},
}
PREFIX = "imprstyle, thin sepia lineart, muted pastel colors, subtle flat shading, matte"
RECIPES = {"none": 0, "balanced": 1.1, "signature": 1.42, "custom": 1.0}
NEGATIVE = "text, watermark, signature, speech bubble, photorealistic"
MAX_LORAS = 8
MIN_STRENGTH = -2.0
MAX_STRENGTH = 2.0
MAX_JOBS = 500
MAX_GALLERY_CACHE = 300
MAX_CAPTION_BODY = 8_000_000
MAX_INPUT_PIXELS = 24_000_000
MAX_GALLERY_SOURCE_BYTES = 64 * 1024 * 1024
MAX_UPSCALE_SD_DIM = 4096
MAX_UPSCAYL_DIM = 6144
MIN_DIM = 384
MAX_DIM = 1536
MAX_PIXELS = 1_638_400
CAPTION_TYPES = ("long", "short", "chroma-style", "long_thoughts_v2")
UPSCAYL_PREFERRED_MODELS = (
    "upscayl-standard-4x",
    "digital-art-4x",
    "ultrasharp-4x",
    "high-fidelity-4x",
    "remacri-4x",
    "ultramix-balanced-4x",
    "upscayl-lite-4x",
)
STAGE_BY_NODE = {
    "1": "loading",
    "2": "loading",
    "3": "loading",
    "4": "loading",
    "5": "encoding",
    "6": "encoding",
    "7": "preparing",
    "8": "sampling",
    "9": "decoding",
    "10": "saving",
    "12": "loading",
    "13": "loading",
}


def _stage_for_node(node_id):
    if node_id is None:
        return "finalizing"
    key = str(node_id)
    if key in STAGE_BY_NODE:
        return STAGE_BY_NODE[key]
    if key.isdigit() and int(key) >= 100:
        return "loading"
    return "running"


def apply_ws_event(progress_map, lock, event):
    """Update per-job step/stage tracking from a ComfyUI WebSocket JSON message."""
    if not isinstance(event, dict):
        return
    msg_type = event.get("type")
    data = event.get("data")
    if not isinstance(data, dict):
        return
    prompt_id = data.get("prompt_id")
    if not isinstance(prompt_id, str) or not prompt_id:
        return

    with lock:
        entry = dict(progress_map.get(prompt_id, {}))
        if msg_type == "progress":
            val = data.get("value")
            mx = data.get("max")
            if isinstance(val, (int, float)) and isinstance(mx, (int, float)) and mx > 0:
                entry["step"] = int(val)
                entry["total_steps"] = int(mx)
                entry["stage"] = "sampling"
                if data.get("node") is not None:
                    entry["node"] = str(data["node"])
        elif msg_type == "progress_state":
            nodes = data.get("nodes")
            if isinstance(nodes, dict):
                sampler_state = nodes.get("8")
                chosen = None
                if isinstance(sampler_state, dict) and (sampler_state.get("max") or 0) > 0:
                    chosen = ("8", sampler_state)
                else:
                    for nid, st in nodes.items():
                        if isinstance(st, dict) and st.get("state") == "running" and (st.get("max") or 0) > 1:
                            chosen = (str(nid), st)
                            break
                if chosen is not None:
                    nid, st = chosen
                    entry["step"] = int(st.get("value") or 0)
                    entry["total_steps"] = int(st.get("max") or 0)
                    entry["node"] = nid
                    entry["stage"] = "sampling"
                else:
                    for nid, st in nodes.items():
                        if isinstance(st, dict) and st.get("state") == "running":
                            entry["stage"] = _stage_for_node(nid)
                            entry["node"] = str(nid)
                            break
        elif msg_type == "executing":
            node = data.get("node")
            entry["stage"] = _stage_for_node(node)
            if node is not None:
                entry["node"] = str(node)
        elif msg_type == "execution_interrupted":
            entry["interrupted"] = True
            entry["stage"] = "cancelled"
        else:
            return
        progress_map[prompt_id] = entry


def _detect_comfy_dir(explicit=None):
    candidates = []
    if explicit:
        candidates.append(Path(explicit))
    candidates.extend([
        ROOT.parent / "ComfyUI_windows_portable" / "ComfyUI",
        ROOT.parent / "ComfyUI",
    ])
    for cand in candidates:
        if cand and (cand / "models").is_dir():
            return cand
    return None


def _detect_upscayl_dir(explicit=None):
    candidates = []
    if explicit:
        candidates.append(Path(explicit))
    local_app = os.environ.get("LOCALAPPDATA", "")
    candidates.extend([
        Path(r"E:\tool\upscayl"),
        ROOT.parent / "upscayl",
        Path(r"C:\Program Files\Upscayl"),
        Path(local_app) / "Programs" / "upscayl" if local_app else None,
    ])
    for cand in candidates:
        if not cand:
            continue
        bin_path = cand / "resources" / "bin" / "upscayl-bin.exe"
        models_dir = cand / "resources" / "models"
        if bin_path.is_file() and models_dir.is_dir():
            return cand
    return None


def discover_upscayl_models(upscayl_dir):
    if not upscayl_dir:
        return []
    models_dir = Path(upscayl_dir) / "resources" / "models"
    if not models_dir.is_dir():
        return []
    params = {p.stem for p in models_dir.glob("*.param")}
    bins = {p.stem for p in models_dir.glob("*.bin")}
    ready = params & bins
    ordered = [name for name in UPSCAYL_PREFERRED_MODELS if name in ready]
    rest = sorted(name for name in ready if name not in UPSCAYL_PREFERRED_MODELS)
    return ordered + rest


def _split_triggers(raw):
    items = []
    if isinstance(raw, str):
        for part in raw.replace("\n", ",").split(","):
            tok = part.strip()
            if tok and len(tok) <= 80:
                items.append(tok)
    elif isinstance(raw, list):
        for entry in raw:
            if isinstance(entry, str):
                items.extend(_split_triggers(entry))
    return items


def read_lora_metadata(loras_dir, lora_name):
    """Read trigger words, recommended strength, and notes from local LoRA sidecars or safetensors headers."""
    if not loras_dir or not isinstance(lora_name, str) or not lora_name or "\x00" in lora_name:
        return {}
    try:
        base_dir = Path(loras_dir).resolve()
        lora_path = (base_dir / lora_name.replace("\\", "/")).resolve()
        if not lora_path.is_relative_to(base_dir):
            return {}
    except (OSError, ValueError):
        return {}

    triggers = []
    seen = set()

    def add_triggers(items):
        for item in items:
            low = item.lower()
            if low not in seen and len(triggers) < 8:
                seen.add(low)
                triggers.append(item)

    strength = None
    notes = ""

    meta_path = lora_path.with_suffix(".metadata.json")
    if meta_path.is_file():
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8", errors="replace"))
            if isinstance(meta, dict):
                civ = meta.get("civitai")
                if isinstance(civ, dict):
                    add_triggers(_split_triggers(civ.get("trainedWords")))
                if not triggers:
                    add_triggers(_split_triggers(meta.get("tags")))
                tips = meta.get("usage_tips")
                if isinstance(tips, str) and tips.strip().startswith("{"):
                    try:
                        tips_obj = json.loads(tips)
                        st = tips_obj.get("strength")
                        if isinstance(st, (int, float)) and math.isfinite(st) and MIN_STRENGTH <= st <= MAX_STRENGTH:
                            strength = round(float(st), 2)
                    except ValueError:
                        pass
                raw_notes = meta.get("notes")
                if isinstance(raw_notes, str) and raw_notes.strip():
                    notes = raw_notes.strip()[:160]
        except (OSError, ValueError):
            pass

    civitai_path = lora_path.with_suffix(".civitai.info")
    if civitai_path.is_file():
        try:
            civ_info = json.loads(civitai_path.read_text(encoding="utf-8", errors="replace"))
            if isinstance(civ_info, dict):
                add_triggers(_split_triggers(civ_info.get("trainedWords")))
        except (OSError, ValueError):
            pass

    if not triggers and lora_path.suffix.lower() == ".safetensors" and lora_path.is_file():
        try:
            with open(lora_path, "rb") as f:
                len_bytes = f.read(8)
                if len(len_bytes) == 8:
                    header_len = struct.unpack("<Q", len_bytes)[0]
                    if 2 <= header_len <= 2_000_000:
                        header = json.loads(f.read(header_len).decode("utf-8", errors="replace"))
                        st_meta = header.get("__metadata__") if isinstance(header, dict) else None
                        if isinstance(st_meta, dict):
                            add_triggers(_split_triggers(st_meta.get("modelspec.trigger_phrase")))
                            add_triggers(_split_triggers(st_meta.get("trigger_words")))
                            if not triggers and isinstance(st_meta.get("ss_tag_frequency"), str):
                                try:
                                    freq_root = json.loads(st_meta["ss_tag_frequency"])
                                    counts = {}
                                    if isinstance(freq_root, dict):
                                        for bucket in freq_root.values():
                                            if isinstance(bucket, dict):
                                                for tag, cnt in bucket.items():
                                                    if isinstance(tag, str) and isinstance(cnt, (int, float)):
                                                        clean = tag.strip()
                                                        if clean and len(clean) <= 60:
                                                            counts[clean] = counts.get(clean, 0) + cnt
                                    top_tags = [k for k, _ in sorted(counts.items(), key=lambda kv: kv[1], reverse=True)[:5]]
                                    add_triggers(top_tags)
                                except ValueError:
                                    pass
        except (OSError, ValueError, struct.error):
            pass

    out = {}
    if triggers:
        out["triggers"] = triggers
    if strength is not None:
        out["strength"] = strength
    if notes:
        out["notes"] = notes
    return out


LORA_TAG_RE = re.compile(r"<lora:([^:<>]+?):([+-]?\d+(?:\.\d+)?)(?::[+-]?\d+(?:\.\d+)?)?>")
_LORA_EXT_RE = re.compile(r"\.(safetensors|ckpt|pt|bin)$", re.IGNORECASE)


def _lora_stem(name):
    normalized = str(name).strip().replace("\\", "/")
    return _LORA_EXT_RE.sub("", normalized)


def resolve_lora_name(raw_name, available_loras=None):
    """Match a LoRA tag stem or relative path to the exact available filename."""
    clean = str(raw_name or "").strip().replace("\\", "/")
    if not clean:
        return ""
    if available_loras:
        if clean in available_loras:
            return clean
        clean_stem = _lora_stem(clean)
        clean_base = clean_stem.split("/")[-1]
        clean_base_lower = clean_base.lower()
        for item in available_loras:
            if _lora_stem(item) == clean_stem:
                return item
        for item in available_loras:
            if _lora_stem(item).split("/")[-1] == clean_base:
                return item
        for item in available_loras:
            if _lora_stem(item).split("/")[-1].lower() == clean_base_lower:
                return item
    if not _LORA_EXT_RE.search(clean):
        return f"{clean}.safetensors"
    return clean


def parse_lora_preset_code(code, available_loras=None, default_lora=None):
    """Parse ComfyUI-LoraPresets `<lora:name:weight>` strings into Sakura Mobile entries."""
    if not isinstance(code, str) or not code.strip():
        return {"loras": [], "use_v5_prefix": False}
    entries = []
    seen = set()
    for raw_name, raw_strength in LORA_TAG_RE.findall(code):
        resolved = resolve_lora_name(raw_name, available_loras=available_loras)
        if not resolved or resolved in seen:
            continue
        try:
            strength = float(raw_strength)
        except ValueError:
            continue
        if not math.isfinite(strength):
            continue
        clamped = round(max(MIN_STRENGTH, min(MAX_STRENGTH, strength)), 2)
        if clamped == 0:
            clamped = 0.0
        seen.add(resolved)
        entries.append({"name": resolved, "strength": clamped, "enabled": True})
        if len(entries) >= MAX_LORAS:
            break
    default_stem = _lora_stem(default_lora).split("/")[-1].lower() if default_lora else ""
    use_v5_prefix = any(
        (default_lora and entry["name"] == default_lora)
        or (default_stem and _lora_stem(entry["name"]).split("/")[-1].lower() == default_stem)
        or _lora_stem(entry["name"]).split("/")[-1].lower().startswith("imprstyle_v5")
        for entry in entries
    )
    return {"loras": entries, "use_v5_prefix": use_v5_prefix}


def format_lora_preset_code(loras):
    """Serialize Sakura Mobile LoRA entries into `<lora:stem:weight>` lines."""
    if not loras:
        return ""
    selected = _parse_loras({"loras": loras}, "", available_loras=None)
    lines = []
    for name, strength in selected:
        stem = _lora_stem(name)
        rounded = round(float(strength), 2)
        weight = f"{rounded:.2f}".rstrip("0").rstrip(".")
        if weight in ("-0", ""):
            weight = "0"
        lines.append(f"<lora:{stem}:{weight}>")
    return "\n".join(lines)


def parse_png_params(png_path):
    """Extract workflow prompt, sampler, dimensions, and stacked LoRAs from a generated PNG."""
    result = {"loras": []}
    if Image is None:
        return result
    try:
        with Image.open(png_path) as im:
            result["width"], result["height"] = im.size
            raw_prompt = im.info.get("prompt")
    except OSError:
        return result
    if not isinstance(raw_prompt, str) or not raw_prompt:
        return result
    try:
        graph = json.loads(raw_prompt)
    except ValueError:
        return result
    if not isinstance(graph, dict):
        return result

    node11 = graph.get("11", {}).get("inputs", {}) if isinstance(graph.get("11"), dict) else {}
    node5 = graph.get("5", {}).get("inputs", {}) if isinstance(graph.get("5"), dict) else {}
    if isinstance(node11.get("string_b"), str):
        result["prompt"] = node11["string_b"]
        result["use_v5_prefix"] = bool(str(node11.get("string_a", "")).strip())
    elif isinstance(node5.get("text"), str):
        result["prompt"] = node5["text"]
        result["use_v5_prefix"] = False

    node6 = graph.get("6", {}).get("inputs", {}) if isinstance(graph.get("6"), dict) else {}
    if isinstance(node6.get("text"), str):
        result["negative"] = node6["text"]

    node7 = graph.get("7", {}).get("inputs", {}) if isinstance(graph.get("7"), dict) else {}
    if isinstance(node7.get("width"), int):
        result["width"] = node7["width"]
    if isinstance(node7.get("height"), int):
        result["height"] = node7["height"]

    node8 = graph.get("8", {}).get("inputs", {}) if isinstance(graph.get("8"), dict) else {}
    if isinstance(node8.get("seed"), int):
        result["seed"] = node8["seed"]
    if isinstance(node8.get("steps"), int):
        result["steps"] = node8["steps"]
    if isinstance(node8.get("cfg"), (int, float)):
        result["cfg"] = float(node8["cfg"])
    if isinstance(node8.get("sampler_name"), str):
        result["sampler"] = node8["sampler_name"]

    chain = []
    visited = set()
    ref = node8.get("model")
    while isinstance(ref, list) and len(ref) >= 1:
        nid = str(ref[0])
        if nid in visited:
            break
        visited.add(nid)
        node = graph.get(nid)
        if not isinstance(node, dict):
            break
        if node.get("class_type") in ("LoraLoaderModelOnly", "LoraLoader"):
            inputs = node.get("inputs", {})
            lname = inputs.get("lora_name")
            lstrength = inputs.get("strength_model", 1.0)
            if isinstance(lname, str) and lname:
                try:
                    val = round(float(lstrength), 2)
                except (TypeError, ValueError):
                    val = 1.0
                chain.append({"name": lname, "strength": val, "enabled": True})
            ref = inputs.get("model")
        else:
            break
    chain.reverse()
    result["loras"] = chain
    return result


def _safe_gallery_file(output_dir, filename):
    if not output_dir or not isinstance(filename, str) or not filename:
        return None
    if "/" in filename or "\\" in filename or ".." in filename or "\x00" in filename:
        return None
    if Path(filename).suffix.lower() != ".png":
        return None
    try:
        base = Path(output_dir).resolve()
        candidate = (base / filename).resolve()
        if candidate.is_relative_to(base) and candidate.is_file():
            return candidate
    except OSError:
        return None
    return None


def clean_caption_text(raw):
    if not isinstance(raw, str):
        return ""
    cleaned = re.sub(r"<think>[\s\S]*?</think>", "", raw, flags=re.IGNORECASE)
    cleaned = re.sub(r"\n{3,}", "\n\n", cleaned)
    return cleaned.strip()[:6000]


def build_negative_prompt(positive_text, engine="toriigate"):
    low = (positive_text or "").lower()
    neg = [
        "text",
        "watermark",
        "signature",
        "speech bubble",
        "blurry",
        "low quality",
        "worst quality",
        "jpeg artifacts",
    ]
    if "photorealistic" not in low and "realistic photo" not in low:
        neg.extend(["photorealistic", "3d render"])
    character_cues = (
        "1girl", "1boy", "woman", "man", "girl", "boy", "character",
        "portrait", "eyes", "hair", "face", "person", "smile", "hands",
    )
    if any(cue in low for cue in character_cues):
        neg.extend(["bad anatomy", "bad hands", "extra fingers", "missing fingers", "deformed face"])
    seen = set()
    out = []
    for item in neg:
        if item not in seen:
            seen.add(item)
            out.append(item)
    return ", ".join(out)


def recommend_aspect(width, height):
    """Match an image's aspect ratio and resolution closely onto the 64px generation grid."""
    if not width or not height or width <= 0 or height <= 0:
        return 896, 1152
    ratio = width / height
    tw = float(width)
    th = float(height)
    if tw * th > MAX_PIXELS:
        scale = math.sqrt(MAX_PIXELS / (tw * th))
        tw *= scale
        th *= scale
    if max(tw, th) > MAX_DIM:
        scale = MAX_DIM / max(tw, th)
        tw *= scale
        th *= scale
    if min(tw, th) < MIN_DIM:
        scale = MIN_DIM / min(tw, th)
        tw *= scale
        th *= scale
    tw = min(tw, float(MAX_DIM))
    th = min(th, float(MAX_DIM))
    if tw * th > MAX_PIXELS:
        scale = math.sqrt(MAX_PIXELS / (tw * th))
        tw *= scale
        th *= scale
    target_area = max(float(MIN_DIM * MIN_DIM), tw * th)
    best = (896, 1152)
    best_score = float("inf")
    for cw in range(MIN_DIM, MAX_DIM + 1, 64):
        for ch in range(MIN_DIM, MAX_DIM + 1, 64):
            area = cw * ch
            if area > MAX_PIXELS:
                continue
            aspect_err = abs(math.log((cw / ch) / ratio))
            size_err = abs(math.log(area / target_area))
            score = aspect_err * 3.0 + size_err
            if score < best_score - 1e-9:
                best_score = score
                best = (cw, ch)
    return best


def caption_workflow(image_name, engine="toriigate", caption_type="long", threshold=0.35):
    if not isinstance(image_name, str) or not image_name.strip():
        raise ValueError("图片名称无效")
    if engine == "toriigate":
        if caption_type not in CAPTION_TYPES:
            caption_type = "long"
        return {
            "1": {
                "class_type": "LoadImage",
                "inputs": {"image": image_name},
            },
            "2": {
                "class_type": "ToriiGate_GroundingBuilder",
                "inputs": {
                    "caption_type": caption_type,
                    "use_names": True,
                    "add_tags": False,
                    "tags": "",
                    "add_character_list": False,
                    "character_names": "",
                    "character_count": 1,
                    "add_character_tags": False,
                    "add_character_descriptions": False,
                    "char1_name": "",
                    "char1_tags": "",
                    "char1_description": "",
                    "char2_name": "",
                    "char2_tags": "",
                    "char2_description": "",
                    "char3_name": "",
                    "char3_tags": "",
                    "char3_description": "",
                    "char4_name": "",
                    "char4_tags": "",
                    "char4_description": "",
                    "char5_name": "",
                    "char5_tags": "",
                    "char5_description": "",
                },
            },
            "3": {
                "class_type": "ToriiGate_LlamaCppVisionGenerate",
                "inputs": {
                    "image": ["1", 0],
                    "prompt": ["2", 0],
                    "runtime": "local_gguf",
                    "local_model_path": "models/LLM/ToriiGate-0.5-Q4_K_M.gguf",
                    "local_mmproj_path": "models/LLM/ToriiGate-0.5-Q8_0.mmproj.gguf",
                    "server_url": "http://127.0.0.1:8080",
                    "model_name": "DraconicDragon/ToriiGate-0.5-GGUF:Q4_K_M",
                    "timeout": 120.0,
                    "chat_handler": "auto",
                    "n_ctx": 4096,
                    "n_gpu_layers": -1,
                    "n_threads": 0,
                    "keep_model_alive": False,
                    "verbose": False,
                    "custom_model_name": "",
                    "max_pixels_mp": 1.0,
                    "max_new_tokens": 768,
                    "temperature": 0.7,
                    "decoding": "sample",
                    "seed": secrets.randbelow(2**31),
                },
            },
            "4": {
                "class_type": "ShowText|pysssss",
                "inputs": {"text": ["3", 0]},
            },
        }
    if engine == "wd14":
        val = float(threshold)
        if not 0.1 <= val <= 0.95 or not math.isfinite(val):
            raise ValueError("WD14 阈值须在 0.10～0.95 之间")
        return {
            "1": {
                "class_type": "LoadImage",
                "inputs": {"image": image_name},
            },
            "2": {
                "class_type": "WD14Tagger|pysssss",
                "inputs": {
                    "image": ["1", 0],
                    "model": "wd-eva02-large-tagger-v3",
                    "threshold": round(val, 2),
                    "character_threshold": 0.85,
                    "replace_underscore": True,
                    "trailing_comma": False,
                    "exclude_tags": "",
                },
            },
            "4": {
                "class_type": "ShowText|pysssss",
                "inputs": {"text": ["2", 0]},
            },
        }
    raise ValueError("未知反推模型")


def extract_caption_output(history):
    if not isinstance(history, dict):
        return ""
    outputs = history.get("outputs")
    if not isinstance(outputs, dict):
        return ""
    for nid in ("4", "2", *outputs.keys()):
        node_out = outputs.get(nid)
        if not isinstance(node_out, dict):
            continue
        for key in ("text", "tags", "caption"):
            val = node_out.get(key)
            if isinstance(val, list):
                joined = ", ".join(str(x).strip() for x in val if isinstance(x, str) and x.strip())
                if joined:
                    return clean_caption_text(joined)
            elif isinstance(val, str) and val.strip():
                return clean_caption_text(val)
    return ""


def extract_upscale_models(object_info):
    if not isinstance(object_info, dict):
        return []
    node = object_info.get("UpscaleModelLoader")
    if not isinstance(node, dict):
        return []
    required = node.get("input", {}).get("required", {})
    if not isinstance(required, dict):
        return []
    spec = required.get("model_name")
    if not isinstance(spec, list) or not spec:
        return []
    options = None
    if isinstance(spec[0], list):
        options = spec[0]
    elif len(spec) > 1 and isinstance(spec[1], dict) and isinstance(spec[1].get("options"), list):
        options = spec[1]["options"]
    if options is None:
        return []
    seen = set()
    result = []
    for item in options:
        if isinstance(item, str) and item and item not in seen:
            seen.add(item)
            result.append(item)
    return result


def upscale_sd_workflow(template, image_name, data, available_loras=None, available_upscale_models=None):
    """Build an UltimateSDUpscale 2nd-pass sampling workflow graph."""
    if not isinstance(image_name, str) or not image_name.strip():
        raise ValueError("图片名称无效")
    scale = number(data, "scale", 2.0, 1.2, 3.0, float)
    denoise = number(data, "denoise", 0.25, 0.05, 0.8, float)
    steps = number(data, "steps", 10, 4, 32, int)
    cfg = number(data, "cfg", 1.0, 1.0, 5.0, float)
    sampler = data.get("sampler", "er_sde")
    if sampler not in ("er_sde", "euler", "dpmpp_2m"):
        raise ValueError("未知采样器")
    tile_size = data.get("tile_size", 1024)
    if type(tile_size) is not int or tile_size not in (512, 768, 1024):
        raise ValueError("分块尺寸须为 512、768 或 1024")
    default_model = (
        available_upscale_models[0]
        if available_upscale_models
        else "4xUltrasharp_4xUltrasharpV10.pt"
    )
    upscale_model = data.get("upscale_model") or default_model
    if not isinstance(upscale_model, str) or not upscale_model.strip() or "\x00" in upscale_model:
        raise ValueError("超分模型名称无效")
    if available_upscale_models is not None and upscale_model not in available_upscale_models:
        raise ValueError(f"电脑本地未找到超分模型：{upscale_model}")

    raw_prompt = data.get("prompt")
    prompt = raw_prompt.strip() if isinstance(raw_prompt, str) and raw_prompt.strip() else "masterpiece, best quality, highres, detailed"
    if len(prompt) > 6000:
        raise ValueError("正向提示词最多 6000 字")
    negative = data.get("negative", NEGATIVE)
    if not isinstance(negative, str) or len(negative) > 6000:
        raise ValueError("负向提示词最多 6000 字")

    has_loras = "loras" in data and data["loras"] is not None
    selected_loras = _parse_loras(data, "", available_loras) if has_loras else []
    use_v5_prefix = data.get("use_v5_prefix", False)
    if not isinstance(use_v5_prefix, bool):
        raise ValueError("use_v5_prefix 格式错误")

    g = copy.deepcopy(template)
    g.pop("4", None)
    g.pop("7", None)
    g.pop("9", None)

    model_ref = ["1", 0]
    for idx, (lora_name, lora_strength) in enumerate(selected_loras):
        node_id = "4" if idx == 0 else str(100 + idx)
        g[node_id] = {
            "class_type": "LoraLoaderModelOnly",
            "inputs": {
                "model": model_ref,
                "lora_name": lora_name,
                "strength_model": round(float(lora_strength), 4),
            },
        }
        model_ref = [node_id, 0]

    if use_v5_prefix:
        g["11"]["inputs"].update(string_a=PREFIX, delimiter=", ")
    else:
        g["11"]["inputs"].update(string_a="", delimiter="")
    g["11"]["inputs"]["string_b"] = prompt
    g["6"]["inputs"]["text"] = negative

    g["12"] = {
        "class_type": "LoadImage",
        "inputs": {"image": image_name},
    }
    g["13"] = {
        "class_type": "UpscaleModelLoader",
        "inputs": {"model_name": upscale_model},
    }
    seed = secrets.randbelow(2**31)
    if "seed" in data and data["seed"] is not None:
        seed = number(data, "seed", seed, 0, 2**31 - 1, int)
    g["8"] = {
        "class_type": "UltimateSDUpscale",
        "inputs": {
            "image": ["12", 0],
            "model": model_ref,
            "positive": ["5", 0],
            "negative": ["6", 0],
            "vae": ["3", 0],
            "upscale_by": round(float(scale), 2),
            "seed": seed,
            "steps": steps,
            "cfg": round(float(cfg), 2),
            "sampler_name": sampler,
            "scheduler": "simple",
            "denoise": round(float(denoise), 2),
            "upscale_model": ["13", 0],
            "mode_type": "Linear",
            "tile_width": tile_size,
            "tile_height": tile_size,
            "mask_blur": 16,
            "tile_padding": 32,
            "seam_fix_mode": "None",
            "seam_fix_denoise": 1.0,
            "seam_fix_width": 64,
            "seam_fix_mask_blur": 8,
            "seam_fix_padding": 16,
            "force_uniform_tiles": True,
            "tiled_decode": False,
        },
    }
    g["10"] = {
        "class_type": "SaveImage",
        "inputs": {
            "images": ["8", 0],
            "filename_prefix": "SakuraMobile/Upscale",
        },
    }
    return g, seed


def extract_loras(object_info):
    if not isinstance(object_info, dict):
        return []
    node = object_info.get("LoraLoaderModelOnly")
    if not isinstance(node, dict):
        return []
    required = node.get("input", {}).get("required", {})
    if not isinstance(required, dict):
        return []
    spec = required.get("lora_name")
    if not isinstance(spec, list) or not spec:
        return []
    options = None
    if isinstance(spec[0], list):
        options = spec[0]
    elif len(spec) > 1 and isinstance(spec[1], dict) and isinstance(spec[1].get("options"), list):
        options = spec[1]["options"]
    if options is None:
        return []
    seen = set()
    result = []
    for item in options:
        if isinstance(item, str) and item and item not in seen:
            seen.add(item)
            result.append(item)
    return result


def number(data, key, default, minimum, maximum, kind):
    value = data.get(key, default)
    if type(value) not in ((int,) if kind is int else (int, float)):
        raise ValueError(f"{key} 格式错误")
    if not minimum <= value <= maximum or not math.isfinite(value):
        raise ValueError(f"{key} 超出范围")
    return value


def _parse_loras(data, default_lora, available_loras=None):
    raw_loras = data.get("loras")
    if not isinstance(raw_loras, list):
        raise ValueError("loras 格式错误")
    if len(raw_loras) > MAX_LORAS:
        raise ValueError(f"最多只能叠加 {MAX_LORAS} 个 LoRA")
    selected = []
    for item in raw_loras:
        if not isinstance(item, dict):
            raise ValueError("loras 项格式错误")
        name = item.get("name")
        if not isinstance(name, str) or not name.strip() or len(name) > 512 or "\x00" in name:
            raise ValueError("LoRA 名称无效")
        if available_loras is not None and name not in available_loras:
            raise ValueError(f"电脑本地未找到 LoRA：{name}")
        enabled = item.get("enabled", True)
        if not isinstance(enabled, bool):
            raise ValueError("enabled 格式错误")
        strength = number(item, "strength", 1.0, MIN_STRENGTH, MAX_STRENGTH, float)
        if enabled and abs(strength) >= 1e-6:
            selected.append((name, strength))
    return selected


def workflow(template, data, available_loras=None):
    profile = data.get("workflow", "quick")
    recipe = data.get("recipe", "signature")
    if profile not in PROFILES or recipe not in RECIPES:
        raise ValueError("未知工作流或 LoRA 配方")
    prompt, negative = data.get("prompt"), data.get("negative", NEGATIVE)
    if not isinstance(prompt, str) or not prompt.strip() or len(prompt) > 6000:
        raise ValueError("请输入 1～6000 字的正向提示词")
    if not isinstance(negative, str) or len(negative) > 6000:
        raise ValueError("负向提示词最多 6000 字")
    g = copy.deepcopy(template)
    width = number(data, "width", 896, MIN_DIM, MAX_DIM, int)
    height = number(data, "height", 1152, MIN_DIM, MAX_DIM, int)
    if width % 64 or height % 64 or width * height > MAX_PIXELS:
        raise ValueError("宽高须为 64 的倍数，总像素不得超过 164 万")
    default_lora = g["4"]["inputs"]["lora_name"]
    has_loras = "loras" in data and data["loras"] is not None
    if has_loras:
        selected_loras = [] if recipe == "none" else _parse_loras(data, default_lora, available_loras)
    else:
        if recipe == "custom":
            raise ValueError("自定义配方需要提供 loras 列表")
        strength = number(data, "strength", RECIPES[recipe], MIN_STRENGTH, MAX_STRENGTH, float)
        if recipe == "none" or abs(strength) < 1e-6:
            selected_loras = []
        else:
            selected_loras = [(default_lora, strength)]
    use_v5_prefix = data.get("use_v5_prefix")
    if use_v5_prefix is None:
        if has_loras:
            use_v5_prefix = recipe in ("signature", "balanced") and bool(selected_loras)
        else:
            use_v5_prefix = bool(selected_loras)
    elif not isinstance(use_v5_prefix, bool):
        raise ValueError("use_v5_prefix 格式错误")
    del g["4"]
    model_ref = ["1", 0]
    for idx, (lora_name, lora_strength) in enumerate(selected_loras):
        node_id = "4" if idx == 0 else str(100 + idx)
        g[node_id] = {
            "class_type": "LoraLoaderModelOnly",
            "inputs": {
                "model": model_ref,
                "lora_name": lora_name,
                "strength_model": round(float(lora_strength), 4),
            },
        }
        model_ref = [node_id, 0]
    g["8"]["inputs"]["model"] = model_ref
    if use_v5_prefix:
        g["11"]["inputs"].update(string_a=PREFIX, delimiter=", ")
    else:
        g["11"]["inputs"].update(string_a="", delimiter="")
    g["11"]["inputs"]["string_b"] = prompt.strip()
    g["6"]["inputs"]["text"] = negative
    g["7"]["inputs"].update(width=width, height=height, batch_size=1)
    seed = secrets.randbelow(2**31)
    if profile == "studio":
        sampler = data.get("sampler", "er_sde")
        if sampler not in ("er_sde", "euler", "dpmpp_2m"):
            raise ValueError("未知采样器")
        seed = number(data, "seed", seed, 0, 2**31 - 1, int)
        g["8"]["inputs"].update(
            steps=number(data, "steps", 12, 4, 32, int),
            cfg=number(data, "cfg", 1, 1, 5, float),
            sampler_name=sampler,
        )
    g["8"]["inputs"]["seed"] = seed
    g["10"]["inputs"]["filename_prefix"] = "SakuraMobile/Anima"
    return g, seed


def discover(port):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as server:
        server.bind(("", port))
        while True:
            data, peer = server.recvfrom(128)
            if data == b"SAKURA_MOBILE_V1" and lan(peer[0]):
                server.sendto(b"SAKURA_MOBILE_V1", peer)


def lan(address):
    ip = ipaddress.ip_address(address)
    return ip.is_loopback or any(
        ip in ipaddress.ip_network(n)
        for n in (
            "192.168.0.0/16",
            "10.0.0.0/8",
            "172.16.0.0/12",
            "169.254.0.0/16",
            "100.64.0.0/10",
        )
    )


def _is_tailnet(address):
    try:
        return ipaddress.ip_address(address) in ipaddress.ip_network("100.64.0.0/10")
    except ValueError:
        return False


class AuthLimiter:
    """Thread-safe sliding-window rate limiter to block pairing brute-force attempts."""

    AUTH_WINDOW_SECONDS = 300.0
    AUTH_MAX_FAILURES = 10
    AUTH_LOCK_SECONDS = 300.0
    MAX_TRACKED_IPS = 1024

    def __init__(self):
        self._lock = threading.Lock()
        self._failures = {}
        self._blocked_until = {}

    def _prune(self, now):
        window_start = now - self.AUTH_WINDOW_SECONDS
        expired_blocks = [ip for ip, until in self._blocked_until.items() if until <= now]
        for ip in expired_blocks:
            del self._blocked_until[ip]
        expired_failures = []
        for ip, stamps in self._failures.items():
            recent = [t for t in stamps if t >= window_start]
            if recent:
                self._failures[ip] = recent
            else:
                expired_failures.append(ip)
        for ip in expired_failures:
            del self._failures[ip]
        while len(self._failures) > self.MAX_TRACKED_IPS:
            oldest = min(self._failures, key=lambda k: self._failures[k][-1])
            del self._failures[oldest]
        while len(self._blocked_until) > self.MAX_TRACKED_IPS:
            oldest = min(self._blocked_until, key=self._blocked_until.get)
            del self._blocked_until[oldest]

    def is_blocked(self, client_ip, now=None):
        ts = time.monotonic() if now is None else now
        with self._lock:
            until = self._blocked_until.get(client_ip)
            if until is None:
                return False
            if until <= ts:
                del self._blocked_until[client_ip]
                return False
            return True

    def record_failure(self, client_ip, now=None):
        ts = time.monotonic() if now is None else now
        with self._lock:
            self._prune(ts)
            window_start = ts - self.AUTH_WINDOW_SECONDS
            stamps = [t for t in self._failures.get(client_ip, []) if t >= window_start]
            stamps.append(ts)
            self._failures[client_ip] = stamps
            if len(stamps) >= self.AUTH_MAX_FAILURES:
                self._blocked_until[client_ip] = ts + self.AUTH_LOCK_SECONDS
                del self._failures[client_ip]
                return True
            return False

    def clear(self, client_ip):
        with self._lock:
            self._failures.pop(client_ip, None)
            self._blocked_until.pop(client_ip, None)


class Bridge(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(
        self,
        port,
        comfy_port,
        token,
        template,
        allow_remote=False,
        trust_proxy=False,
        max_active_jobs=4,
        enable_ws=True,
        comfy_dir=None,
        upscayl_dir=None,
        bind_host="",
    ):
        self._request_slots = threading.BoundedSemaphore(24)
        self._stop_event = threading.Event()
        super().__init__((bind_host, port), Handler, bind_and_activate=False)
        try:
            self.server_bind()
            self.server_activate()
        except Exception:
            self.server_close()
            raise
        self.comfy = f"http://127.0.0.1:{comfy_port}"
        self.ws_url = f"ws://127.0.0.1:{comfy_port}/ws"
        self.client_id = f"sakura-mobile-{secrets.token_hex(8)}"
        self.token = token
        self.template = template
        self.default_lora = template["4"]["inputs"]["lora_name"]
        self.allow_remote = allow_remote
        self.trust_proxy = trust_proxy
        self.max_active_jobs = max_active_jobs
        self.comfy_dir = Path(comfy_dir) if comfy_dir else _detect_comfy_dir()
        self.loras_dir = (self.comfy_dir / "models" / "loras") if self.comfy_dir else None
        self.upscale_models_dir = (self.comfy_dir / "models" / "upscale_models") if self.comfy_dir else None
        self.output_dir = (self.comfy_dir / "output" / "SakuraMobile") if self.comfy_dir else None
        self.presets_file = (self.comfy_dir / "user" / "default" / "lora_presets.json") if self.comfy_dir else None
        self.upscayl_dir = _detect_upscayl_dir(upscayl_dir)
        self.auth_limiter = AuthLimiter()
        self.upscayl_starting = False
        self.jobs = {}
        self.job_meta = {}
        self.progress = {}
        self._lora_meta_cache = {}
        self._gallery_cache = {}
        self.lock = threading.Lock()
        if enable_ws and aiohttp is not None:
            threading.Thread(target=self._ws_worker, daemon=True).start()

    def process_request(self, request, client_address):
        if not self._request_slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self._request_slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._request_slots.release()

    def server_close(self):
        self._stop_event.set()
        super().server_close()

    def _ws_worker(self):
        try:
            asyncio.run(self._ws_loop())
        except Exception:
            pass

    async def _ws_loop(self):
        url = f"{self.ws_url}?clientId={self.client_id}"
        timeout = aiohttp.ClientTimeout(total=None, sock_connect=3, sock_read=None)
        while not self._stop_event.is_set():
            try:
                async with aiohttp.ClientSession(timeout=timeout) as session:
                    async with session.ws_connect(url, heartbeat=25.0) as ws:
                        while not self._stop_event.is_set():
                            try:
                                msg = await ws.receive(timeout=1.5)
                            except asyncio.TimeoutError:
                                continue
                            if msg.type == aiohttp.WSMsgType.TEXT:
                                try:
                                    apply_ws_event(self.progress, self.lock, json.loads(msg.data))
                                except ValueError:
                                    pass
                            elif msg.type in (
                                aiohttp.WSMsgType.CLOSED,
                                aiohttp.WSMsgType.CLOSE,
                                aiohttp.WSMsgType.ERROR,
                            ):
                                break
            except Exception:
                if self._stop_event.wait(2.0):
                    break

    def cancel_job(self, job):
        with self.lock:
            meta = self.job_meta.get(job, {})
            is_upscayl = meta.get("kind") == "upscayl"
            proc = meta.get("proc") if is_upscayl else None
            if is_upscayl:
                meta["interrupted"] = True
                if meta.get("state") == "running":
                    meta["state"] = "failed"
                    meta["error"] = "已取消超分"
        if is_upscayl:
            if proc is not None:
                try:
                    proc.terminate()
                except OSError:
                    pass
            with self.lock:
                entry = dict(self.progress.get(job, {}))
                entry["interrupted"] = True
                entry["stage"] = "cancelled"
                self.progress[job] = entry
            return True
        try:
            reply = self.query(f"/api/jobs/{job}/cancel", {})
            cancelled = bool(reply.get("cancelled", False))
        except HTTPError as exc:
            if exc.code not in (404, 405):
                raise
            cancelled = False
            queue = self.query("/queue")
            if any(row[1] == job for row in queue.get("queue_pending", [])):
                self.query("/queue", {"delete": [job]})
                cancelled = True
        if not cancelled:
            return False
        with self.lock:
            entry = dict(self.progress.get(job, {}))
            entry["interrupted"] = True
            entry["stage"] = "cancelled"
            self.progress[job] = entry
        return cancelled

    def upstream(self, path, payload=None):
        body = json.dumps(payload).encode() if payload is not None else None
        return urlopen(Request(self.comfy + path, body, {"Content-Type": "application/json"}), timeout=15)

    def query(self, path, payload=None):
        with self.upstream(path, payload) as reply:
            return json.load(reply)

    def caption_engines(self):
        engines = []
        checks = (
            ("toriigate", "/object_info/ToriiGate_LlamaCppVisionGenerate"),
            ("wd14", "/object_info/WD14Tagger%7Cpysssss"),
        )
        for key, endpoint in checks:
            try:
                info = self.query(endpoint)
                if isinstance(info, dict) and info:
                    engines.append(key)
            except (HTTPError, ValueError, TypeError, KeyError, OSError):
                continue
        return engines

    def sd_upscale_models(self):
        try:
            usdu_info = self.query("/object_info/UltimateSDUpscale")
            if not isinstance(usdu_info, dict) or not usdu_info:
                return []
        except (HTTPError, ValueError, TypeError, KeyError, OSError):
            return []
        try:
            loader_info = self.query("/object_info/UpscaleModelLoader")
            items = extract_upscale_models(loader_info)
            if items:
                return items
        except (HTTPError, ValueError, TypeError, KeyError, OSError):
            pass
        if self.upscale_models_dir and self.upscale_models_dir.is_dir():
            return sorted(
                p.name
                for p in self.upscale_models_dir.iterdir()
                if p.is_file() and p.suffix.lower() in (".pt", ".pth", ".safetensors")
            )
        return []

    def upscayl_models(self):
        return discover_upscayl_models(self.upscayl_dir)

    def upscale_engines(self):
        engines = []
        if self.sd_upscale_models():
            engines.append("upscale_sd")
        if self.upscayl_models():
            engines.append("upscayl")
        return engines

    def run_upscayl_job(self, job_id, src_path, out_path, model_name, scale, double_upscale=False, cleanup_src=False):
        bin_path = self.upscayl_dir / "resources" / "bin" / "upscayl-bin.exe"
        models_dir = self.upscayl_dir / "resources" / "models"
        flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
        pass1_tmp = None

        def run_pass(in_p, out_p):
            cmd = [
                str(bin_path),
                "-i",
                str(in_p),
                "-o",
                str(out_p),
                "-z",
                "4",
                "-s",
                str(scale),
                "-m",
                str(models_dir),
                "-n",
                model_name,
                "-f",
                "png",
            ]
            proc = subprocess.Popen(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                creationflags=flags,
            )
            with self.lock:
                meta = self.job_meta.get(job_id)
                if meta is not None:
                    meta["proc"] = proc
                if meta and meta.get("interrupted"):
                    proc.terminate()
            try:
                _, err_bytes = proc.communicate(timeout=300)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.communicate()
                raise
            finally:
                with self.lock:
                    if self.job_meta.get(job_id, {}).get("proc") is proc:
                        self.job_meta[job_id]["proc"] = None
            return proc.returncode, err_bytes.decode("utf-8", errors="replace")

        try:
            out_path.parent.mkdir(parents=True, exist_ok=True)
            if double_upscale:
                pass1_tmp = out_path.with_name(f".upscayl_pass1_{secrets.token_hex(4)}.png")
                rc, err = run_pass(src_path, pass1_tmp)
                with self.lock:
                    if self.job_meta.get(job_id, {}).get("interrupted"):
                        return
                if rc != 0 or not pass1_tmp.is_file():
                    raise RuntimeError(err.strip() or f"阿普升图第一遍失败（退出码 {rc}）")
                rc, err = run_pass(pass1_tmp, out_path)
            else:
                rc, err = run_pass(src_path, out_path)
            with self.lock:
                meta = self.job_meta.get(job_id)
                if not meta or meta.get("interrupted"):
                    if out_path.is_file():
                        try:
                            out_path.unlink()
                        except OSError:
                            pass
                    return
                if rc != 0 or not out_path.is_file():
                    meta["state"] = "failed"
                    meta["error"] = (err.strip() or f"阿普升图失败（退出码 {rc}）")[:300]
                else:
                    meta["state"] = "ready"
                    meta["output_file"] = str(out_path)
                    meta["proc"] = None
        except Exception as exc:
            with self.lock:
                meta = self.job_meta.get(job_id)
                if meta and not meta.get("interrupted"):
                    meta["state"] = "failed"
                    meta["error"] = str(exc)[:300]
        finally:
            if pass1_tmp and pass1_tmp.is_file():
                try:
                    pass1_tmp.unlink()
                except OSError:
                    pass
            if cleanup_src and src_path and Path(src_path).is_file():
                try:
                    Path(src_path).unlink()
                except OSError:
                    pass

            with self.lock:
                if job_id in self.job_meta:
                    self.job_meta[job_id]["worker_active"] = False

    def upload_image(self, image_bytes, filename="sakura_caption.jpg"):
        content_type = "image/png" if str(filename).lower().endswith(".png") else "image/jpeg"
        boundary = f"----SakuraBoundary{secrets.token_hex(12)}"
        parts = [
            f"--{boundary}\r\nContent-Disposition: form-data; name=\"overwrite\"\r\n\r\ntrue\r\n".encode("ascii"),
            f"--{boundary}\r\nContent-Disposition: form-data; name=\"type\"\r\n\r\ninput\r\n".encode("ascii"),
            (
                f"--{boundary}\r\n"
                f"Content-Disposition: form-data; name=\"image\"; filename=\"{filename}\"\r\n"
                f"Content-Type: {content_type}\r\n\r\n"
            ).encode("utf-8")
            + image_bytes
            + b"\r\n",
            f"--{boundary}--\r\n".encode("ascii"),
        ]
        body = b"".join(parts)
        req = Request(
            self.comfy + "/upload/image",
            body,
            {"Content-Type": f"multipart/form-data; boundary={boundary}"},
        )
        with urlopen(req, timeout=20) as reply:
            res = json.load(reply)
        name = res.get("name")
        if not isinstance(name, str) or not name:
            raise ValueError("ComfyUI 未返回上传文件名")
        sub = res.get("subfolder")
        return f"{sub}/{name}" if isinstance(sub, str) and sub else name

    def loras(self):
        try:
            items = extract_loras(self.query("/object_info/LoraLoaderModelOnly"))
            if items:
                return items
        except (HTTPError, ValueError, TypeError, KeyError):
            pass
        try:
            models = self.query("/models/loras")
        except HTTPError as exc:
            if exc.code == 404:
                return []
            raise
        if not isinstance(models, list):
            return []
        seen = set()
        result = []
        for item in models:
            if isinstance(item, str) and item and item not in seen:
                seen.add(item)
                result.append(item)
        return result

    def lora_metadata(self, lora_names):
        if not self.loras_dir or not self.loras_dir.is_dir():
            return {}
        out = {}
        for name in lora_names:
            try:
                base = self.loras_dir.resolve()
                p = (base / name.replace("\\", "/")).resolve()
                if not p.is_relative_to(base):
                    continue
                mtimes = []
                for cand in (p, p.with_suffix(".metadata.json"), p.with_suffix(".civitai.info")):
                    if cand.is_file():
                        mtimes.append(cand.stat().st_mtime_ns)
                stamp = tuple(mtimes)
            except OSError:
                continue
            with self.lock:
                cached = self._lora_meta_cache.get(name)
                if cached and cached[0] == stamp:
                    meta = cached[1]
                else:
                    meta = None
            if meta is None:
                meta = read_lora_metadata(self.loras_dir, name)
                with self.lock:
                    self._lora_meta_cache[name] = (stamp, meta)
            if meta:
                out[name] = meta
        return out

    def _read_raw_presets_locked(self):
        if not self.presets_file or not self.presets_file.is_file():
            return {}
        try:
            data = json.loads(self.presets_file.read_text(encoding="utf-8", errors="replace"))
        except (OSError, ValueError):
            return {}
        if not isinstance(data, dict):
            return {}
        return {str(k): str(v) for k, v in data.items()}

    def _write_raw_presets_locked(self, presets):
        self.presets_file.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.presets_file.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(presets, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, self.presets_file)

    def lora_presets(self, available_loras=None):
        with self.lock:
            raw = self._read_raw_presets_locked()
        result = []
        for name, code in raw.items():
            parsed = parse_lora_preset_code(
                code,
                available_loras=available_loras,
                default_lora=self.default_lora,
            )
            result.append({
                "name": name,
                "code": code,
                "loras": parsed["loras"],
                "use_v5_prefix": parsed["use_v5_prefix"],
                "source": "pc",
            })
        return result

    def save_lora_preset(self, name, loras=None, code=None):
        if not isinstance(name, str):
            raise ValueError("预设名称格式错误")
        clean_name = name.strip()
        if not clean_name or len(clean_name) > 64 or any(ch in clean_name for ch in ("\r", "\n", "\x00")):
            raise ValueError("预设名称须为 1～64 字，且不能包含换行符")
        if self.presets_file is None:
            raise RuntimeError("未检测到 ComfyUI 目录，无法写入电脑预设")
        if code is None:
            code_text = format_lora_preset_code(loras if loras is not None else [])
        elif isinstance(code, str):
            code_text = code.strip()
        else:
            raise ValueError("预设内容格式错误")
        with self.lock:
            presets = self._read_raw_presets_locked()
            presets[clean_name] = code_text
            self._write_raw_presets_locked(presets)
        return self.lora_presets(available_loras=self.loras())

    def delete_lora_preset(self, name):
        if not isinstance(name, str):
            raise ValueError("预设名称格式错误")
        clean_name = name.strip()
        if not clean_name:
            raise ValueError("请提供要删除的预设名称")
        if self.presets_file is None:
            raise RuntimeError("未检测到 ComfyUI 目录，无法删除电脑预设")
        with self.lock:
            presets = self._read_raw_presets_locked()
            if clean_name in presets:
                del presets[clean_name]
                self._write_raw_presets_locked(presets)
        return self.lora_presets(available_loras=self.loras())

    def gallery_list(self, offset=0, limit=24):
        if not self.output_dir or not self.output_dir.is_dir():
            return {"items": [], "total": 0, "has_more": False}
        entries = []
        for p in self.output_dir.iterdir():
            if p.is_file() and p.suffix.lower() == ".png":
                try:
                    entries.append((p.stat().st_mtime_ns, p))
                except OSError:
                    continue
        entries.sort(key=lambda item: (item[0], item[1].name), reverse=True)
        total = len(entries)
        page = entries[offset:offset + limit]
        items = []
        for mtime_ns, path in page:
            fname = path.name
            with self.lock:
                cached = self._gallery_cache.get(fname)
                params = cached[1] if cached and cached[0] == mtime_ns else None
            if params is None:
                params = parse_png_params(path)
                with self.lock:
                    if len(self._gallery_cache) >= MAX_GALLERY_CACHE:
                        self._gallery_cache.pop(next(iter(self._gallery_cache)))
                    self._gallery_cache[fname] = (mtime_ns, params)
            encoded = quote(fname, safe="")
            item = {
                "id": fname,
                "filename": fname,
                "created_at": int(mtime_ns // 1_000_000_000),
                "preview": f"/gallery/{encoded}/preview",
                "display": f"/gallery/{encoded}/display",
                "image": f"/gallery/{encoded}/image",
            }
            item.update(params)
            items.append(item)
        return {"items": items, "total": total, "has_more": offset + limit < total}


class Handler(BaseHTTPRequestHandler):
    server: Bridge

    def setup(self):
        super().setup()
        self.connection.settimeout(18)

    def log_message(self, *_):
        pass

    def reply(self, status, data):
        body = json.dumps(data, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def client_ip(self):
        peer = self.client_address[0]
        if self.server.trust_proxy:
            try:
                is_local_proxy = ipaddress.ip_address(peer).is_loopback
            except ValueError:
                is_local_proxy = False
            if is_local_proxy:
                for header in ("CF-Connecting-IP",):
                    raw = self.headers.get(header)
                    if not raw:
                        continue
                    candidate = raw.split(",")[0].strip()
                    try:
                        return str(ipaddress.ip_address(candidate))
                    except ValueError:
                        continue
        return peer

    def do_GET(self):
        self.handle_api()

    def do_POST(self):
        self.handle_api()

    def handle_api(self):
        try:
            if not self.server.allow_remote and not lan(self.client_address[0]):
                return self.reply(403, {"error": "仅接受局域网或组网连接"})
            remote_ip = self.client_ip()
            if self.server.auth_limiter.is_blocked(remote_ip):
                return self.reply(429, {"error": "配对码尝试次数过多，请 5 分钟后再试"})
            if not hmac.compare_digest(self.headers.get("Authorization", "").encode(),
                                       f"Bearer {self.server.token}".encode()):
                self.server.auth_limiter.record_failure(remote_ip)
                return self.reply(401, {"error": "配对码有误"})
            self.server.auth_limiter.clear(remote_ip)
            parsed_url = urlsplit(self.path)
            path = parsed_url.path
            parts = path.split("/")
            if self.command == "POST":
                if path == "/jobs":
                    return self.submit()
                if path == "/caption":
                    return self.submit_caption()
                if path == "/upscale":
                    return self.submit_upscale()
                if path == "/lora_presets":
                    return self.save_preset()
                if path == "/lora_presets/delete":
                    return self.delete_preset()
                if len(parts) == 4 and parts[1] == "jobs" and parts[3] == "cancel" and parts[2] in self.server.jobs:
                    cancelled = self.server.cancel_job(parts[2])
                    return self.reply(200, {"ok": True, "cancelled": cancelled})
            if self.command == "GET":
                if path == "/info":
                    self.server.query("/system_stats")
                    loras = self.server.loras()
                    engines = self.server.caption_engines()
                    sd_upscale_models = self.server.sd_upscale_models()
                    upscayl_models = self.server.upscayl_models()
                    up_engines = []
                    if sd_upscale_models:
                        up_engines.append("upscale_sd")
                    if upscayl_models:
                        up_engines.append("upscayl")
                    return self.reply(200, {
                        "service": "sakura-mobile",
                        "profiles": PROFILES,
                        "loras": loras,
                        "lora_meta": self.server.lora_metadata(loras),
                        "lora_presets": self.server.lora_presets(loras),
                        "lora_presets_supported": self.server.presets_file is not None,
                        "default_lora": self.server.default_lora,
                        "v5_prefix": PREFIX,
                        "remote_ready": True,
                        "trust_proxy": self.server.trust_proxy,
                        "allow_remote": self.server.allow_remote,
                        "display_preview": Image is not None,
                        "cancel_supported": True,
                        "gallery_supported": True,
                        "caption_engines": engines,
                        "caption_supported": bool(engines),
                        "upscale_engines": up_engines,
                        "upscale_supported": bool(up_engines),
                        "sd_upscale_models": sd_upscale_models,
                        "upscayl_models": upscayl_models,
                    })
                if path == "/loras":
                    loras = self.server.loras()
                    return self.reply(200, {
                        "loras": loras,
                        "lora_meta": self.server.lora_metadata(loras),
                        "lora_presets": self.server.lora_presets(loras),
                        "lora_presets_supported": self.server.presets_file is not None,
                        "default_lora": self.server.default_lora,
                    })
                if path == "/lora_presets":
                    return self.reply(200, {"presets": self.server.lora_presets(self.server.loras())})
                if path == "/gallery":
                    qs = parse_qs(parsed_url.query)
                    try:
                        offset = max(0, int(qs.get("offset", ["0"])[0]))
                        limit = min(60, max(1, int(qs.get("limit", ["24"])[0])))
                    except ValueError:
                        return self.reply(400, {"error": "分页参数格式错误"})
                    return self.reply(200, self.server.gallery_list(offset=offset, limit=limit))
                if len(parts) == 4 and parts[1] == "gallery":
                    return self.gallery_image(unquote(parts[2]), parts[3])
                if len(parts) in (3, 4) and parts[1] == "jobs" and parts[2] in self.server.jobs:
                    return self.job(parts[2], parts[3:])
            self.reply(404, {"error": "没有这个任务或接口"})
        except (BrokenPipeError, ConnectionResetError):
            return
        except HTTPError as exc:
            detail = exc.read(4096).decode(errors="replace")
            self.reply(502, {"error": f"ComfyUI 返回 {exc.code}。{detail[:450]}"})
        except (ValueError, TypeError, KeyError) as exc:
            self.reply(400, {"error": str(exc)})
        except OSError:
            self.reply(503, {"error": "连接电脑上的 ComfyUI 失败，请检查它是否已启动"})

    def save_preset(self):
        if self.server.presets_file is None:
            return self.reply(503, {"error": "未检测到 ComfyUI 目录，无法保存电脑预设"})
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 < size <= 20_000:
            return self.reply(400, {"error": "请求大小无效"})
        data = json.loads(self.rfile.read(size))
        if not isinstance(data, dict):
            return self.reply(400, {"error": "请求格式无效"})
        name = data.get("name")
        loras = data.get("loras")
        code = data.get("code")
        presets = self.server.save_lora_preset(name, loras=loras, code=code)
        clean_name = name.strip()
        self.reply(200, {"ok": True, "name": clean_name, "presets": presets})

    def delete_preset(self):
        if self.server.presets_file is None:
            return self.reply(503, {"error": "未检测到 ComfyUI 目录，无法删除电脑预设"})
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 < size <= 4_096:
            return self.reply(400, {"error": "请求大小无效"})
        data = json.loads(self.rfile.read(size))
        if not isinstance(data, dict):
            return self.reply(400, {"error": "请求格式无效"})
        presets = self.server.delete_lora_preset(data.get("name"))
        self.reply(200, {"ok": True, "presets": presets})

    def submit(self):
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 < size <= 50_000:
            return self.reply(400, {"error": "请求大小无效"})
        data = json.loads(self.rfile.read(size))
        if not isinstance(data, dict):
            return self.reply(400, {"error": "请求格式无效"})
        available_loras = None
        if isinstance(data.get("loras"), list) and data["loras"]:
            available_loras = set(self.server.loras())
        graph, seed = workflow(self.server.template, data, available_loras=available_loras)
        with self.server.lock:
            if self.server.max_active_jobs > 0:
                queue = self.server.query("/queue")
                active = len(queue.get("queue_running", [])) + len(queue.get("queue_pending", []))
                if active >= self.server.max_active_jobs:
                    return self.reply(429, {"error": "电脑生成队列繁忙，请稍后再试"})
            cutoff = time.monotonic() - 86400
            expired = [key for key, created in self.server.jobs.items() if created < cutoff]
            for key in expired:
                del self.server.jobs[key]
                self.server.job_meta.pop(key, None)
                self.server.progress.pop(key, None)
            while len(self.server.jobs) >= MAX_JOBS:
                oldest = next(iter(self.server.jobs))
                del self.server.jobs[oldest]
                self.server.job_meta.pop(oldest, None)
                self.server.progress.pop(oldest, None)
            job = self.server.query("/prompt", {"prompt": graph, "client_id": self.server.client_id})["prompt_id"]
            self.server.jobs[job] = time.monotonic()
            self.server.job_meta[job] = {"kind": "generate"}
            self.server.progress[job] = {"stage": "queued"}
        self.reply(201, {"job": job, "seed": seed})

    def submit_caption(self):
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 < size <= MAX_CAPTION_BODY:
            return self.reply(400, {"error": "图片过大（请控制在 6MB 以内）"})
        data = json.loads(self.rfile.read(size))
        if not isinstance(data, dict):
            return self.reply(400, {"error": "请求格式无效"})
        raw_b64 = data.get("image_base64")
        if not isinstance(raw_b64, str) or not raw_b64.strip():
            return self.reply(400, {"error": "请先选择一张图片"})
        if "," in raw_b64[:64]:
            raw_b64 = raw_b64.split(",", 1)[1]
        try:
            image_bytes = base64.b64decode(raw_b64, validate=True)
        except ValueError:
            return self.reply(400, {"error": "图片编码无效"})
        if not image_bytes:
            return self.reply(400, {"error": "图片内容为空"})

        w, h = 896, 1152
        if Image is not None:
            try:
                with io.BytesIO(image_bytes) as raw_buf, Image.open(raw_buf) as im, io.BytesIO() as out_buf:
                    w, h = im.size
                    if w * h > MAX_INPUT_PIXELS:
                        raise ValueError("image exceeds pixel budget")
                    im.thumbnail((1536, 1536))
                    im.convert("RGB").save(out_buf, format="JPEG", quality=90)
                    image_bytes = out_buf.getvalue()
            except Exception:
                return self.reply(400, {"error": "无法解析图片文件"})

        engine = data.get("engine", "toriigate")
        caption_type = data.get("caption_type", "long")
        threshold = number(data, "threshold", 0.35, 0.1, 0.95, float)
        orig_w = data.get("original_width")
        orig_h = data.get("original_height")
        if type(orig_w) is int and type(orig_h) is int and 1 <= orig_w <= 20000 and 1 <= orig_h <= 20000:
            src_w, src_h = orig_w, orig_h
        else:
            src_w, src_h = w, h
        rec_w, rec_h = recommend_aspect(src_w, src_h)


        uploaded = self.server.upload_image(image_bytes, filename=f"sakura_cap_{secrets.token_hex(4)}.jpg")
        graph = caption_workflow(uploaded, engine=engine, caption_type=caption_type, threshold=threshold)
        with self.server.lock:
            if self.server.max_active_jobs > 0:
                queue = self.server.query("/queue")
                active = len(queue.get("queue_running", [])) + len(queue.get("queue_pending", []))
                if active >= self.server.max_active_jobs:
                    return self.reply(429, {"error": "电脑生成队列繁忙，请稍后再试"})
            cutoff = time.monotonic() - 86400
            expired = [key for key, created in self.server.jobs.items() if created < cutoff]
            for key in expired:
                del self.server.jobs[key]
                self.server.job_meta.pop(key, None)
                self.server.progress.pop(key, None)
            while len(self.server.jobs) >= MAX_JOBS:
                oldest = next(iter(self.server.jobs))
                del self.server.jobs[oldest]
                self.server.job_meta.pop(oldest, None)
                self.server.progress.pop(oldest, None)
            job = self.server.query("/prompt", {"prompt": graph, "client_id": self.server.client_id})["prompt_id"]
            self.server.jobs[job] = time.monotonic()
            self.server.job_meta[job] = {
                "kind": "caption",
                "engine": engine,
                "source_width": src_w,
                "source_height": src_h,
                "recommended_width": rec_w,
                "recommended_height": rec_h,
            }
            self.server.progress[job] = {"stage": "captioning"}
        self.reply(201, {
            "job": job,
            "kind": "caption",
            "source_width": src_w,
            "source_height": src_h,
            "recommended_width": rec_w,
            "recommended_height": rec_h,
        })

    def _prune_jobs_locked(self):
        cutoff = time.monotonic() - 86400
        expired = [key for key, created in self.server.jobs.items() if created < cutoff]
        for key in expired:
            del self.server.jobs[key]
            self.server.job_meta.pop(key, None)
            self.server.progress.pop(key, None)
        while len(self.server.jobs) >= MAX_JOBS:
            oldest = next(iter(self.server.jobs))
            del self.server.jobs[oldest]
            self.server.job_meta.pop(oldest, None)
            self.server.progress.pop(oldest, None)

    def submit_upscale(self):
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 < size <= MAX_CAPTION_BODY:
            return self.reply(400, {"error": "请求或图片过大（请控制在 6MB 以内）"})
        data = json.loads(self.rfile.read(size))
        if not isinstance(data, dict):
            return self.reply(400, {"error": "请求格式无效"})

        gallery_id = data.get("gallery_id")
        src_file = None
        image_bytes = None
        if isinstance(gallery_id, str) and gallery_id.strip():
            src_file = _safe_gallery_file(self.server.output_dir, gallery_id.strip())
            if src_file is None:
                return self.reply(404, {"error": "未找到选中的素材成图"})
            with src_file.open("rb") as source:
                image_bytes = source.read(MAX_GALLERY_SOURCE_BYTES + 1)
            if len(image_bytes) > MAX_GALLERY_SOURCE_BYTES:
                return self.reply(400, {"error": "作品库原图超过 64 MiB"})
        else:
            raw_b64 = data.get("image_base64")
            if not isinstance(raw_b64, str) or not raw_b64.strip():
                return self.reply(400, {"error": "请先选择一张作品库素材或相册图片"})
            if "," in raw_b64[:64]:
                raw_b64 = raw_b64.split(",", 1)[1]
            try:
                image_bytes = base64.b64decode(raw_b64, validate=True)
            except ValueError:
                return self.reply(400, {"error": "图片编码无效"})
            if not image_bytes:
                return self.reply(400, {"error": "图片内容为空"})

        src_w, src_h = 896, 1152
        if Image is not None:
            try:
                with io.BytesIO(image_bytes) as buf, Image.open(buf) as im:
                    src_w, src_h = im.size
                    if src_w * src_h > MAX_INPUT_PIXELS:
                        raise ValueError("image exceeds pixel budget")
            except Exception:
                return self.reply(400, {"error": "无法解析图片文件"})

        engine = data.get("engine", "upscale_sd")
        if engine == "upscale_sd":
            sd_models = self.server.sd_upscale_models()
            if not sd_models:
                return self.reply(400, {"error": "电脑端未检测到 UltimateSDUpscale 节点或超分模型"})
            scale = number(data, "scale", 2.0, 1.2, 3.0, float)
            target_w = int(round(src_w * scale))
            target_h = int(round(src_h * scale))
            if target_w > MAX_UPSCALE_SD_DIM or target_h > MAX_UPSCALE_SD_DIM:
                return self.reply(
                    400,
                    {"error": f"AI 二采目标分辨率（{target_w}×{target_h}）超出上限 {MAX_UPSCALE_SD_DIM}px，请降低倍率"},
                )

            payload = dict(data)
            use_asset_recipe = data.get("use_asset_recipe", True)
            if not isinstance(use_asset_recipe, bool):
                raise ValueError("use_asset_recipe 格式错误")
            available_list = self.server.loras()
            available_set = set(available_list) if available_list else None
            if src_file is not None and use_asset_recipe:
                parsed = parse_png_params(src_file)
                if not isinstance(payload.get("prompt"), str) or not payload["prompt"].strip():
                    if parsed.get("prompt"):
                        payload["prompt"] = parsed["prompt"]
                if "negative" not in payload and parsed.get("negative") is not None:
                    payload["negative"] = parsed["negative"]
                if "loras" not in payload:
                    inherited = parsed.get("loras") or []
                    if available_set is not None:
                        inherited = [l for l in inherited if l.get("name") in available_set]
                    payload["loras"] = inherited
                if "use_v5_prefix" not in payload:
                    payload["use_v5_prefix"] = bool(parsed.get("use_v5_prefix", False))


            graph_loras = available_set if isinstance(payload.get("loras"), list) and payload["loras"] else None
            graph, seed = upscale_sd_workflow(
                self.server.template,
                "__pending__.png",
                payload,
                available_loras=graph_loras,
                available_upscale_models=sd_models,
            )
            uploaded = self.server.upload_image(image_bytes, filename=f"sakura_up_{secrets.token_hex(4)}.png")
            graph["12"]["inputs"]["image"] = uploaded

            with self.server.lock:
                if self.server.max_active_jobs > 0:
                    queue = self.server.query("/queue")
                    active = len(queue.get("queue_running", [])) + len(queue.get("queue_pending", []))
                    if active >= self.server.max_active_jobs:
                        return self.reply(429, {"error": "电脑生成队列繁忙，请稍后再试"})
                self._prune_jobs_locked()
                job_id = self.server.query("/prompt", {"prompt": graph, "client_id": self.server.client_id})["prompt_id"]
                self.server.jobs[job_id] = time.monotonic()
                self.server.job_meta[job_id] = {"kind": "upscale_sd"}
                self.server.progress[job_id] = {"stage": "loading"}
            return self.reply(201, {
                "job": job_id,
                "seed": seed,
                "kind": "upscale_sd",
                "target_width": target_w,
                "target_height": target_h,
            })

        if engine == "upscayl":
            u_models = self.server.upscayl_models()
            if not u_models:
                return self.reply(400, {"error": "电脑端未检测到 阿普升图 (Upscayl)"})
            model_name = data.get("model") or u_models[0]
            if not isinstance(model_name, str) or model_name not in u_models:
                return self.reply(400, {"error": f"未找到阿普升图模型：{model_name}"})
            raw_scale = data.get("scale", 2)
            if isinstance(raw_scale, bool) or not isinstance(raw_scale, (int, float)) or raw_scale not in (2, 3, 4):
                return self.reply(400, {"error": "阿普升图倍率须为 2、3 或 4"})
            scale_int = int(raw_scale)
            double_upscale = data.get("double_upscale", False)
            if not isinstance(double_upscale, bool):
                return self.reply(400, {"error": "double_upscale 格式错误"})
            factor = scale_int * scale_int if double_upscale else scale_int
            target_w = src_w * factor
            target_h = src_h * factor
            if target_w > MAX_UPSCAYL_DIM or target_h > MAX_UPSCAYL_DIM:
                return self.reply(
                    400,
                    {"error": f"阿普升图目标分辨率（{target_w}×{target_h}）超出上限 {MAX_UPSCAYL_DIM}px，请调低倍率或关闭双重升图"},
                )

            out_dir = self.server.output_dir or Path(tempfile.gettempdir()) / "SakuraMobileUpscale"
            out_dir.mkdir(parents=True, exist_ok=True)
            with self.server.lock:
                active = sum(meta.get("kind") == "upscayl" and meta.get("worker_active")
                             for meta in self.server.job_meta.values())
                if active:
                    return self.reply(429, {"error": "已有阿普升图任务在运行"})
                if self.server.upscayl_starting:
                    return self.reply(429, {"error": "正在准备阿普升图任务"})
                self.server.upscayl_starting = True
            try:
                return self.start_upscayl(src_file, image_bytes, out_dir, model_name, scale_int,
                                          double_upscale, target_w, target_h)
            finally:
                with self.server.lock:
                    self.server.upscayl_starting = False

        return self.reply(400, {"error": "未知超分引擎"})

    def start_upscayl(self, src_file, image_bytes, out_dir, model_name, scale_int,
                      double_upscale, target_w, target_h):
        cleanup_src = False
        if src_file is not None:
            src_path = src_file
        else:
            src_path = out_dir / f".src_{secrets.token_hex(6)}.png"
            if Image is not None:
                with io.BytesIO(image_bytes) as buf, Image.open(buf) as im:
                    im.save(src_path, format="PNG")
            else:
                src_path.write_bytes(image_bytes)
            cleanup_src = True

        out_path = out_dir / f"Upscayl_{int(time.time())}_{secrets.token_hex(3)}.png"
        job_id = f"upscayl-{secrets.token_hex(6)}"
        with self.server.lock:
            self._prune_jobs_locked()
            self.server.jobs[job_id] = time.monotonic()
            self.server.job_meta[job_id] = {
                "kind": "upscayl",
                "state": "running",
                "stage": "upscaling",
                "proc": None,
                "worker_active": True,
                "output_file": None,
                "error": None,
                "interrupted": False,
            }
            self.server.progress[job_id] = {"stage": "upscaling"}
        threading.Thread(
            target=self.server.run_upscayl_job,
            args=(job_id, src_path, out_path, model_name, scale_int),
            kwargs={"double_upscale": double_upscale, "cleanup_src": cleanup_src},
            daemon=True,
        ).start()
        return self.reply(201, {
            "job": job_id,
            "seed": 0,
            "kind": "upscayl",
            "target_width": target_w,
            "target_height": target_h,
        })

    def job(self, job, suffix):
        with self.server.lock:
            meta = dict(self.server.job_meta.get(job, {}))
            prog = dict(self.server.progress.get(job, {}))
        if meta.get("kind") == "upscayl":
            state = meta.get("state", "running")
            out_raw = meta.get("output_file")
            out_file = Path(out_raw) if out_raw else None
            if suffix:
                if suffix not in (["image"], ["preview"], ["display"]) or state != "ready" or not out_file or not out_file.is_file():
                    return self.reply(404, {"error": "超分成图还不可用"})
                return self._send_image_file(out_file, suffix[0])
            if state == "ready" and out_file and out_file.is_file():
                return self.reply(200, {"state": "ready"})
            if state == "failed" or meta.get("interrupted") or prog.get("interrupted"):
                return self.reply(200, {"state": "failed", "error": meta.get("error") or "超分失败"})
            return self.reply(200, {"state": "running", "stage": "upscaling"})
        history = self.server.query("/history/" + job).get(job)
        if meta.get("kind") == "caption":
            if suffix:
                return self.reply(404, {"error": "反推任务不包含成图"})
            if history:
                positive = extract_caption_output(history)
                if positive:
                    return self.reply(200, {
                        "state": "ready",
                        "kind": "caption",
                        "positive": positive,
                        "negative": build_negative_prompt(positive, engine=meta.get("engine", "toriigate")),
                        "source_width": meta.get("source_width"),
                        "source_height": meta.get("source_height"),
                        "recommended_width": meta.get("recommended_width", 896),
                        "recommended_height": meta.get("recommended_height", 1152),
                    })
                messages = history.get("status", {}).get("messages", [])
                interrupted = prog.get("interrupted") or any(m[0] == "execution_interrupted" for m in messages)
                if interrupted:
                    return self.reply(200, {"state": "failed", "error": "已取消反推"})
                error = next((m[1].get("exception_message") for m in messages if m[0] == "execution_error"), None)
                return self.reply(200, {"state": "failed", "error": error or "反推完成，但未提取到提示词"})
            queue = self.server.query("/queue")
            for group, state in (("queue_running", "running"), ("queue_pending", "queued")):
                if any(row[1] == job for row in queue.get(group, [])):
                    return self.reply(200, {"state": state, "stage": "captioning"})
            if prog.get("interrupted"):
                return self.reply(200, {"state": "failed", "error": "已取消反推"})
            return self.reply(200, {"state": "syncing", "stage": "captioning"})

        images = history.get("outputs", {}).get("10", {}).get("images", []) if history else []
        if suffix:
            if suffix not in (["image"], ["preview"], ["display"]) or not images:
                return self.reply(404, {"error": "成图还不可用"})
            fields = {key: images[0][key] for key in ("filename", "subfolder", "type")}
            with self.server.upstream("/view?" + urlencode(fields)) as reply:
                if suffix in (["preview"], ["display"]) and Image is not None:
                    is_display = suffix == ["display"]
                    max_box = (1280, 1280) if is_display else (360, 480)
                    with io.BytesIO(reply.read()) as raw, Image.open(raw) as thumbnail, io.BytesIO() as buffer:
                        thumbnail.thumbnail(max_box)
                        thumbnail.convert("RGB").save(
                            buffer,
                            format="JPEG",
                            quality=86 if is_display else 80,
                            optimize=True,
                            progressive=is_display,
                        )
                        preview = buffer.getvalue()
                    self.send_response(200)
                    self.send_header("Content-Type", "image/jpeg")
                    self.send_header("Content-Length", str(len(preview)))
                    self.end_headers()
                    self.wfile.write(preview)
                    return
                self.send_response(200)
                self.send_header("Content-Type", "image/png")
                if reply.headers.get("Content-Length"):
                    self.send_header("Content-Length", reply.headers["Content-Length"])
                self.end_headers()
                shutil.copyfileobj(reply, self.wfile, 65536)
            return
        if history:
            if images:
                return self.reply(200, {"state": "ready"})
            messages = history.get("status", {}).get("messages", [])
            interrupted = prog.get("interrupted") or any(m[0] == "execution_interrupted" for m in messages)
            if interrupted:
                return self.reply(200, {"state": "failed", "error": "已取消生成"})
            error = next((m[1].get("exception_message") for m in messages if m[0] == "execution_error"), None)
            return self.reply(200, {"state": "failed", "error": error or "任务结束，但没有生成图片"})
        queue = self.server.query("/queue")
        for group, state in (("queue_running", "running"), ("queue_pending", "queued")):
            if any(row[1] == job for row in queue.get(group, [])):
                payload = {"state": state}
                if "step" in prog and "total_steps" in prog:
                    payload["step"] = prog["step"]
                    payload["total_steps"] = prog["total_steps"]
                if prog.get("stage"):
                    payload["stage"] = prog["stage"]
                return self.reply(200, payload)
        if prog.get("interrupted"):
            return self.reply(200, {"state": "failed", "error": "已取消生成"})
        sync_payload = {"state": "syncing"}
        if prog.get("stage"):
            sync_payload["stage"] = prog["stage"]
        self.reply(200, sync_payload)

    def _send_image_file(self, file_path, variant):
        if variant in ("preview", "display") and Image is not None:
            is_display = variant == "display"
            max_box = (1280, 1280) if is_display else (360, 480)
            with Image.open(file_path) as im, io.BytesIO() as buffer:
                im.thumbnail(max_box)
                im.convert("RGB").save(
                    buffer,
                    format="JPEG",
                    quality=86 if is_display else 80,
                    optimize=True,
                    progressive=is_display,
                )
                payload = buffer.getvalue()
            self.send_response(200)
            self.send_header("Content-Type", "image/jpeg")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        self.send_response(200)
        self.send_header("Content-Type", "image/png")
        self.send_header("Content-Length", str(file_path.stat().st_size))
        self.end_headers()
        with open(file_path, "rb") as f:
            shutil.copyfileobj(f, self.wfile, 65536)

    def gallery_image(self, filename, variant):
        if variant not in ("image", "preview", "display"):
            return self.reply(404, {"error": "不支持的图片格式"})
        file_path = _safe_gallery_file(self.server.output_dir, filename)
        if file_path is None:
            return self.reply(404, {"error": "未找到该图片"})
        self._send_image_file(file_path, variant)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bind", default="", help="监听地址，穿透代理建议使用 127.0.0.1")
    parser.add_argument("--port", type=int, default=8766)
    parser.add_argument("--comfy-port", type=int, default=8188)
    parser.add_argument("--comfy-dir", default="", help="ComfyUI 根目录路径")
    parser.add_argument("--upscayl-dir", default="", help="阿普升图(Upscayl) 根目录路径")
    parser.add_argument("--allow-remote", action="store_true", help="允许非局域网来源直连（通常仅建议经反向代理或 VPN 使用）")
    parser.add_argument("--trust-proxy", action="store_true", help="信任来自本机穿透代理(frpc/cloudflared)的转发来源头用于限流")
    parser.add_argument("--max-active-jobs", type=int, default=4, help="允许排队和运行中的最大任务数")
    parser.add_argument("--rotate-token", action="store_true", help="重新生成配对码")
    args = parser.parse_args()
    template = json.loads((ROOT / "workflows" / "anima_turbo_v5.json").read_text(encoding="utf-8"))
    pairing = ROOT / "pairing.local"
    if args.rotate_token or not pairing.exists():
        pairing.write_text(secrets.token_urlsafe(24), encoding="ascii")
    token = pairing.read_text(encoding="ascii").strip()
    if len(token) < 24:
        parser.error("配对码无效，请关闭 Bridge 后使用 --rotate-token")
    server = Bridge(
        args.port,
        args.comfy_port,
        token,
        template,
        allow_remote=args.allow_remote,
        trust_proxy=args.trust_proxy,
        max_active_jobs=args.max_active_jobs,
        comfy_dir=args.comfy_dir or None,
        upscayl_dir=args.upscayl_dir or None,
        bind_host=args.bind,
    )
    if not args.bind:
        threading.Thread(target=discover, args=(args.port,), daemon=True).start()
    print(f"Sakura Mobile 端口 {args.port}  |  配对码 {token}", flush=True)
    if args.trust_proxy or args.allow_remote:
        print(
            f"远程保护  trust-proxy={'开' if args.trust_proxy else '关'}  "
            f"allow-remote={'开' if args.allow_remote else '关'}  队列上限={args.max_active_jobs}",
            flush=True,
        )
    for ip in socket.gethostbyname_ex(socket.gethostname())[2]:
        if lan(ip):
            tag = "组网隧道" if _is_tailnet(ip) else "局域网"
            print(f"手动连接 ({tag})  {ip}:{args.port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        server.server_close()


if __name__ == "__main__":
    main()
