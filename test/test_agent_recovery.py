"""Exercise agent restarts against a local hub with a real provision script."""

import base64
import hashlib
import json
import os
import queue
import shutil
import ssl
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
        self.requests = []
        self.connections = queue.Queue()
        self.protocol = "2"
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
                hub.requests.append((self.path, self.headers.get("Authorization")))
                if self.headers.get("Upgrade", "").lower() == "websocket":
                    self.upgrade()
                elif self.path == "/tasks":
                    hub.polls += 1
                    self.reply(200, json.dumps(hub.tasks).encode())
                elif self.path.split("?")[0] == "/script.rb":
                    self.reply(200, hub.script)
                elif self.path == "/bag":
                    self.reply(200, b'{"name": "from-bag"}')
                elif self.path == "/moved.rb":
                    self.send_response(302)
                    self.send_header("Location", "/script.rb")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                elif self.path.split("?")[0] == "/asset":
                    self.reply(200, b"contents")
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
                if hub.protocol:
                    self.send_header("X-Hola-Protocol", hub.protocol)
                self.end_headers()
                self.close_connection = True
                frames = queue.Queue()
                hub.connections.put((self, frames))
                try:
                    while header := self.rfile.read(2):
                        if len(header) != 2 or header[0] == 0x88:
                            return
                        size = header[1] & 127
                        if size in (126, 127):
                            size = int.from_bytes(self.rfile.read(2 if size == 126 else 8), "big")
                        mask = self.rfile.read(4)
                        data = self.rfile.read(size)
                        if len(data) != size:
                            return
                        text = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
                        if text == b"ping":
                            self.wfile.write(b"\x81\x04pong")
                        else:
                            frames.put(json.loads(text))
                except ConnectionError:
                    pass

            def send(self, message):
                msg = json.dumps(message).encode()
                length = (
                    bytes([len(msg)]) if len(msg) < 126 else b"\x7e" + len(msg).to_bytes(2, "big")
                )
                self.wfile.write(b"\x81" + length + msg)

            def do_POST(self):
                hub.requests.append((self.path, self.headers.get("Authorization")))
                body = self.rfile.read(int(self.headers["Content-Length"]))
                hub.posts.append((self.path, body))
                if hub.status is not None:
                    self.reply(hub.status)

        server = self.serve(Handler)
        self.handler = Handler
        self.url = f"http://127.0.0.1:{server.server_port}"
        self.task = {
            "id": "file:deploy",
            "url": self.url + "/script.rb",
            "callback": self.url + "/result",
            "secrets": {"key": "private-value"},
        }
        self.tasks = [self.task]
        self.env = dict(
            os.environ,
            HOME=str(self.root),
            XDG_STATE_HOME=str(self.root),
            XDG_CACHE_HOME=str(self.root),
            no_proxy="127.0.0.1",
        )

    def serve(self, handler, tls=None):
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        if tls:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
        self.addCleanup(server.server_close)
        thread = threading.Thread(target=server.serve_forever, args=(0.05,))
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        return server

    def start(self, node="demo", mode="watch", path="/tasks", args=(), basic=False):
        url = self.url.replace("://", "://agent:demo%21@") if basic else self.url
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
                    *args,
                    url + path,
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

    def test_watch_runs_every_poll(self):
        # Watch keeps no state: it needs no home directory, and a rejected
        # callback neither stops nor repeats a run.
        del self.env["HOME"], self.env["XDG_STATE_HOME"]
        self.script = self.script.replace(b"$HOME", os.fsencode(self.root))
        self.task["task_id"] = "ignored"
        self.status = 401
        self.start()
        self.wait(lambda: self.polls >= 3)
        self.stop()
        runs = self.counter.read_text().count("run\n")
        self.assertGreaterEqual(runs, 2)
        self.assertIn(len(self.posts), (runs - 1, runs))
        body = json.loads(self.posts[0][1])
        self.assertEqual(body["result"]["status"], "ok")
        self.assertNotIn("private-value", self.posts[0][1].decode())
        self.assertFalse(list(self.root.glob("**/pending")))

    def test_watch_failure(self):
        self.script += b"raise 'boom'\n"
        self.start()
        self.wait(lambda: self.posts)
        self.assertEqual(json.loads(self.posts[0][1])["result"]["status"], "error")

    def test_startup_errors(self):
        self.start(mode="ws")
        self.wait(lambda: not self.connections.empty())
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

    def test_static_ruby_needs_no_hub(self):
        self.start(path="/script.rb")
        self.wait(lambda: self.counter.exists() and self.counter.read_text().count("run\n") >= 2)
        self.stop()
        self.assertEqual(self.requests, [("/script.rb", None)] * 2)
        self.assertFalse(self.posts)

    def test_watch_ruby(self):
        self.start(path="/script.rb?ref=main", basic=True, args=("--callback", "result"))
        self.wait(lambda: len(self.posts) >= 2)
        self.stop()
        self.assertEqual(self.counter.read_text(), "run\nrun\n")
        self.assertEqual([p for p, _ in self.requests], ["/script.rb?ref=main", "/result"] * 2)
        self.assert_basic()

    def assert_basic(self):
        auth = "Basic " + base64.b64encode(b"agent:demo!").decode()
        self.assertEqual({value for _, value in self.requests}, {auth})
        self.assertNotIn("demo%21", self.log.read_text())

    def test_watch_cross_origin(self):
        other = self.serve(self.handler)
        url = f"http://127.0.0.1:{other.server_port}"
        self.task.update(url=url + "/script.rb", callback=url + "/result")
        self.start(basic=True)
        self.wait(lambda: self.posts)
        self.assertIsNotNone(self.requests[0][1])
        self.assertEqual(self.requests[1:3], [("/script.rb", None), ("/result", None)])

    @unittest.skipUnless(shutil.which("openssl"), "needs OpenSSL for temporary test certificates")
    def test_mutual_tls(self):
        for name in ("client", "server"):
            subprocess.run(
                [
                    "openssl",
                    "req",
                    "-x509",
                    "-newkey",
                    "rsa:2048",
                    "-nodes",
                    "-days",
                    "1",
                    "-keyout",
                    f"{name}.key",
                    "-out",
                    f"{name}.pem",
                    "-subj",
                    f"/CN={name}",
                    "-addext",
                    "subjectAltName=IP:127.0.0.1",
                ],
                cwd=self.root,
                check=True,
                capture_output=True,
            )
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(self.root / "server.pem", self.root / "server.key")
        tls.load_verify_locations(self.root / "client.pem")
        tls.verify_mode = ssl.CERT_REQUIRED
        server = self.serve(self.handler, tls)
        self.url = f"https://127.0.0.1:{server.server_port}"
        self.env["SSL_CERT_FILE"] = str(self.root / "server.pem")
        args = ["--client-cert", self.root / "client.pem", "--client-key", self.root / "client.key"]
        self.task.update(url="/script.rb", callback="/result")
        self.start(args=args)
        self.wait(lambda: self.posts)
        self.stop()
        self.assertEqual(json.loads(self.posts[0][1])["result"]["status"], "ok")
        self.start(mode="ws", args=args)
        self.wait(lambda: not self.connections.empty())
        ws, frames = self.connections.get_nowait()
        self.assertEqual(frames.get(timeout=5)["type"], "hello")
        ws.send({"type": "run", "id": "tls", "script": "/script.rb"})
        self.assertTrue(frames.get(timeout=5)["ok"])
        self.assertEqual(self.counter.read_text(), "run\nrun\n")
        self.stop()

        # The CLI shares the same download path and certificate rules.
        self.script = b"""file "#{ENV['HOME']}/bag" do
  content data_bag('name')
end
"""
        result = self.provision(*args, "--data-bag-url", self.url + "/bag", self.url + "/script.rb")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "bag").read_text(), "from-bag")
        # Another origin gets no TLS settings from the script, so the handshake
        # with this private CA server that requires a client certificate fails.
        other = f"https://127.0.0.1:{self.serve(self.handler, tls).server_port}/bag"
        requests = len(self.requests)
        for option in ("--data-bag-url", "--secrets-bag-url"):
            result = self.provision(*args, option, other, self.url + "/script.rb")
            self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(self.requests), requests)
        # A local script has no origin: the certificate is for the bag itself.
        local = self.root / "local.rb"
        local.write_bytes(self.script)
        (self.root / "bag").unlink()
        result = self.provision(*args, "--data-bag-url", other, local)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "bag").read_text(), "from-bag")
        requests = len(self.requests)
        result = self.provision(*args, self.url + "/moved.rb")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("redirects are not followed with a client certificate", result.stderr)
        self.assertEqual(len(self.requests), requests + 1)
        self.assertNotEqual(self.provision(self.url + "/script.rb").returncode, 0)
        self.script = b"""remote_file "#{ENV['HOME']}/mtls-asset" do
  source "/asset"
end
"""
        result = self.provision(*args, self.url + "/script.rb")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "mtls-asset").read_bytes(), b"contents")

    def provision(self, *args):
        return subprocess.run(
            [os.environ["HOLA_BIN"], "provision", "-o", "plain", *args],
            check=False,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=20,
        )

    def test_provision_download(self):
        result = self.provision(self.url + "/moved.rb")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.counter.read_text(), "run\n")
        result = self.provision(self.url.replace("://", "://user:hunter2@") + "/missing.rb")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("download returned HTTP 404", result.stderr)
        self.assertNotIn("hunter2", result.stderr)

    def test_provision_reuses_credentials(self):
        other = f"http://127.0.0.1:{self.serve(self.handler).server_port}"
        self.script = f"""remote_file "#{{ENV['HOME']}}/direct" do
  source "/asset?direct"
end
remote_file "#{{ENV['HOME']}}/queued" do
  source "{self.url}/asset?queued"
  use_etag false
  use_last_modified false
end
remote_file "#{{ENV['HOME']}}/cross" do
  source "{other}/asset?cross"
end
""".encode()
        base = self.url.replace("://", "://agent:demo%21@")
        bags = ("--data-bag-url", self.url + "/bag", "--secrets-bag-url", other + "/bag")
        result = self.provision(*bags, base + "/script.rb")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("demo%21", result.stderr)
        auth = "Basic " + base64.b64encode(b"agent:demo!").decode()
        self.assertCountEqual(
            self.requests,
            [
                ("/bag", auth),
                ("/bag", None),
                ("/script.rb", auth),
                ("/asset?direct", auth),
                ("/asset?queued", auth),
                ("/asset?cross", None),
            ],
        )

    def test_invalid_utf8_output(self):
        self.script = b"""execute 'good' do
  command "printf 'a\\\\377b'"
end
execute 'bad' do
  command "printf 'c\\\\377d'; printf 'e\\\\377f' >&2; exit 1"
end
"""
        ws, frames = self.connect()
        frames.get(timeout=5)
        ws.send({"type": "run", "id": "bytes", "script": "/script.rb"})
        done = frames.get(timeout=5)
        good, bad = done["resources"]
        self.assertEqual(good["output"], "a\ufffdb")
        self.assertEqual(bad["output"], "c\ufffdd\ne\ufffdf")
        self.assertIn("e\ufffdf", done["error_detail"])
        self.assertIn("e\ufffdf", bad["error_message"])
        self.stop()
        self.start()  # Watch reports through the HTTP callback instead.
        self.wait(lambda: self.posts)
        result = json.loads(self.posts[0][1])["result"]
        self.assertIn("e\ufffdf", result["error_message"])
        self.assertEqual(result["resources"][0]["output"], "a\ufffdb")

    def test_watch_files(self):
        self.task.update(url="script.rb", callback="/result")
        for i, etag in enumerate(("false", "true")):
            self.script += f'''remote_file "#{{ENV['HOME']}}/asset{i}" do
  source "{self.url if i else ""}/asset"
  use_etag {etag}
  use_last_modified false
end
'''.encode()
        self.start(basic=True)
        self.wait(lambda: self.posts)
        self.assert_basic()
        for i in range(2):
            self.assertEqual((self.root / f"asset{i}").read_bytes(), b"contents")

    def test_remote_file_auth_precedence(self):
        def basic(value):
            return "Basic " + base64.b64encode(value.encode()).decode()

        other = f"http://127.0.0.1:{self.serve(self.handler).server_port}"
        own = "remote_user 'me'\n  remote_password 'p@:ss'"
        header = "headers 'Authorization' => 'Bearer own'"
        embedded = self.url.replace("://", "://url:own@")
        cases = {
            "default": ("", "", basic("agent:demo!")),
            "header": ("", header, "Bearer own"),
            "both": ("", f"{own}\n  {header}", "Bearer own"),
            "user": ("", own, basic("me:p@:ss")),
            "url": (embedded, "", basic("url:own")),
            "cross": (other, "", None),
            "cross-user": (other, own, basic("me:p@:ss")),
        }
        self.script = b""
        for etag in ("true", "false"):  # direct and queued downloads
            for name, (base, extra, _) in cases.items():
                self.script += f"""remote_file "#{{ENV['HOME']}}/{name}-{etag}" do
  source "{base}/asset?{name}-{etag}"
  use_etag {etag}
  use_last_modified false
  {extra}
end
""".encode()
        self.start(basic=True)
        self.wait(lambda: self.posts)
        self.stop()
        self.assertEqual(json.loads(self.posts[0][1])["result"]["status"], "ok")
        sent = {path.split("?")[1]: auth for path, auth in self.requests if "?" in path}
        self.assertEqual(
            sent, {f"{n}-{e}": case[2] for e in ("true", "false") for n, case in cases.items()}
        )

    def connect(self):
        self.start(mode="ws", basic=True)
        self.wait(lambda: not self.connections.empty())
        handler, frames = self.connections.get_nowait()
        self.assertEqual(handler.headers["X-Hola-Protocol"], "2")
        return handler, frames

    def test_websocket_duplicates(self):
        ws, frames = self.connect()
        self.assertEqual(frames.get(timeout=5), {"type": "hello", "running": None})
        ws.send({"type": "task", "data": self.task})
        run = {"type": "run", "script": "/script.rb", "id": "deploy:1", "callback": "/result"}
        ws.send(run)
        done = frames.get(timeout=5)
        self.assertEqual(done["type"], "done")
        self.assertTrue(done["ok"], done)
        self.assertEqual(done["summary"]["updated"], 1)
        self.stop()
        (pending,) = self.root.glob("hola/agent/*/pending/*")
        self.assertEqual(pending.stat().st_mode & 0o777, 0o600)
        ws, frames = self.connect()
        self.assertEqual(frames.get(timeout=5), done)
        self.assertEqual(frames.get(timeout=5)["type"], "hello")
        ws.send({"type": "ack", "id": run["id"]})
        ws.send(run)
        self.assertEqual(frames.get(timeout=5), done)
        ws.send({"type": "ack", "id": run["id"]})
        self.wait(lambda: not list(self.root.glob("hola/agent/*/pending/*")))
        self.stop()
        ws, frames = self.connect()
        self.assertEqual(frames.get(timeout=5)["type"], "hello")
        ws.send(run)
        summary = frames.get(timeout=5)
        self.assertTrue(summary["truncated"])
        self.assertEqual(summary["summary"], done["summary"])
        self.assertNotIn("resources", summary)
        ws.send({"type": "ack", "id": run["id"]})
        ws.send({**run, "id": "invalid", "deadline": "2099-02-29T00:00:00Z"})
        self.assertEqual(frames.get(timeout=5)["error"], "InvalidDeadline")
        ws.send({**run, "id": "expired", "deadline": "2000-01-01T00:00:00Z"})
        self.assertEqual(frames.get(timeout=5)["error"], "TaskExpired")
        self.assertEqual(self.counter.read_text(), "run\n")
        self.assertFalse(self.posts)
        self.assert_basic()

    def test_websocket_v1_hub(self):
        self.protocol = None
        del self.task["callback"]
        self.start(mode="sse", args=("--callback", "/result"))
        self.wait(lambda: not self.connections.empty())
        ws, frames = self.connections.get_nowait()
        ws.send({"type": "snapshot-task", "data": {**self.task, "id": "file:deploy"}})
        ws.send({"type": "task", "data": {**self.task, "expires_at": None}})
        self.wait(lambda: len(self.posts) >= 2)
        self.assertEqual(self.counter.read_text(), "run\nrun\n")
        self.assertEqual({path for path, _ in self.posts}, {"/result"})
        self.assertEqual(json.loads(self.posts[0][1])["result"]["status"], "ok")
        self.assertTrue(frames.empty())

        # Once the hub speaks v2, a reconnect switches without restarting the agent.
        self.protocol = "2"
        ws.wfile.write(b"\x88\x00")
        self.wait(lambda: not self.connections.empty())
        ws, frames = self.connections.get_nowait()
        self.assertEqual(frames.get(timeout=5), {"type": "hello", "running": None})
        ws.send({"type": "run", "id": "upgraded", "script": "/script.rb"})
        self.assertTrue(frames.get(timeout=5)["ok"])
        self.assertEqual(len(self.posts), 2)

    def test_websocket_without_home(self):
        del self.env["HOME"], self.env["XDG_STATE_HOME"]
        self.script = self.script.replace(b"$HOME", os.fsencode(self.root))
        self.protocol = None
        self.start(mode="ws")
        self.wait(lambda: not self.connections.empty())
        ws, _ = self.connections.get_nowait()
        self.assertIsNone(ws.headers["X-Hola-Protocol"])
        ws.send({"type": "task", "data": self.task})
        self.wait(lambda: self.posts)
        self.assertEqual(self.counter.read_text(), "run\n")

    def test_failure_details(self):
        self.script += b"""execute 'bad' do
  command 'echo out; echo err >&2; exit 3'
end
"""
        ws, frames = self.connect()
        frames.get(timeout=5)
        ws.wfile.write(b"\x81\x03{x}")
        ws.send({"type": "run", "id": "bad", "script": "/script.rb"})
        done = frames.get(timeout=5)
        self.assertFalse(done["ok"])
        self.assertEqual(done["error"], "CommandFailed")
        self.assertEqual((done["summary"]["updated"], done["summary"]["failed"]), (1, 1))
        self.assertEqual([r["name"] for r in done["resources"]], ["count", "bad"])
        bad = done["resources"][1]
        self.assertEqual((bad["action"], bad["output"]), ("run", "out\nerr"))
        self.assertIn("ignoring invalid WebSocket message", self.log.read_text())

    def test_task_log(self):
        ws, frames = self.connect()
        frames.get(timeout=5)
        ws.send({"type": "run", "id": "good", "script": "/script.rb", "phase": ""})
        self.assertEqual(frames.get(timeout=5)["error"], "InvalidPhase")
        ws.send({"type": "run", "id": "good:2", "action": "deploy", "script": "/script.rb"})
        self.assertTrue(frames.get(timeout=5)["ok"])
        missing = self.url.replace("://", "://user:hunter2@") + "/missing.rb"
        ws.send({"type": "run", "id": "gone", "script": missing})
        done = frames.get(timeout=5)
        self.assertEqual(done["error"], "DownloadFailed")
        ws.send({"type": "run", "id": "relative", "script": missing.removeprefix("http:")})
        self.assertEqual(frames.get(timeout=5)["error"], "DownloadFailed")
        self.assertEqual(done["error_detail"], "download returned HTTP 404")
        ws.send({"type": "run", "id": "refused", "script": "http://user:hunter2@127.0.0.1:1/x.rb"})
        done = frames.get(timeout=30)
        self.assertIn("download failed", done["error_detail"])
        self.assertNotIn("hunter2", json.dumps(done))
        log = self.log.read_text()
        self.assertIn("task=good:2 action=deploy phase=all running /script.rb", log)
        self.assertIn("task=good:2 ok: 1 updated", log)
        self.assertIn("task=gone failed: DownloadFailed: download returned HTTP 404", log)
        self.assertIn("/missing.rb", log)
        self.assertNotIn("hunter2", log)

    def test_largest_result_replays(self):
        self.connect()[1].get(timeout=5)
        self.stop()
        (pending,) = self.root.glob("hola/agent/*/pending")
        frame = json.dumps({"type": "done", "id": "x", "pad": ""}).encode()
        frame = frame.replace(b'""', b'"' + b"x" * (512 * 1024 - len(frame)) + b'"')
        key = hashlib.sha256(pending.parent.name.encode() + b"\0x").hexdigest()
        (pending / key).write_bytes(frame)
        ws, frames = self.connect()
        self.assertEqual(frames.get(timeout=5)["id"], "x")
        self.assertEqual(frames.get(timeout=5)["type"], "hello")
        ws.send({"type": "ack", "id": "x"})
        self.wait(lambda: not (pending / key).exists())

    def test_invalid_mode_fails(self):
        result = subprocess.run(
            [os.environ["HOLA_BIN"], "agent", "--mode", "nope", "ws://127.0.0.1:1/"],
            check=False,
            env=self.env,
            capture_output=True,
            timeout=5,
        )
        self.assertNotEqual(result.returncode, 0)

    def test_websocket_interruption(self):
        self.script += b"""ruby_block 'unfinished' do
  block { loop {} }
end
"""
        ws, frames = self.connect()
        self.assertEqual(frames.get(timeout=5)["type"], "hello")
        run = {"type": "run", "script": "script.rb", "id": "interrupted"}
        ws.send(run)
        self.wait(self.counter.exists)
        self.stop()
        ws, frames = self.connect()
        unknown = frames.get(timeout=5)
        self.assertEqual(unknown["error"], "OutcomeUnknown")
        self.assertFalse(unknown["ok"])
        self.assertEqual(frames.get(timeout=5)["type"], "hello")
        ws.send(run)
        self.assertEqual(frames.get(timeout=5), unknown)
        self.assertEqual(self.counter.read_text(), "run\n")


if __name__ == "__main__":
    unittest.main()
