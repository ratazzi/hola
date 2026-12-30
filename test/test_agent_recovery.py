"""Exercise agent restarts against a local hub with a real provision script."""

import base64
import hashlib
import json
import os
import subprocess
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


class AgentRecovery(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.log = self.root / "agent.log"
        self.counter = self.root / "runs"
        self.posts = []
        self.polls = 0
        self.status = 204
        self.script = b"""execute "count" do
  command 'echo run >> "$HOME/runs"'
end
"""
        hub = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def reply(self, status, body=b""):
                self.send_response(status)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                if self.headers.get("Upgrade", "").lower() == "websocket":
                    self.upgrade()
                elif self.path == "/tasks":
                    hub.polls += 1
                    self.reply(200, json.dumps(hub.tasks).encode())
                elif self.path == "/script.rb":
                    self.reply(200, hub.script)
                else:
                    self.send_error(404)

            def upgrade(self):
                key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
                accept = base64.b64encode(hashlib.sha1(key.encode()).digest()).decode()
                self.protocol_version = "HTTP/1.1"
                self.send_response(101)
                self.send_header("Upgrade", "websocket")
                self.send_header("Connection", "Upgrade")
                self.send_header("Sec-WebSocket-Accept", accept)
                self.end_headers()
                for task in hub.tasks:
                    msg = json.dumps({"type": "task", "data": task}).encode()
                    self.wfile.write(b"\x81\x7e" + len(msg).to_bytes(2, "big") + msg)
                self.close_connection = True
                self.rfile.read(1)

            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                hub.posts.append((self.path, self.headers.get("Idempotency-Key"), body))
                if hub.status is not None:
                    self.reply(hub.status)

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        thread = threading.Thread(target=server.serve_forever, args=(0.05,))
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_port}"
        self.task = {
            "task_id": "../deploy",
            "url": self.url + "/script.rb",
            "callback": self.url + "/result",
            "secrets": {"key": "private-value"},
        }
        self.tasks = [self.task, self.task]
        self.env = dict(
            os.environ,
            HOME=str(self.root),
            XDG_STATE_HOME=str(self.root),
            XDG_CACHE_HOME=str(self.root),
            no_proxy="127.0.0.1",
        )

    def start(self, node="demo", mode="watch"):
        with self.log.open("ab") as log:
            self.proc = subprocess.Popen(
                [
                    os.environ["HOLA_BIN"],
                    "agent",
                    "--mode",
                    mode,
                    "-i",
                    "1",
                    "-n",
                    node,
                    self.url + "/tasks",
                ],
                env=self.env,
                stdout=log,
                stderr=log,
            )
        self.addCleanup(self.stop)

    def stop(self):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait(timeout=5)

    def wait(self, condition):
        deadline = time.monotonic() + 15
        while not condition():
            if self.proc.poll() is not None or time.monotonic() > deadline:
                self.fail(self.log.read_text())
            time.sleep(0.05)

    def test_replay_after_failure_and_redelivery(self):
        self.status = 429
        self.start()
        self.wait(lambda: self.polls >= 2 and self.posts)
        self.stop()
        (pending,) = self.root.glob("hola/agent/*/pending/*")
        self.assertEqual(pending.stat().st_mode & 0o777, 0o600)
        self.assertNotIn(b"private-value", pending.read_bytes())
        self.assertEqual(json.loads(self.posts[0][2])["result"]["status"], "ok")
        self.assertRegex(self.posts[0][1], "^[0-9a-f]{64}$")
        self.status = 204
        self.tasks = []
        self.start()
        self.wait(lambda: not pending.exists())
        self.stop()
        self.assertEqual(self.posts, [self.posts[0]] * 2)
        self.tasks = [self.task]
        polls = self.polls
        self.start()
        self.wait(lambda: self.polls >= polls + 2)
        self.assertEqual(self.counter.read_text(), "run\n")
        self.assertEqual(len(self.posts), 2)

    def test_resident_task_runs_each_poll(self):
        self.tasks = [
            {"id": "file:deploy", "url": self.task["url"], "callback": self.task["callback"]}
        ]
        self.start()
        self.wait(lambda: self.polls >= 3)
        self.assertGreaterEqual(len(self.posts), 2)
        self.assertTrue(all(key is None for _, key, _ in self.posts))
        self.assertGreaterEqual(self.counter.read_text().count("run\n"), 2)

    def test_expired_callback_is_archived(self):
        self.status = 401
        self.start()
        self.wait(lambda: self.polls >= 2)
        self.stop()
        (failed,) = self.root.glob("hola/agent/*/failed/*")
        self.assertEqual(json.loads(failed.read_text())["body"].encode(), self.posts[0][2])
        self.assertIn("401", self.log.read_text())
        self.start()
        self.wait(lambda: self.polls >= 4)
        self.assertEqual(len(self.posts), 1)
        self.assertEqual(self.counter.read_text(), "run\n")

    def test_no_home(self):
        del self.env["HOME"], self.env["XDG_STATE_HOME"]
        self.script = self.script.replace(b"$HOME", os.fsencode(self.root))
        self.tasks = [
            self.task,
            {
                "id": "file:deploy",
                "url": self.task["url"],
                "callback": self.task["callback"],
            },
        ]
        self.start()
        self.wait(lambda: self.posts)
        self.assertIsNone(self.posts[0][1])
        self.assertIn("XDG_STATE_HOME", self.log.read_text())
        self.assertEqual(self.counter.read_text(), "run\n")

    def test_startup_errors(self):
        self.tasks = []
        self.start()
        self.wait(lambda: self.polls)
        for message in ("already running", "writable"):
            with self.subTest(message=message):
                result = subprocess.run(
                    self.proc.args,
                    check=False,
                    env=self.env,
                    capture_output=True,
                    text=True,
                    timeout=5,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertNotIn(".zig:", result.stderr)
            self.env["XDG_STATE_HOME"] = str(self.log)

    def test_lost_acknowledgement(self):
        self.status = None
        self.start()
        self.wait(lambda: self.posts)
        self.stop()
        attempts = len(self.posts)
        self.status = 200
        self.start()
        self.wait(
            lambda: (
                len(self.posts) > attempts and not list(self.root.glob("hola/agent/*/pending/*"))
            )
        )
        self.assertEqual(len(set(self.posts)), 1)
        self.assertEqual(self.counter.read_text(), "run\n")

    def test_websocket_duplicates(self):
        self.tasks.append({**self.task, "task_id": "next"})
        self.start(mode="ws")
        self.wait(lambda: len(self.posts) >= 2)
        self.assertEqual([json.loads(p[2])["task_id"] for p in self.posts], ["../deploy", "next"])
        self.assertEqual(self.counter.read_text(), "run\nrun\n")

    def test_unknown_outcome(self):
        self.script += b"""ruby_block 'unfinished' do
  block { loop {} }
end
"""
        self.start()
        self.wait(self.counter.exists)
        self.stop()
        self.start()
        self.wait(lambda: "outcome unknown" in self.log.read_text())
        self.assertEqual(self.counter.read_text(), "run\n")
        self.assertFalse(self.posts)

    def test_failed_task_and_node_isolation(self):
        self.script += b"raise 'boom'\n"
        for i, node in enumerate(("one", "two"), 1):
            self.start(node)
            self.wait(lambda i=i: len(self.posts) >= i and self.polls >= 2 * i)
            self.stop()
        self.assertEqual(len(self.posts), 2)
        self.assertNotEqual(self.posts[0][1], self.posts[1][1])
        for _, _, body in self.posts:
            self.assertEqual(json.loads(body)["result"]["status"], "error")


if __name__ == "__main__":
    unittest.main()
