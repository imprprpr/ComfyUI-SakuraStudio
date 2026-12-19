import base64
import io
import json
import struct
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

try:
    from PIL import Image, PngImagePlugin
except ImportError:
    Image = None
    PngImagePlugin = None

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

import bridge  # noqa: E402


TEMPLATE = json.loads((ROOT / "workflows" / "anima_turbo_v5.json").read_text(encoding="utf-8"))


class ExtractLorasTests(unittest.TestCase):
    def test_classic_object_info(self):
        payload = {
            "LoraLoaderModelOnly": {
                "input": {
                    "required": {
                        "lora_name": [
                            [
                                "imprstyle_V5_20261213_142420_r16.safetensors",
                                "zoda_v3_anima.safetensors",
                                "imprstyle_V5_20261213_142420_r16.safetensors",
                                "",
                            ]
                        ]
                    }
                }
            }
        }
        self.assertEqual(
            bridge.extract_loras(payload),
            [
                "imprstyle_V5_20261213_142420_r16.safetensors",
                "zoda_v3_anima.safetensors",
            ],
        )

    def test_v3_combo_object_info(self):
        payload = {
            "LoraLoaderModelOnly": {
                "input": {
                    "required": {
                        "lora_name": [
                            "COMBO",
                            {
                                "options": [
                                    "sub/style_a.safetensors",
                                    "style_b.safetensors",
                                    "sub/style_a.safetensors",
                                ]
                            },
                        ]
                    }
                }
            }
        }
        self.assertEqual(
            bridge.extract_loras(payload),
            ["sub/style_a.safetensors", "style_b.safetensors"],
        )

    def test_malformed_inputs_return_empty(self):
        self.assertEqual(bridge.extract_loras(None), [])
        self.assertEqual(bridge.extract_loras({}), [])
        self.assertEqual(bridge.extract_loras({"LoraLoaderModelOnly": {"input": {}}}), [])


class WorkflowLoraTests(unittest.TestCase):
    def base_request(self, **overrides):
        req = {
            "workflow": "quick",
            "prompt": "safe, solo, morning sunlight",
            "width": 896,
            "height": 1152,
        }
        req.update(overrides)
        return req

    def test_legacy_signature_and_none(self):
        graph, _ = bridge.workflow(TEMPLATE, self.base_request(recipe="signature"))
        self.assertEqual(graph["4"]["inputs"]["strength_model"], 1.42)
        self.assertEqual(graph["8"]["inputs"]["model"], ["4", 0])
        self.assertEqual(graph["11"]["inputs"]["string_a"], bridge.PREFIX)

        graph_none, _ = bridge.workflow(TEMPLATE, self.base_request(recipe="none"))
        self.assertNotIn("4", graph_none)
        self.assertEqual(graph_none["8"]["inputs"]["model"], ["1", 0])
        self.assertEqual(graph_none["11"]["inputs"]["string_a"], "")

    def test_legacy_custom_without_loras_rejected(self):
        with self.assertRaises(ValueError):
            bridge.workflow(TEMPLATE, self.base_request(recipe="custom"))

    def test_multi_lora_chaining_and_negative_weight(self):
        loras = [
            {"name": "imprstyle_V5_20261213_142420_r16.safetensors", "strength": 1.25, "enabled": True},
            {"name": "age_slider000200.safetensors", "strength": -0.65, "enabled": True},
            {"name": "disabled.safetensors", "strength": 0.9, "enabled": False},
            {"name": "zero.safetensors", "strength": 0.0, "enabled": True},
            {"name": "zoda_v3_anima.safetensors", "strength": 0.45, "enabled": True},
        ]
        available = {
            "imprstyle_V5_20261213_142420_r16.safetensors",
            "age_slider000200.safetensors",
            "disabled.safetensors",
            "zero.safetensors",
            "zoda_v3_anima.safetensors",
        }
        graph, _ = bridge.workflow(
            TEMPLATE,
            self.base_request(recipe="custom", loras=loras, use_v5_prefix=False),
            available_loras=available,
        )
        self.assertEqual(graph["4"]["inputs"]["lora_name"], "imprstyle_V5_20261213_142420_r16.safetensors")
        self.assertEqual(graph["4"]["inputs"]["model"], ["1", 0])
        self.assertEqual(graph["4"]["inputs"]["strength_model"], 1.25)

        self.assertEqual(graph["101"]["class_type"], "LoraLoaderModelOnly")
        self.assertEqual(graph["101"]["inputs"]["lora_name"], "age_slider000200.safetensors")
        self.assertEqual(graph["101"]["inputs"]["model"], ["4", 0])
        self.assertEqual(graph["101"]["inputs"]["strength_model"], -0.65)

        self.assertEqual(graph["102"]["inputs"]["lora_name"], "zoda_v3_anima.safetensors")
        self.assertEqual(graph["102"]["inputs"]["model"], ["101", 0])
        self.assertEqual(graph["102"]["inputs"]["strength_model"], 0.45)

        self.assertEqual(graph["8"]["inputs"]["model"], ["102", 0])
        self.assertEqual(graph["11"]["inputs"]["string_a"], "")
        self.assertEqual(graph["11"]["inputs"]["delimiter"], "")

    def test_missing_lora_and_limits_rejected(self):
        with self.assertRaises(ValueError):
            bridge.workflow(
                TEMPLATE,
                self.base_request(recipe="custom", loras=[{"name": "missing.safetensors", "strength": 1.0}]),
                available_loras={"zoda_v3_anima.safetensors"},
            )
        with self.assertRaises(ValueError):
            bridge.workflow(
                TEMPLATE,
                self.base_request(
                    recipe="custom",
                    loras=[{"name": f"l{i}.safetensors", "strength": 0.5} for i in range(bridge.MAX_LORAS + 1)],
                ),
            )
        with self.assertRaises(ValueError):
            bridge.workflow(
                TEMPLATE,
                self.base_request(recipe="custom", loras=[{"name": "a.safetensors", "strength": 2.5}]),
            )


class BridgeHttpTests(unittest.TestCase):
    def _request(self, port, path, token, payload=None, extra_headers=None):
        body = json.dumps(payload).encode() if payload is not None else None
        headers = {"Authorization": f"Bearer {token}"}
        if body is not None:
            headers["Content-Type"] = "application/json"
        if extra_headers:
            headers.update(extra_headers)
        req = Request(f"http://127.0.0.1:{port}{path}", body, headers)
        with urlopen(req, timeout=5) as resp:
            return resp.status, json.load(resp)

    def test_info_loras_and_fallback(self):
        state = {
            "object_info_status": 200,
            "submitted": None,
            "queue": {"queue_running": [], "queue_pending": []},
            "history": {},
            "cancel_calls": [],
            "interrupt_calls": 0,
            "legacy_cancel": False,
            "seq": 0,
        }
        png_bytes = b""
        if Image is not None:
            buf = io.BytesIO()
            Image.new("RGB", (1800, 2200), (120, 160, 200)).save(buf, format="PNG")
            png_bytes = buf.getvalue()

        class MockComfy(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def _send(self, code, data):
                raw = json.dumps(data).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                if self.path == "/system_stats":
                    return self._send(200, {"system": {}})
                if self.path == "/queue":
                    return self._send(200, state["queue"])
                if self.path.startswith("/history/"):
                    job_id = self.path.split("/")[2]
                    return self._send(200, {job_id: state["history"]} if state["history"] else {})
                if self.path.startswith("/view?"):
                    self.send_response(200)
                    self.send_header("Content-Type", "image/png")
                    self.send_header("Content-Length", str(len(png_bytes)))
                    self.end_headers()
                    self.wfile.write(png_bytes)
                    return
                if self.path == "/object_info/LoraLoaderModelOnly":
                    if state["object_info_status"] != 200:
                        return self._send(state["object_info_status"], {"error": "unavailable"})
                    return self._send(
                        200,
                        {
                            "LoraLoaderModelOnly": {
                                "input": {
                                    "required": {
                                        "lora_name": [
                                            [
                                                "imprstyle_V5_20261213_142420_r16.safetensors",
                                                "zoda_v3_anima.safetensors",
                                            ]
                                        ]
                                    }
                                }
                            }
                        },
                    )
                if self.path == "/models/loras":
                    return self._send(200, ["fallback_a.safetensors", "fallback_b.safetensors"])
                return self._send(404, {})

            def do_POST(self):
                if self.path == "/prompt":
                    size = int(self.headers.get("Content-Length", "0"))
                    state["submitted"] = json.loads(self.rfile.read(size))
                    state["seq"] += 1
                    jid = "job-123" if state["seq"] == 1 else f"job-{state['seq']}"
                    return self._send(200, {"prompt_id": jid})
                if self.path.startswith("/api/jobs/") and self.path.endswith("/cancel"):
                    if state["legacy_cancel"]:
                        return self._send(404, {"error": "not found"})
                    jid = self.path.split("/")[3]
                    state["cancel_calls"].append(jid)
                    return self._send(200, {"cancelled": True})
                if self.path == "/interrupt":
                    state["interrupt_calls"] += 1
                    return self._send(200, {})
                return self._send(404, {})

        comfy = ThreadingHTTPServer(("127.0.0.1", 0), MockComfy)
        comfy_port = comfy.server_address[1]
        threading.Thread(target=comfy.serve_forever, daemon=True).start()

        server = bridge.Bridge(
            0, comfy_port, "secret-token", TEMPLATE, trust_proxy=True, max_active_jobs=2, enable_ws=False
        )
        bridge_port = server.server_address[1]
        threading.Thread(target=server.serve_forever, daemon=True).start()

        try:
            status, info = self._request(bridge_port, "/info", "secret-token")
            self.assertEqual(status, 200)
            self.assertEqual(info["service"], "sakura-mobile")
            self.assertTrue(info["remote_ready"])
            self.assertTrue(info["trust_proxy"])
            self.assertTrue(info["cancel_supported"])
            self.assertEqual(info["display_preview"], Image is not None)
            self.assertEqual(
                info["loras"],
                ["imprstyle_V5_20261213_142420_r16.safetensors", "zoda_v3_anima.safetensors"],
            )
            self.assertEqual(info["default_lora"], "imprstyle_V5_20261213_142420_r16.safetensors")

            state["object_info_status"] = 404
            status, loras_res = self._request(bridge_port, "/loras", "secret-token")
            self.assertEqual(status, 200)
            self.assertEqual(loras_res["loras"], ["fallback_a.safetensors", "fallback_b.safetensors"])

            state["object_info_status"] = 200
            status, job_res = self._request(
                bridge_port,
                "/jobs",
                "secret-token",
                payload={
                    "workflow": "studio",
                    "recipe": "custom",
                    "loras": [{"name": "zoda_v3_anima.safetensors", "strength": 0.72, "enabled": True}],
                    "use_v5_prefix": False,
                    "prompt": "safe, sunlit room",
                    "negative": "text",
                    "width": 896,
                    "height": 1152,
                    "cfg": 1.5,
                    "steps": 14,
                    "sampler": "euler",
                    "seed": 42,
                },
            )
            self.assertEqual(status, 201)
            self.assertEqual(job_res, {"job": "job-123", "seed": 42})
            self.assertEqual(state["submitted"]["client_id"], server.client_id)
            prompt_graph = state["submitted"]["prompt"]
            self.assertEqual(prompt_graph["4"]["inputs"]["lora_name"], "zoda_v3_anima.safetensors")
            self.assertEqual(prompt_graph["4"]["inputs"]["strength_model"], 0.72)

            # Live WS step progress reported via GET /jobs/<id>
            state["queue"] = {"queue_running": [["0", "job-123"]], "queue_pending": []}
            bridge.apply_ws_event(
                server.progress,
                server.lock,
                {"type": "progress", "data": {"prompt_id": "job-123", "value": 7, "max": 14, "node": "8"}},
            )
            _, job_status = self._request(bridge_port, "/jobs/job-123", "secret-token")
            self.assertEqual(job_status, {"state": "running", "step": 7, "total_steps": 14, "stage": "sampling"})

            # Cancel running job via POST /jobs/<id>/cancel
            c_status, c_res = self._request(bridge_port, "/jobs/job-123/cancel", "secret-token", payload={})
            self.assertEqual(c_status, 200)
            self.assertEqual(c_res, {"ok": True, "cancelled": True})
            self.assertEqual(state["cancel_calls"], ["job-123"])

            # Legacy cancellation must not interrupt unrelated running work
            state["legacy_cancel"] = True
            c_status2, c_res2 = self._request(bridge_port, "/jobs/job-123/cancel", "secret-token", payload={})
            self.assertEqual(c_status2, 200)
            self.assertFalse(c_res2["cancelled"])
            self.assertEqual(state["interrupt_calls"], 0)
            state["legacy_cancel"] = False

            # Completed job returns /display (resized JPEG <= 1280px) while /image returns PNG
            if Image is not None:
                state["queue"] = {"queue_running": [], "queue_pending": []}
                state["history"] = {
                    "outputs": {"10": {"images": [{"filename": "out.png", "subfolder": "", "type": "output"}]}}
                }
                req_disp = Request(
                    f"http://127.0.0.1:{bridge_port}/jobs/job-123/display",
                    headers={"Authorization": "Bearer secret-token"},
                )
                with urlopen(req_disp, timeout=5) as resp_disp:
                    self.assertEqual(resp_disp.headers.get("Content-Type"), "image/jpeg")
                    with Image.open(io.BytesIO(resp_disp.read())) as im:
                        self.assertLessEqual(max(im.size), 1280)
                req_img = Request(
                    f"http://127.0.0.1:{bridge_port}/jobs/job-123/image",
                    headers={"Authorization": "Bearer secret-token"},
                )
                with urlopen(req_img, timeout=5) as resp_img:
                    self.assertEqual(resp_img.headers.get("Content-Type"), "image/png")
                    self.assertEqual(resp_img.read(), png_bytes)
                state["history"] = {}

            # FIFO eviction when server.jobs reaches MAX_JOBS (no 429 error)
            with server.lock:
                for idx in range(bridge.MAX_JOBS):
                    server.jobs[f"old-{idx}"] = 1e12 + idx
            fifo_status, _ = self._request(
                bridge_port,
                "/jobs",
                "secret-token",
                payload={"workflow": "quick", "recipe": "none", "prompt": "safe, tea"},
            )
            self.assertEqual(fifo_status, 201)
            self.assertEqual(len(server.jobs), bridge.MAX_JOBS)
            self.assertNotIn("old-0", server.jobs)

            with self.assertRaises(HTTPError) as err:
                self._request(
                    bridge_port,
                    "/jobs",
                    "secret-token",
                    payload={
                        "workflow": "quick",
                        "recipe": "custom",
                        "loras": [{"name": "not_on_pc.safetensors", "strength": 1.0}],
                        "prompt": "safe, tea",
                    },
                )
            self.assertEqual(err.exception.code, 400)

            # Queue protection should reject when ComfyUI active+pending >= max_active_jobs
            state["queue"] = {"queue_running": [["0", "r1"]], "queue_pending": [["1", "p1"]]}
            with self.assertRaises(HTTPError) as q_err:
                self._request(
                    bridge_port,
                    "/jobs",
                    "secret-token",
                    payload={"workflow": "quick", "recipe": "none", "prompt": "safe, tea"},
                )
            self.assertEqual(q_err.exception.code, 429)
            state["queue"] = {"queue_running": [], "queue_pending": []}

            # Rate limiting isolated per CF-Connecting-IP when trust_proxy=True
            for _ in range(bridge.AuthLimiter.AUTH_MAX_FAILURES):
                with self.assertRaises(HTTPError) as bad_auth:
                    self._request(
                        bridge_port,
                        "/info",
                        "wrong-token",
                        extra_headers={"CF-Connecting-IP": "203.0.113.9"},
                    )
                self.assertEqual(bad_auth.exception.code, 401)
            with self.assertRaises(HTTPError) as locked_err:
                self._request(
                    bridge_port,
                    "/info",
                    "secret-token",
                    extra_headers={"CF-Connecting-IP": "203.0.113.9"},
                )
            self.assertEqual(locked_err.exception.code, 429)

            # Different client IP remains unaffected
            other_status, _ = self._request(
                bridge_port,
                "/info",
                "secret-token",
                extra_headers={"CF-Connecting-IP": "203.0.113.10"},
            )
            self.assertEqual(other_status, 200)
        finally:
            server.shutdown()
            server.server_close()
            comfy.shutdown()
            comfy.server_close()


class WsEventTests(unittest.TestCase):
    def test_progress_state_and_stages(self):
        prog = {}
        lock = threading.Lock()
        bridge.apply_ws_event(
            prog,
            lock,
            {"type": "executing", "data": {"prompt_id": "p1", "node": "4"}},
        )
        self.assertEqual(prog["p1"]["stage"], "loading")
        bridge.apply_ws_event(
            prog,
            lock,
            {
                "type": "progress_state",
                "data": {
                    "prompt_id": "p1",
                    "nodes": {"8": {"state": "running", "value": 5, "max": 12}},
                },
            },
        )
        self.assertEqual(prog["p1"]["step"], 5)
        self.assertEqual(prog["p1"]["total_steps"], 12)
        self.assertEqual(prog["p1"]["stage"], "sampling")
        bridge.apply_ws_event(
            prog,
            lock,
            {"type": "execution_interrupted", "data": {"prompt_id": "p1"}},
        )
        self.assertTrue(prog["p1"]["interrupted"])
        self.assertEqual(prog["p1"]["stage"], "cancelled")


class MetadataAndGalleryTests(unittest.TestCase):
    def _write_safetensors_header(self, path: Path, metadata: dict):
        header_bytes = json.dumps({"__metadata__": metadata}).encode("utf-8")
        with open(path, "wb") as f:
            f.write(struct.pack("<Q", len(header_bytes)))
            f.write(header_bytes)
            f.write(b"\x00" * 16)

    def test_lora_metadata_extraction_and_path_safety(self):
        with tempfile.TemporaryDirectory() as tmp:
            loras_dir = Path(tmp) / "models" / "loras"
            loras_dir.mkdir(parents=True)

            # 1) .metadata.json + usage_tips + notes
            (loras_dir / "style_a.safetensors").write_bytes(b"stub")
            (loras_dir / "style_a.metadata.json").write_text(
                json.dumps(
                    {
                        "civitai": {"trainedWords": ["imprstyle, thin lineart", "imprstyle"]},
                        "usage_tips": json.dumps({"strength": 1.25}),
                        "notes": "Warm pastel lineart style",
                    }
                ),
                encoding="utf-8",
            )
            meta_a = bridge.read_lora_metadata(loras_dir, "style_a.safetensors")
            self.assertEqual(meta_a["triggers"], ["imprstyle", "thin lineart"])
            self.assertEqual(meta_a["strength"], 1.25)
            self.assertEqual(meta_a["notes"], "Warm pastel lineart style")

            # 2) safetensors header fallback (trigger_phrase + tag frequency)
            st_b = loras_dir / "style_b.safetensors"
            self._write_safetensors_header(
                st_b,
                {"modelspec.trigger_phrase": "@njsw33t, solo, looking at viewer"},
            )
            meta_b = bridge.read_lora_metadata(loras_dir, "style_b.safetensors")
            self.assertEqual(meta_b["triggers"], ["@njsw33t", "solo", "looking at viewer"])

            st_c = loras_dir / "style_c.safetensors"
            self._write_safetensors_header(
                st_c,
                {"ss_tag_frequency": json.dumps({"dir": {"tag1": 50, "tag2": 10}})},
            )
            meta_c = bridge.read_lora_metadata(loras_dir, "style_c.safetensors")
            self.assertEqual(meta_c["triggers"], ["tag1", "tag2"])

            # 3) path traversal rejected
            self.assertEqual(bridge.read_lora_metadata(loras_dir, "../secret.safetensors"), {})

    def test_parse_png_and_gallery_routes(self):
        if Image is None or PngImagePlugin is None:
            self.skipTest("Pillow not installed")
        with tempfile.TemporaryDirectory() as tmp:
            comfy_dir = Path(tmp)
            out_dir = comfy_dir / "output" / "SakuraMobile"
            out_dir.mkdir(parents=True)
            (comfy_dir / "models" / "loras").mkdir(parents=True)

            graph = {
                "1": {"class_type": "UNETLoader", "inputs": {}},
                "4": {
                    "class_type": "LoraLoaderModelOnly",
                    "inputs": {"model": ["1", 0], "lora_name": "first.safetensors", "strength_model": 1.15},
                },
                "101": {
                    "class_type": "LoraLoaderModelOnly",
                    "inputs": {"model": ["4", 0], "lora_name": "second.safetensors", "strength_model": -0.35},
                },
                "6": {"class_type": "CLIPTextEncode", "inputs": {"text": "watermark"}},
                "7": {"class_type": "EmptyLatentImage", "inputs": {"width": 896, "height": 1152}},
                "8": {
                    "class_type": "KSampler",
                    "inputs": {
                        "model": ["101", 0],
                        "seed": 777,
                        "steps": 14,
                        "cfg": 1.5,
                        "sampler_name": "euler",
                    },
                },
                "11": {
                    "class_type": "StringConcatenate",
                    "inputs": {"string_a": "imprstyle", "string_b": "1girl, coffee shop"},
                },
            }
            png_info = PngImagePlugin.PngInfo()
            png_info.add_text("prompt", json.dumps(graph))
            for idx in range(3):
                p = out_dir / f"Anima_0000{idx}_.png"
                Image.new("RGB", (896, 1152), (40 * idx, 80, 120)).save(p, format="PNG", pnginfo=png_info)

            parsed = bridge.parse_png_params(out_dir / "Anima_00000_.png")
            self.assertEqual(parsed["prompt"], "1girl, coffee shop")
            self.assertTrue(parsed["use_v5_prefix"])
            self.assertEqual(parsed["seed"], 777)
            self.assertEqual(parsed["steps"], 14)
            self.assertEqual(parsed["sampler"], "euler")
            self.assertEqual(
                parsed["loras"],
                [
                    {"name": "first.safetensors", "strength": 1.15, "enabled": True},
                    {"name": "second.safetensors", "strength": -0.35, "enabled": True},
                ],
            )

            server = bridge.Bridge(0, 8188, "tok", TEMPLATE, enable_ws=False, comfy_dir=comfy_dir)
            port = server.server_address[1]
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                req = Request(
                    f"http://127.0.0.1:{port}/gallery?offset=0&limit=2",
                    headers={"Authorization": "Bearer tok"},
                )
                with urlopen(req, timeout=5) as resp:
                    data = json.load(resp)
                self.assertEqual(data["total"], 3)
                self.assertTrue(data["has_more"])
                self.assertEqual(len(data["items"]), 2)
                first = data["items"][0]
                self.assertEqual(first["seed"], 777)

                req_prev = Request(
                    f"http://127.0.0.1:{port}{first['preview']}",
                    headers={"Authorization": "Bearer tok"},
                )
                with urlopen(req_prev, timeout=5) as rprev:
                    self.assertEqual(rprev.headers.get("Content-Type"), "image/jpeg")

                with self.assertRaises(HTTPError) as trav:
                    urlopen(
                        Request(
                            f"http://127.0.0.1:{port}/gallery/..%2Fsecret.png/image",
                            headers={"Authorization": "Bearer tok"},
                        ),
                        timeout=5,
                    )
                self.assertEqual(trav.exception.code, 404)
            finally:
                server.shutdown()
                server.server_close()


class CaptionWorkflowTests(unittest.TestCase):
    def test_clean_negative_and_workflow_builders(self):
        raw = "<think>\ninternal thoughts\n</think>\n\n1girl, solo,   sunlight\n\n\nwarm mood"
        self.assertEqual(bridge.clean_caption_text(raw), "1girl, solo,   sunlight\n\nwarm mood")

        neg_char = bridge.build_negative_prompt("1girl, smiling, amber eyes")
        self.assertIn("bad anatomy", neg_char)
        self.assertIn("photorealistic", neg_char)

        neg_photo = bridge.build_negative_prompt("photorealistic still life ceramic mug")
        self.assertNotIn("photorealistic", neg_photo)
        self.assertNotIn("bad anatomy", neg_photo)

        tg = bridge.caption_workflow("test.jpg", engine="toriigate", caption_type="short")
        self.assertEqual(tg["2"]["class_type"], "ToriiGate_GroundingBuilder")
        self.assertEqual(tg["2"]["inputs"]["caption_type"], "short")
        self.assertEqual(tg["3"]["class_type"], "ToriiGate_LlamaCppVisionGenerate")
        self.assertEqual(tg["4"]["class_type"], "ShowText|pysssss")

        wd = bridge.caption_workflow("test.jpg", engine="wd14", threshold=0.4)
        self.assertEqual(wd["2"]["class_type"], "WD14Tagger|pysssss")
        self.assertEqual(wd["2"]["inputs"]["threshold"], 0.4)

    def test_caption_endpoint_end_to_end(self):
        if Image is None:
            self.skipTest("Pillow not installed")
        state = {"uploaded": None, "submitted": None, "history": {}}

        class MockComfy(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def _send(self, code, data):
                raw = json.dumps(data).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                if self.path == "/system_stats":
                    return self._send(200, {"system": {}})
                if self.path == "/queue":
                    return self._send(200, {"queue_running": [], "queue_pending": []})
                if self.path == "/object_info/LoraLoaderModelOnly":
                    return self._send(200, {"LoraLoaderModelOnly": {"input": {"required": {"lora_name": [[]]}}}})
                if self.path == "/object_info/ToriiGate_LlamaCppVisionGenerate":
                    return self._send(200, {"ToriiGate_LlamaCppVisionGenerate": {}})
                if self.path == "/object_info/WD14Tagger%7Cpysssss":
                    return self._send(200, {"WD14Tagger|pysssss": {}})
                if self.path.startswith("/history/cap-job-1"):
                    return self._send(200, {"cap-job-1": state["history"]} if state["history"] else {})
                return self._send(404, {})

            def do_POST(self):
                size = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(size)
                if self.path == "/upload/image":
                    state["uploaded"] = body
                    return self._send(200, {"name": "uploaded_ref.jpg", "subfolder": ""})
                if self.path == "/prompt":
                    state["submitted"] = json.loads(body)
                    return self._send(200, {"prompt_id": "cap-job-1"})
                return self._send(404, {})

        comfy = ThreadingHTTPServer(("127.0.0.1", 0), MockComfy)
        comfy_port = comfy.server_address[1]
        threading.Thread(target=comfy.serve_forever, daemon=True).start()
        server = bridge.Bridge(0, comfy_port, "tok", TEMPLATE, enable_ws=False)
        port = server.server_address[1]
        threading.Thread(target=server.serve_forever, daemon=True).start()

        try:
            with urlopen(
                Request(f"http://127.0.0.1:{port}/info", headers={"Authorization": "Bearer tok"}),
                timeout=5,
            ) as r_info:
                info = json.load(r_info)
            self.assertTrue(info["caption_supported"])
            self.assertEqual(info["caption_engines"], ["toriigate", "wd14"])

            buf = io.BytesIO()
            Image.new("RGB", (600, 900), (200, 140, 160)).save(buf, format="JPEG")
            payload = json.dumps({
                "image_base64": base64.b64encode(buf.getvalue()).decode("ascii"),
                "engine": "toriigate",
                "caption_type": "long",
            }).encode()
            req_cap = Request(
                f"http://127.0.0.1:{port}/caption",
                payload,
                {"Authorization": "Bearer tok", "Content-Type": "application/json"},
            )
            with urlopen(req_cap, timeout=5) as r_cap:
                cap_res = json.load(r_cap)
            self.assertEqual(cap_res["job"], "cap-job-1")
            self.assertEqual(cap_res["kind"], "caption")
            self.assertEqual((cap_res["recommended_width"], cap_res["recommended_height"]), (640, 960))
            self.assertEqual(state["submitted"]["prompt"]["1"]["inputs"]["image"], "uploaded_ref.jpg")

            payload_hd = json.dumps({
                "image_base64": base64.b64encode(buf.getvalue()).decode("ascii"),
                "engine": "toriigate",
                "caption_type": "long",
                "original_width": 1920,
                "original_height": 1080,
            }).encode()
            with urlopen(
                Request(
                    f"http://127.0.0.1:{port}/caption",
                    payload_hd,
                    {"Authorization": "Bearer tok", "Content-Type": "application/json"},
                ),
                timeout=5,
            ) as r_hd:
                hd_res = json.load(r_hd)
            self.assertEqual((hd_res["recommended_width"], hd_res["recommended_height"]), (1472, 832))
            self.assertEqual((hd_res["source_width"], hd_res["source_height"]), (1920, 1080))

            state["history"] = {
                "outputs": {
                    "4": {"text": ["<think>\nplan\n</think>\n\nsolo, 1girl, silver hair, coffee mug"]}
                }
            }
            with urlopen(
                Request(f"http://127.0.0.1:{port}/jobs/cap-job-1", headers={"Authorization": "Bearer tok"}),
                timeout=5,
            ) as r_job:
                job_res = json.load(r_job)
            self.assertEqual(job_res["state"], "ready")
            self.assertEqual(job_res["kind"], "caption")
            self.assertEqual(job_res["positive"], "solo, 1girl, silver hair, coffee mug")
            self.assertIn("bad anatomy", job_res["negative"])
        finally:
            server.shutdown()
            server.server_close()
            comfy.shutdown()
            comfy.server_close()

    def test_recommend_aspect_and_resolution_bounds(self):
        self.assertEqual(bridge.recommend_aspect(896, 1152), (896, 1152))
        self.assertEqual(bridge.recommend_aspect(1024, 1024), (1024, 1024))
        self.assertEqual(bridge.recommend_aspect(1024, 1536), (1024, 1536))
        self.assertEqual(bridge.recommend_aspect(832, 1216), (832, 1216))
        self.assertEqual(bridge.recommend_aspect(1280, 1280), (1280, 1280))
        self.assertEqual(bridge.recommend_aspect(1920, 1080), (1472, 832))
        self.assertEqual(bridge.recommend_aspect(1080, 1920), (832, 1472))
        self.assertEqual(bridge.recommend_aspect(2048, 3072), (1024, 1536))
        self.assertEqual(bridge.recommend_aspect(200, 400), (384, 768))

        g1, _ = bridge.workflow(
            TEMPLATE,
            {"workflow": "studio", "prompt": "safe, solo", "width": 1024, "height": 1536},
        )
        self.assertEqual((g1["7"]["inputs"]["width"], g1["7"]["inputs"]["height"]), (1024, 1536))
        g2, _ = bridge.workflow(
            TEMPLATE,
            {"workflow": "studio", "prompt": "safe, solo", "width": 1472, "height": 832},
        )
        self.assertEqual((g2["7"]["inputs"]["width"], g2["7"]["inputs"]["height"]), (1472, 832))
        with self.assertRaises(ValueError):
            bridge.workflow(TEMPLATE, {"workflow": "studio", "prompt": "safe, solo", "width": 1600, "height": 1024})
        with self.assertRaises(ValueError):
            bridge.workflow(TEMPLATE, {"workflow": "studio", "prompt": "safe, solo", "width": 1536, "height": 1536})


class RemoteSecurityTests(unittest.TestCase):
    def test_lan_accepts_tailscale_and_rejects_public(self):
        self.assertTrue(bridge.lan("127.0.0.1"))
        self.assertTrue(bridge.lan("192.168.1.20"))
        self.assertTrue(bridge.lan("100.64.0.1"))
        self.assertTrue(bridge.lan("100.127.255.254"))
        self.assertFalse(bridge.lan("8.8.8.8"))
        self.assertFalse(bridge.lan("100.128.0.1"))

    def test_auth_limiter_blocks_and_clears(self):
        limiter = bridge.AuthLimiter()
        ip = "198.51.100.2"
        for i in range(bridge.AuthLimiter.AUTH_MAX_FAILURES - 1):
            self.assertFalse(limiter.record_failure(ip, now=100.0 + i))
            self.assertFalse(limiter.is_blocked(ip, now=100.0 + i))
        self.assertTrue(limiter.record_failure(ip, now=120.0))
        self.assertTrue(limiter.is_blocked(ip, now=121.0))
        self.assertFalse(limiter.is_blocked(ip, now=120.0 + bridge.AuthLimiter.AUTH_LOCK_SECONDS + 1.0))
        limiter.record_failure(ip, now=500.0)
        limiter.clear(ip)
        self.assertFalse(limiter.is_blocked(ip, now=501.0))


class LoraPresetsTests(unittest.TestCase):
    def test_parse_and_resolve_preset_code(self):
        available = [
            "ANIFR_CpL.safetensors",
            "MeMaAni V2 C.safetensors",
            "犬魔人_Anima_V1.safetensors",
            "anima_context_detailer_base10.safetensors",
            "imprstyle_V5_20261213_142420_r16.safetensors",
            "sub/anima-rl-v0.1.safetensors",
        ]
        code = (
            "<lora:MeMaAni V2 C:0.85>\n"
            "<lora:anima_context_detailer_base10:-0.7>\n"
            "<lora:犬魔人_Anima_V1:1.10:0.9>\n"
            "<lora:anima-rl-v0.1:0.45>"
        )
        parsed = bridge.parse_lora_preset_code(
            code,
            available_loras=available,
            default_lora="imprstyle_V5_20261213_142420_r16.safetensors",
        )
        self.assertEqual(
            parsed["loras"],
            [
                {"name": "MeMaAni V2 C.safetensors", "strength": 0.85, "enabled": True},
                {"name": "anima_context_detailer_base10.safetensors", "strength": -0.7, "enabled": True},
                {"name": "犬魔人_Anima_V1.safetensors", "strength": 1.1, "enabled": True},
                {"name": "sub/anima-rl-v0.1.safetensors", "strength": 0.45, "enabled": True},
            ],
        )
        self.assertFalse(parsed["use_v5_prefix"])

        v5_parsed = bridge.parse_lora_preset_code(
            "<lora:imprstyle_V5_20261213_142420_r16:1.42>",
            available_loras=available,
            default_lora="imprstyle_V5_20261213_142420_r16.safetensors",
        )
        self.assertTrue(v5_parsed["use_v5_prefix"])

        empty_parsed = bridge.parse_lora_preset_code("", available_loras=available)
        self.assertEqual(empty_parsed, {"loras": [], "use_v5_prefix": False})

    def test_format_lora_preset_code(self):
        formatted = bridge.format_lora_preset_code([
            {"name": "imprstyle_V5_20261213_142420_r16.safetensors", "strength": 1.10, "enabled": True},
            {"name": "disabled.safetensors", "strength": 0.8, "enabled": False},
            {"name": "zero.safetensors", "strength": 0.0, "enabled": True},
            {"name": "anima_context_detailer_base10.safetensors", "strength": -0.7, "enabled": True},
        ])
        self.assertEqual(
            formatted,
            "<lora:imprstyle_V5_20261213_142420_r16:1.1>\n<lora:anima_context_detailer_base10:-0.7>",
        )
        self.assertEqual(bridge.format_lora_preset_code([]), "")

    def test_http_lora_presets_sync_and_crud(self):
        with tempfile.TemporaryDirectory() as tmp:
            comfy_dir = Path(tmp)
            presets_path = comfy_dir / "user" / "default" / "lora_presets.json"
            presets_path.parent.mkdir(parents=True, exist_ok=True)
            presets_path.write_text(
                json.dumps(
                    {
                        "01_通用主力": "<lora:ANIFR_CpL:0.65>\n<lora:anima_context_detailer_base10:0.5>",
                        "07_清空LoRA": "",
                    },
                    ensure_ascii=False,
                    indent=2,
                ),
                encoding="utf-8",
            )

            class MockComfy(BaseHTTPRequestHandler):
                def log_message(self, *_):
                    pass

                def _send(self, code, data):
                    raw = json.dumps(data).encode()
                    self.send_response(code)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    self.wfile.write(raw)

                def do_GET(self):
                    if self.path == "/system_stats":
                        return self._send(200, {"system": {}})
                    if self.path == "/object_info/LoraLoaderModelOnly":
                        return self._send(
                            200,
                            {
                                "LoraLoaderModelOnly": {
                                    "input": {
                                        "required": {
                                            "lora_name": [
                                                [
                                                    "ANIFR_CpL.safetensors",
                                                    "anima_context_detailer_base10.safetensors",
                                                    "犬魔人_Anima_V1.safetensors",
                                                ]
                                            ]
                                        }
                                    }
                                }
                            },
                        )
                    return self._send(404, {})

            comfy = ThreadingHTTPServer(("127.0.0.1", 0), MockComfy)
            comfy_port = comfy.server_address[1]
            threading.Thread(target=comfy.serve_forever, daemon=True).start()
            server = bridge.Bridge(
                0,
                comfy_port,
                "tok",
                TEMPLATE,
                enable_ws=False,
                comfy_dir=comfy_dir,
            )
            port = server.server_address[1]
            threading.Thread(target=server.serve_forever, daemon=True).start()

            try:
                with urlopen(
                    Request(f"http://127.0.0.1:{port}/info", headers={"Authorization": "Bearer tok"}),
                    timeout=5,
                ) as r_info:
                    info = json.load(r_info)
                self.assertTrue(info["lora_presets_supported"])
                self.assertEqual([p["name"] for p in info["lora_presets"]], ["01_通用主力", "07_清空LoRA"])
                self.assertEqual(info["lora_presets"][1]["loras"], [])

                with urlopen(
                    Request(f"http://127.0.0.1:{port}/loras", headers={"Authorization": "Bearer tok"}),
                    timeout=5,
                ) as r_loras:
                    loras_res = json.load(r_loras)
                self.assertEqual(len(loras_res["lora_presets"]), 2)

                save_req = Request(
                    f"http://127.0.0.1:{port}/lora_presets",
                    json.dumps({
                        "name": "09_测试犬魔人",
                        "loras": [{"name": "犬魔人_Anima_V1.safetensors", "strength": 1.1, "enabled": True}],
                    }).encode(),
                    {"Authorization": "Bearer tok", "Content-Type": "application/json"},
                )
                with urlopen(save_req, timeout=5) as r_save:
                    save_res = json.load(r_save)
                self.assertTrue(save_res["ok"])
                self.assertEqual([p["name"] for p in save_res["presets"]], ["01_通用主力", "07_清空LoRA", "09_测试犬魔人"])
                disk = json.loads(presets_path.read_text(encoding="utf-8"))
                self.assertEqual(disk["09_测试犬魔人"], "<lora:犬魔人_Anima_V1:1.1>")

                bad_req = Request(
                    f"http://127.0.0.1:{port}/lora_presets",
                    json.dumps({"name": "   ", "loras": []}).encode(),
                    {"Authorization": "Bearer tok", "Content-Type": "application/json"},
                )
                with self.assertRaises(HTTPError) as ctx:
                    urlopen(bad_req, timeout=5)
                self.assertEqual(ctx.exception.code, 400)

                del_req = Request(
                    f"http://127.0.0.1:{port}/lora_presets/delete",
                    json.dumps({"name": "09_测试犬魔人"}).encode(),
                    {"Authorization": "Bearer tok", "Content-Type": "application/json"},
                )
                with urlopen(del_req, timeout=5) as r_del:
                    del_res = json.load(r_del)
                self.assertTrue(del_res["ok"])
                self.assertEqual([p["name"] for p in del_res["presets"]], ["01_通用主力", "07_清空LoRA"])
                disk_after = json.loads(presets_path.read_text(encoding="utf-8"))
                self.assertNotIn("09_测试犬魔人", disk_after)
            finally:
                server.shutdown()
                server.server_close()
                comfy.shutdown()
                comfy.server_close()


class UpscaleWorkflowTests(unittest.TestCase):
    def test_upscale_sd_workflow_and_upscayl_discovery(self):
        with tempfile.TemporaryDirectory() as tmp:
            udir = Path(tmp) / "upscayl"
            (udir / "resources" / "bin").mkdir(parents=True)
            (udir / "resources" / "models").mkdir(parents=True)
            (udir / "resources" / "bin" / "upscayl-bin.exe").write_bytes(b"exe")
            for name in ("ultrasharp-4x", "upscayl-standard-4x", "custom-z-4x"):
                (udir / "resources" / "models" / f"{name}.param").write_text("p", encoding="utf-8")
                (udir / "resources" / "models" / f"{name}.bin").write_bytes(b"b")
            # Orphan without .bin should be ignored
            (udir / "resources" / "models" / "incomplete-4x.param").write_text("p", encoding="utf-8")

            detected = bridge._detect_upscayl_dir(explicit=udir)
            self.assertEqual(detected, udir)
            self.assertEqual(
                bridge.discover_upscayl_models(detected),
                ["upscayl-standard-4x", "ultrasharp-4x", "custom-z-4x"],
            )

        graph, seed = bridge.upscale_sd_workflow(
            TEMPLATE,
            "input_ref.png",
            {
                "scale": 2.0,
                "denoise": 0.25,
                "steps": 10,
                "cfg": 1.0,
                "sampler": "er_sde",
                "tile_size": 1024,
                "upscale_model": "4xUltrasharp_4xUltrasharpV10.pt",
                "loras": [{"name": "ANIFR_CpL.safetensors", "strength": 0.65, "enabled": True}],
                "use_v5_prefix": False,
                "prompt": "",
            },
            available_loras={"ANIFR_CpL.safetensors"},
            available_upscale_models=["4xUltrasharp_4xUltrasharpV10.pt"],
        )
        self.assertGreaterEqual(seed, 0)
        self.assertEqual(graph["12"]["class_type"], "LoadImage")
        self.assertEqual(graph["12"]["inputs"]["image"], "input_ref.png")
        self.assertEqual(graph["13"]["class_type"], "UpscaleModelLoader")
        self.assertEqual(graph["13"]["inputs"]["model_name"], "4xUltrasharp_4xUltrasharpV10.pt")
        self.assertEqual(graph["8"]["class_type"], "UltimateSDUpscale")
        self.assertEqual(len(graph["8"]["inputs"]), 25)
        self.assertEqual(graph["8"]["inputs"]["model"], ["4", 0])
        self.assertEqual(graph["11"]["inputs"]["string_b"], "masterpiece, best quality, highres, detailed")
        self.assertEqual(graph["10"]["inputs"]["images"], ["8", 0])
        self.assertNotIn("7", graph)
        self.assertNotIn("9", graph)

        with self.assertRaises(ValueError):
            bridge.upscale_sd_workflow(TEMPLATE, "ref.png", {"tile_size": 640})

    def test_http_upscale_sd_and_upscayl_endpoints(self):
        if Image is None or PngImagePlugin is None:
            self.skipTest("Pillow not installed")
        import time
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            comfy_dir = root / "ComfyUI"
            out_dir = comfy_dir / "output" / "SakuraMobile"
            out_dir.mkdir(parents=True)
            (comfy_dir / "models" / "upscale_models").mkdir(parents=True)

            # Save a generated gallery asset with embedded prompt + LoRA workflow metadata
            asset_path = out_dir / "Anima_00001_.png"
            meta_graph = {
                "1": {"class_type": "UNETLoader", "inputs": {"unet_name": "anima-turbo-v1.2.safetensors"}},
                "4": {
                    "class_type": "LoraLoaderModelOnly",
                    "inputs": {"model": ["1", 0], "lora_name": "ANIFR_CpL.safetensors", "strength_model": 0.65},
                },
                "6": {"class_type": "CLIPTextEncode", "inputs": {"text": "bad hands"}},
                "8": {"class_type": "KSampler", "inputs": {"model": ["4", 0], "seed": 42, "steps": 12, "cfg": 1.0, "sampler_name": "er_sde"}},
                "11": {"class_type": "StringConcatenate", "inputs": {"string_a": "", "string_b": "1girl, cozy cafe"}},
            }
            pnginfo = PngImagePlugin.PngInfo()
            pnginfo.add_text("prompt", json.dumps(meta_graph))
            Image.new("RGB", (896, 1152), (180, 140, 160)).save(asset_path, format="PNG", pnginfo=pnginfo)

            udir = root / "upscayl"
            (udir / "resources" / "bin").mkdir(parents=True)
            (udir / "resources" / "models").mkdir(parents=True)
            (udir / "resources" / "bin" / "upscayl-bin.exe").write_bytes(b"exe")
            for name in ("upscayl-standard-4x", "digital-art-4x"):
                (udir / "resources" / "models" / f"{name}.param").write_text("p", encoding="utf-8")
                (udir / "resources" / "models" / f"{name}.bin").write_bytes(b"b")

            state = {"submitted": None, "uploaded": False}

            class MockComfy(BaseHTTPRequestHandler):
                def log_message(self, *_):
                    pass

                def _send(self, code, data):
                    raw = json.dumps(data).encode()
                    self.send_response(code)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    self.wfile.write(raw)

                def do_GET(self):
                    if self.path == "/system_stats":
                        return self._send(200, {"system": {}})
                    if self.path == "/queue":
                        return self._send(200, {"queue_running": [], "queue_pending": []})
                    if self.path == "/object_info/LoraLoaderModelOnly":
                        return self._send(
                            200,
                            {"LoraLoaderModelOnly": {"input": {"required": {"lora_name": [["ANIFR_CpL.safetensors"]]}}}},
                        )
                    if self.path == "/object_info/UltimateSDUpscale":
                        return self._send(200, {"UltimateSDUpscale": {"input": {"required": {}}}})
                    if self.path == "/object_info/UpscaleModelLoader":
                        return self._send(
                            200,
                            {"UpscaleModelLoader": {"input": {"required": {"model_name": [["4xUltrasharp_4xUltrasharpV10.pt"]]}}}},
                        )
                    return self._send(404, {})

                def do_POST(self):
                    size = int(self.headers.get("Content-Length", "0"))
                    body = self.rfile.read(size)
                    if self.path == "/upload/image":
                        state["uploaded"] = True
                        return self._send(200, {"name": "upscale_src.png", "subfolder": ""})
                    if self.path == "/prompt":
                        state["submitted"] = json.loads(body)
                        return self._send(200, {"prompt_id": "up-sd-1"})
                    return self._send(404, {})

            comfy = ThreadingHTTPServer(("127.0.0.1", 0), MockComfy)
            comfy_port = comfy.server_address[1]
            threading.Thread(target=comfy.serve_forever, daemon=True).start()
            server = bridge.Bridge(
                0,
                comfy_port,
                "tok",
                TEMPLATE,
                enable_ws=False,
                comfy_dir=comfy_dir,
                upscayl_dir=udir,
            )
            port = server.server_address[1]
            threading.Thread(target=server.serve_forever, daemon=True).start()

            try:
                with urlopen(
                    Request(f"http://127.0.0.1:{port}/info", headers={"Authorization": "Bearer tok"}),
                    timeout=5,
                ) as r_info:
                    info = json.load(r_info)
                self.assertTrue(info["upscale_supported"])
                self.assertEqual(info["upscale_engines"], ["upscale_sd", "upscayl"])
                self.assertEqual(info["sd_upscale_models"], ["4xUltrasharp_4xUltrasharpV10.pt"])
                self.assertEqual(info["upscayl_models"], ["upscayl-standard-4x", "digital-art-4x"])

                # 1) AI 2nd-pass upscale inheriting prompt & LoRA from gallery asset
                sd_req = Request(
                    f"http://127.0.0.1:{port}/upscale",
                    json.dumps({
                        "engine": "upscale_sd",
                        "gallery_id": "Anima_00001_.png",
                        "scale": 2.0,
                        "denoise": 0.25,
                        "steps": 10,
                        "use_asset_recipe": True,
                    }).encode(),
                    {"Authorization": "Bearer tok", "Content-Type": "application/json"},
                )
                with urlopen(sd_req, timeout=5) as r_sd:
                    sd_res = json.load(r_sd)
                self.assertEqual(sd_res["job"], "up-sd-1")
                self.assertEqual((sd_res["target_width"], sd_res["target_height"]), (1792, 2304))
                self.assertTrue(state["uploaded"])
                submitted_graph = state["submitted"]["prompt"]
                self.assertEqual(submitted_graph["11"]["inputs"]["string_b"], "1girl, cozy cafe")
                self.assertEqual(submitted_graph["4"]["inputs"]["lora_name"], "ANIFR_CpL.safetensors")

                # Reject target > 4096px
                with self.assertRaises(HTTPError) as sd_too_big:
                    urlopen(
                        Request(
                            f"http://127.0.0.1:{port}/upscale",
                            json.dumps({"engine": "upscale_sd", "gallery_id": "Anima_00001_.png", "scale": 4.0}).encode(),
                            {"Authorization": "Bearer tok", "Content-Type": "application/json"},
                        ),
                        timeout=5,
                    )
                self.assertEqual(sd_too_big.exception.code, 400)

                # 2) Upscayl engine with mocked subprocess
                class FakeProc:
                    returncode = 0

                    def __init__(self, cmd):
                        out_idx = cmd.index("-o") + 1
                        out_p = Path(cmd[out_idx])
                        Image.new("RGB", (1792, 2304), (100, 180, 220)).save(out_p, format="PNG")

                    def communicate(self, timeout=None):
                        return b"", b""

                    def terminate(self):
                        pass

                with mock.patch.object(bridge.subprocess, "Popen", side_effect=lambda cmd, **kw: FakeProc(cmd)):
                    up_req = Request(
                        f"http://127.0.0.1:{port}/upscale",
                        json.dumps({
                            "engine": "upscayl",
                            "gallery_id": "Anima_00001_.png",
                            "model": "digital-art-4x",
                            "scale": 2,
                            "double_upscale": False,
                        }).encode(),
                        {"Authorization": "Bearer tok", "Content-Type": "application/json"},
                    )
                    with urlopen(up_req, timeout=5) as r_up:
                        up_res = json.load(r_up)
                    job_id = up_res["job"]
                    self.assertTrue(job_id.startswith("upscayl-"))

                    ready = False
                    for _ in range(25):
                        with urlopen(
                            Request(f"http://127.0.0.1:{port}/jobs/{job_id}", headers={"Authorization": "Bearer tok"}),
                            timeout=5,
                        ) as r_poll:
                            poll_res = json.load(r_poll)
                        if poll_res["state"] == "ready":
                            ready = True
                            break
                        time.sleep(0.05)
                    self.assertTrue(ready)

                with urlopen(
                    Request(f"http://127.0.0.1:{port}/jobs/{job_id}/display", headers={"Authorization": "Bearer tok"}),
                    timeout=5,
                ) as r_disp:
                    self.assertEqual(r_disp.headers.get("Content-Type"), "image/jpeg")

                with urlopen(
                    Request(f"http://127.0.0.1:{port}/jobs/{job_id}/image", headers={"Authorization": "Bearer tok"}),
                    timeout=5,
                ) as r_img:
                    self.assertEqual(r_img.headers.get("Content-Type"), "image/png")

                # Reject unknown upscayl model
                with self.assertRaises(HTTPError) as bad_model:
                    urlopen(
                        Request(
                            f"http://127.0.0.1:{port}/upscale",
                            json.dumps({"engine": "upscayl", "gallery_id": "Anima_00001_.png", "model": "nope"}).encode(),
                            {"Authorization": "Bearer tok", "Content-Type": "application/json"},
                        ),
                        timeout=5,
                    )
                self.assertEqual(bad_model.exception.code, 400)

                # Reject double upscale exceeding 6144px
                with self.assertRaises(HTTPError) as up_too_big:
                    urlopen(
                        Request(
                            f"http://127.0.0.1:{port}/upscale",
                            json.dumps({
                                "engine": "upscayl",
                                "gallery_id": "Anima_00001_.png",
                                "model": "upscayl-standard-4x",
                                "scale": 4,
                                "double_upscale": True,
                            }).encode(),
                            {"Authorization": "Bearer tok", "Content-Type": "application/json"},
                        ),
                        timeout=5,
                    )
                self.assertEqual(up_too_big.exception.code, 400)
            finally:
                server.shutdown()
                server.server_close()
                comfy.shutdown()
                comfy.server_close()


if __name__ == "__main__":
    unittest.main()
