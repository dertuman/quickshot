import base64
import http.server
import json
import os
import pathlib
import subprocess
import tempfile
import threading
import unittest

REPO = pathlib.Path(__file__).resolve().parents[1]
BIN = REPO / "build" / "QuickShot.app" / "Contents" / "MacOS" / "QuickShot"
TINY_PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
)


class MockKingdomsHandler(http.server.BaseHTTPRequestHandler):
    requests = []
    fail_chat = False

    def log_message(self, format, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8"))
        self.__class__.requests.append({
            "path": self.path,
            "headers": dict(self.headers.items()),
            "body": body,
        })
        if self.path == "/attachments":
            resp = {"ok": True, "record": {"id": "att_0123456789abcdef", "name": body.get("name"), "kind": "image"}}
            self._send(201, resp)
            return
        if self.path == "/chat/send":
            if self.__class__.fail_chat:
                self._send(409, {"ok": False, "error": "Subscription dispatch is on standby"})
                return
            tid = body.get("threadId") or "chat_abcdef0123456789"
            resp = {
                "ok": True,
                "thread": {"id": tid, "title": "QuickShot"},
                "userMessage": {"id": "msg_111111111111", "role": "user", "text": body.get("text", ""), "attachments": body.get("attachmentIds", [])},
                "assistantMessage": {"id": "msg_222222222222", "role": "assistant", "text": "Received screenshot."},
            }
            self._send(200, resp)
            return
        self._send(404, {"ok": False, "error": "Not found"})

    def _send(self, code, payload):
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


class KingdomsRouteTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not BIN.exists():
            raise unittest.SkipTest(f"QuickShot binary not built at {BIN}; run ./build.sh first")
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockKingdomsHandler)
        cls.port = cls.server.server_address[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        MockKingdomsHandler.requests.clear()
        MockKingdomsHandler.fail_chat = False

    def run_qs(self, args, env_extra=None):
        env = dict(os.environ)
        for k in ("KINGDOMS_ROUTE_PROMPTS", "KINGDOMS_ROUTE_PROMPTS_FILE", "KINGDOMS_URL", "KINGDOMS_PORT", "KINGDOMS_BEARER_TOKEN", "KINGDOMS_TOKEN"):
            env.pop(k, None)
        if env_extra:
            env.update(env_extra)
        return subprocess.run([str(BIN), *args], env=env, capture_output=True, text=True, timeout=30)

    def test_route_status_default_off_and_file_switch(self):
        with tempfile.TemporaryDirectory() as tmp:
            flag = pathlib.Path(tmp) / "route-prompts"
            r = self.run_qs(["--route-status"], {"KINGDOMS_ROUTE_PROMPTS_FILE": str(flag)})
            self.assertEqual(r.returncode, 0, r.stderr)
            st = json.loads(r.stdout)
            self.assertFalse(st["enabled"])
            self.assertEqual(st["target"], "t3")
            self.assertEqual(st["source"], "default")

            flag.write_text("# comment\non\n")
            r = self.run_qs(["--route-status"], {"KINGDOMS_ROUTE_PROMPTS_FILE": str(flag), "KINGDOMS_PORT": str(self.port)})
            self.assertEqual(r.returncode, 0, r.stderr)
            st = json.loads(r.stdout)
            self.assertTrue(st["enabled"])
            self.assertEqual(st["target"], "kingdoms")
            self.assertEqual(st["source"], "file")
            self.assertEqual(st["url"], f"http://127.0.0.1:{self.port}")

            r = self.run_qs(["--route-status"], {"KINGDOMS_ROUTE_PROMPTS_FILE": str(flag), "KINGDOMS_ROUTE_PROMPTS": "off"})
            st = json.loads(r.stdout)
            self.assertFalse(st["enabled"])
            self.assertEqual(st["source"], "env")

    def test_dry_run_t3_when_switch_off(self):
        with tempfile.TemporaryDirectory() as tmp:
            flag = pathlib.Path(tmp) / "route-prompts"
            img = pathlib.Path(tmp) / "shot.png"
            img.write_bytes(TINY_PNG)
            r = self.run_qs(
                ["--send", "--image", str(img), "--prompt", "Fix spacing", "--dry-run", "--no-locate"],
                {"KINGDOMS_ROUTE_PROMPTS_FILE": str(flag), "KINGDOMS_PORT": str(self.port)},
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            plan = json.loads(r.stdout)
            self.assertEqual(plan["route"], "t3")
            self.assertTrue(plan["dryRun"])
            self.assertIn("Fix spacing", plan["stdin"])
            self.assertEqual(MockKingdomsHandler.requests, [])

    def test_dry_run_kingdoms_when_switch_on(self):
        with tempfile.TemporaryDirectory() as tmp:
            flag = pathlib.Path(tmp) / "route-prompts"
            flag.write_text("on\n")
            img = pathlib.Path(tmp) / "shot.png"
            img.write_bytes(TINY_PNG)
            r = self.run_qs(
                ["--send", "--image", str(img), "--prompt", "Check button", "--kingdom", "ahorita", "--dry-run", "--no-locate"],
                {"KINGDOMS_ROUTE_PROMPTS_FILE": str(flag), "KINGDOMS_PORT": str(self.port)},
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            plan = json.loads(r.stdout)
            self.assertEqual(plan["route"], "kingdoms")
            self.assertTrue(plan["dryRun"])
            self.assertEqual(plan["attachment"]["url"], f"http://127.0.0.1:{self.port}/attachments")
            self.assertEqual(plan["attachment"]["body"]["kingdom"], "ahorita")
            self.assertEqual(plan["chat"]["url"], f"http://127.0.0.1:{self.port}/chat/send")
            self.assertEqual(plan["chat"]["body"]["routing"], "auto")
            self.assertIn("Check button", plan["chat"]["body"]["text"])
            self.assertEqual(MockKingdomsHandler.requests, [])

    def test_live_send_uploads_attachment_and_posts_chat(self):
        with tempfile.TemporaryDirectory() as tmp:
            flag = pathlib.Path(tmp) / "route-prompts"
            flag.write_text("on\n")
            img = pathlib.Path(tmp) / "screen.png"
            img.write_bytes(TINY_PNG)
            r = self.run_qs(
                [
                    "--send", "--image", str(img), "--prompt", "Inspect this screen",
                    "--kingdom", "voks", "--thread", "chat_1111111111111111", "--client-id", "qs-test-1", "--no-locate",
                ],
                {
                    "KINGDOMS_ROUTE_PROMPTS_FILE": str(flag),
                    "KINGDOMS_URL": f"http://127.0.0.1:{self.port}",
                    "KINGDOMS_BEARER_TOKEN": "tok-test-secret-value-1234567890",
                },
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            out = json.loads(r.stdout)
            self.assertTrue(out["ok"])
            self.assertEqual(out["route"], "kingdoms")
            self.assertEqual(out["attachmentId"], "att_0123456789abcdef")
            self.assertEqual(out["threadId"], "chat_1111111111111111")
            self.assertEqual(len(MockKingdomsHandler.requests), 2)
            att_req, chat_req = MockKingdomsHandler.requests
            self.assertEqual(att_req["path"], "/attachments")
            self.assertEqual(att_req["body"]["kingdom"], "voks")
            self.assertEqual(att_req["body"]["mime"], "image/png")
            self.assertEqual(base64.b64decode(att_req["body"]["dataBase64"]), TINY_PNG)
            self.assertEqual(att_req["headers"].get("Authorization"), "Bearer tok-test-secret-value-1234567890")
            self.assertEqual(chat_req["path"], "/chat/send")
            self.assertEqual(chat_req["body"]["threadId"], "chat_1111111111111111")
            self.assertEqual(chat_req["body"]["attachmentIds"], ["att_0123456789abcdef"])
            self.assertEqual(chat_req["body"]["clientId"], "qs-test-1")

    def test_chat_failure_returns_nonzero_and_error(self):
        MockKingdomsHandler.fail_chat = True
        with tempfile.TemporaryDirectory() as tmp:
            flag = pathlib.Path(tmp) / "route-prompts"
            flag.write_text("on\n")
            img = pathlib.Path(tmp) / "screen.png"
            img.write_bytes(TINY_PNG)
            r = self.run_qs(
                ["--send", "--image", str(img), "--prompt", "Fail test", "--no-locate"],
                {"KINGDOMS_ROUTE_PROMPTS_FILE": str(flag), "KINGDOMS_URL": f"http://127.0.0.1:{self.port}"},
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("standby", r.stderr.lower())


if __name__ == "__main__":
    unittest.main()
