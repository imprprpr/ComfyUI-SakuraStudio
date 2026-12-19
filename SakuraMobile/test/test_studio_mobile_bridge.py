import importlib.util
import json
import socket
import tempfile
import unittest
from pathlib import Path
from urllib.request import Request, urlopen

BRIDGE_MOD_PATH = (
    Path(__file__).resolve().parents[2]
    / "ComfyUI_windows_portable"
    / "ComfyUI"
    / "custom_nodes"
    / "ComfyUI-StudioTheme"
    / "mobile_bridge.py"
)
if not BRIDGE_MOD_PATH.is_file():
    raise unittest.SkipTest("desktop integration requires the local StudioTheme installation")

SPEC = importlib.util.spec_from_file_location("studio_mobile_bridge", BRIDGE_MOD_PATH)
assert SPEC is not None and SPEC.loader is not None
mobile_bridge = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mobile_bridge)


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class StudioMobileBridgeTests(unittest.TestCase):
    def test_discovers_bridge_and_lists_addresses(self):
        found = mobile_bridge._find_bridge_script()
        self.assertIsNotNone(found)
        self.assertTrue(found.name == "bridge.py" and found.is_file())

        lan, tail = mobile_bridge.list_addresses(8766)
        self.assertIsInstance(lan, list)
        self.assertIsInstance(tail, list)
        primary = mobile_bridge._primary_outbound_ip()
        if primary and not primary.startswith("100."):
            self.assertEqual(lan[0], f"{primary}:8766")

    def test_start_rotate_and_stop_managed_bridge(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            wf_dir = tmp_dir / "workflows"
            wf_dir.mkdir()
            real_bridge = mobile_bridge._find_bridge_script()
            assert real_bridge is not None
            (tmp_dir / "bridge.py").write_text(real_bridge.read_text(encoding="utf-8"), encoding="utf-8")
            (wf_dir / "anima_turbo_v5.json").write_text(
                (real_bridge.parent / "workflows" / "anima_turbo_v5.json").read_text(encoding="utf-8"),
                encoding="utf-8",
            )

            port = _free_port()
            mgr = mobile_bridge.MobileBridgeManager(port=port, bridge_path=tmp_dir / "bridge.py")
            try:
                st = mgr.start(comfy_port=8188, trust_proxy=True, auto_start=False)
                self.assertTrue(st["ok"], st.get("error"))
                self.assertTrue(st["running"])
                self.assertTrue(st["managed"])
                self.assertFalse(st["external"])
                self.assertTrue(st["trust_proxy"])
                old_token = st["token"]
                self.assertTrue(len(old_token) >= 16)

                # Rotate token and restart managed process cleanly
                new_token = mgr.rotate_token()
                self.assertNotEqual(old_token, new_token)
                restarted = mgr.restart(comfy_port=8188, trust_proxy=True, auto_start=True)
                self.assertTrue(restarted["ok"])
                self.assertTrue(restarted["running"])
                self.assertEqual(restarted["token"], new_token)

                # Unauthorized request should return 401 via HTTP (confirming new token active)
                req = Request(f"http://127.0.0.1:{port}/loras", headers={"Authorization": f"Bearer {old_token}"})
                with self.assertRaises(Exception) as ctx:
                    urlopen(req, timeout=3)
                self.assertEqual(getattr(ctx.exception, "code", None), 401)
            finally:
                stopped = mgr.stop()
                self.assertTrue(stopped["ok"])
                self.assertFalse(stopped["running"])
                self.assertFalse(stopped["managed"])


if __name__ == "__main__":
    unittest.main()
