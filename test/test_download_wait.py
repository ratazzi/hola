"""Exercise parallel remote_file downloads against a loopback HTTP server."""

import os
import subprocess
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

CHUNK = b"x" * 32768


class Handler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        if self.path == "/missing":
            self.send_error(404)
            return
        chunks = 42 if self.path == "/slow" else 1
        self.send_response(200)
        self.send_header("Content-Length", str(chunks * len(CHUNK)))
        self.end_headers()
        for _ in range(chunks):
            time.sleep(1 if chunks > 1 else 0.05)
            self.wfile.write(CHUNK)


class DownloadWait(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(self.server.server_close)
        thread = threading.Thread(target=self.server.serve_forever, args=(0.05,))
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(self.server.shutdown)

    def provision(self, paths: list[str], status: int = 0, *, prelude: str = "") -> str:
        script = self.root / "download.rb"
        script.write_text(
            prelude
            + "".join(
                f"""remote_file "#{{ENV['HOME']}}/file-{i}" do
  source "http://127.0.0.1:{self.server.server_port}/{path}"
  use_etag false
  use_last_modified false
end
"""
                for i, path in enumerate(paths)
            )
        )
        result = subprocess.run(
            [Path(os.environ["HOLA_BIN"]).resolve(), "provision", "--output", "plain", script],
            cwd=self.root,
            env=dict(
                os.environ,
                HOME=str(self.root),
                XDG_CACHE_HOME=str(self.root),
                XDG_STATE_HOME=str(self.root),
                NO_PROXY="127.0.0.1",
                no_proxy="127.0.0.1",
            ),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=65,
            check=False,
        )
        self.assertEqual(result.returncode, status, result.stdout)
        return result.stdout

    def test_more_downloads_than_workers(self) -> None:
        self.provision(["ok"] * 7)
        for i in range(7):
            self.assertEqual((self.root / f"file-{i}").read_bytes(), CHUNK)

    def test_http_failure(self) -> None:
        output = self.provision(["missing"], status=1)
        self.assertIn("Download failed for remote_file[", output)
        self.assertIn("404", output)

    @unittest.skipUnless(os.getenv("HOLA_SLOW_TESTS"), "42-second transfer")
    def test_long_transfer(self) -> None:
        self.provision(["slow"])
        self.assertEqual((self.root / "file-0").read_bytes(), CHUNK * 42)

    @unittest.skipUnless(os.getenv("HOLA_SLOW_TESTS"), "42-second queue wait")
    def test_immediate_notification_waits_for_busy_workers(self) -> None:
        output = self.provision(
            ["slow"] * 5 + ["ok"],
            prelude="""execute 'request last file first' do
  command 'true'
  notifies :create, "remote_file[#{ENV['HOME']}/file-5]", :immediately
end
""",
        )
        self.assertLess(
            output.index("/file-5] action create"), output.index("/file-0] action create")
        )
        for i in range(5):
            self.assertEqual((self.root / f"file-{i}").read_bytes(), CHUNK * 42)
        self.assertEqual((self.root / "file-5").read_bytes(), CHUNK)


if __name__ == "__main__":
    unittest.main()
