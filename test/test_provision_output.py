"""Exercise the built Hola CLI with redirected output and a pseudo-terminal."""

import errno
import os
import re
import select
import subprocess
import tempfile
import termios
import unittest
from pathlib import Path

FIXTURES = Path(__file__).resolve().parent / "output_failures"
HOLA = Path(os.environ["HOLA_BIN"]).resolve()


class ProvisionOutput(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.env = dict(
            os.environ,
            TERM="xterm-256color",
            HOLA_TEST_ROOT=str(self.root),
            XDG_STATE_HOME=str(self.root / "state"),
        )

    def capture(self, *args: str, status: int = 0) -> str:
        result = subprocess.run(
            [HOLA, *args],
            check=False,
            cwd=FIXTURES,
            env=self.env,
            timeout=20,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        output = result.stdout.decode()
        self.assertEqual(result.returncode, status, output)
        self.assertNotRegex(output, r"[\x1b\r]|Elapsed:")
        return output

    def test_handled_failures(self) -> None:
        for command, target, scope, code in [
            ("run", "diagnostics", "build_bundle", 23),
            ("provision", "provision.rb", "release_bundle", 17),
        ]:
            for mode in ("plain", "pretty"):
                with self.subTest(command=command, mode=mode):
                    self.env["HOLA_TEST_ROOT"] = str(self.root / mode / command)
                    output = self.capture(command, "--output", mode, target)
                    self.assertIn("[stdout] compile started", output)
                    self.assertIn("[stderr] main.c:42:7: error: expected semicolon", output)
                    self.assertIn("command exited with status 7", output)
                    self.assertIn("command timed out after 1s", output)
                    self.assertIn("Error: Ruby block failed", output)
                    self.assertIn(f"{scope}[demo application] action create", output)
                    self.assertIn(f"command exited with status {code}", output)
                    if command == "run":
                        self.assertIn("rescued by task:", output)
                    self.assertIn(
                        "execute[guarded command] action run (skipped due to only_if)", output
                    )
                    self.assertRegex(output, r"1 skipped, [1-9]\d* handled failures\s*$")

    def test_redirected_fatal_diagnostics(self) -> None:
        for command, target, scope in [
            ("run", "abort", "build_bundle"),
            ("provision", "provision_abort.rb", "release_bundle"),
        ]:
            with self.subTest(command=command):
                logs = []
                for mode in ("plain", "pretty"):
                    output = self.capture(command, "--output", mode, target, status=1)
                    self.assertIn(f"{scope}[fatal demo application] action create", output)
                    self.assertIn("execute[fatal nested packaging step] action run", output)
                    self.assertIn("command exited with status 29", output)
                    self.assertRegex(output, r"stderr:\n +package input is missing")
                    self.assertIn("0 skipped, 1 failed", output)
                    logs.append(re.sub(r"failed in \d+\.\d+s", "failed", output))
                self.assertEqual(*logs)

    def test_removed_modes(self) -> None:
        for command, target in [("run", "abort"), ("provision", "provision_abort.rb")]:
            for mode in ("normal", "compact"):
                with self.subTest(command=command, mode=mode):
                    output = self.capture(command, "--output", mode, target, status=1)
                    self.assertIn(f"Invalid output mode: {mode}", output)
                    self.assertIn("Valid modes: pretty, plain", output)

    def test_repeat_provision(self) -> None:
        script = self.root / "repeat.rb"
        script.write_text("""
root = ENV["HOLA_TEST_ROOT"] + "/config"
directory root
file "#{root}/target" do
  content "hello"
end
link "#{root}/alias" do
  to "#{root}/target"
end
""")
        link = self.root / "config/alias"
        for summary in ("3 updated, 0 up to date", "0 updated, 3 up to date"):
            output = self.capture("provision", str(script))
            self.assertIn(f" - {summary}, 0 skipped", output)
            self.assertEqual(link.readlink(), self.root / "config/target")
            self.assertEqual(link.read_text(), "hello")

    def test_terminal_failure(self) -> None:
        for mode in ("pretty", "plain"):
            with self.subTest(mode=mode):
                output = self.terminal(mode, FIXTURES / "provision_abort.rb")
                self.assertEqual(output.count("release_bundle[fatal demo application]"), 1)
                self.assertEqual(output.count("[stderr] package input is missing"), 1)
                self.assertEqual(output.count("Provisioning failed"), 1)
                if mode == "pretty":
                    self.assertIn("Elapsed:", output)
                    self.assertIn(
                        "\x1b[J", output.rsplit("Elapsed:", 1)[1].split("Provisioning failed")[0]
                    )
                else:
                    self.assertNotIn("Elapsed:", output)
                    self.assertNotIn("\x1b[J", output)

    def test_resize_during_stream(self) -> None:
        script = self.root / "resize.rb"
        script.write_text(r"""
execute "emit more lines than the terminal can display" do
  live_stream true
  timeout 5
  command '
    echo before-resize
    while [ ! -f "$HOLA_TEST_ROOT/resized" ]; do sleep 0.05; done
    i=0
    while [ $i -lt 40 ]; do
      echo history-$i
      i=$((i+1))
    done
  '
end
""")
        output = self.terminal("pretty", script, resize=True, status=0)
        self.assertEqual(output.count("[stdout] before-resize"), 1)
        self.assertEqual(
            re.findall(r"\[stdout\] history-(\d+)", output), [str(i) for i in range(40)]
        )
        self.assertIn("Provisioning complete", output)

    def terminal(self, mode: str, script: Path, *, resize: bool = False, status: int = 1) -> str:
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        termios.tcsetwinsize(slave, (24, 100))
        output = bytearray()
        with (
            os.fdopen(slave, "wb") as tty,
            subprocess.Popen(
                [HOLA, "provision", "--output", mode, script],
                cwd=FIXTURES,
                env=self.env,
                stdout=tty,
                stderr=tty,
            ) as proc,
        ):
            tty.close()
            try:
                while select.select([master], [], [], 10)[0]:
                    try:
                        chunk = os.read(master, 4096)
                    except OSError as error:
                        if error.errno == errno.EIO:  # Linux PTY EOF
                            break
                        raise
                    if not chunk:
                        break
                    output.extend(chunk)
                    if resize and b"[stdout] before-resize" in output:
                        termios.tcsetwinsize(master, (8, 32))
                        (self.root / "resized").touch()
                        resize = False
                self.assertEqual(proc.wait(timeout=2), status, output)
            finally:
                if proc.poll() is None:
                    proc.kill()
        return output.decode()


if __name__ == "__main__":
    unittest.main()
