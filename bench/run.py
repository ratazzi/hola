"""Run fresh Hola processes and collect elapsed time and peak RSS per sample."""

import argparse
import json
import math
import os
import platform
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path


def positive(value: str) -> int:
    number = int(value)
    if number < 1:
        raise argparse.ArgumentTypeError("expected a positive integer")
    return number


def run(root: Path, command: list[str]) -> tuple[int, int, bytes]:
    env = dict(os.environ, HOME=str(root), XDG_STATE_HOME=str(root / "state"), TERM="dumb")
    with tempfile.TemporaryFile(dir=root) as log:
        start = time.perf_counter_ns()
        with subprocess.Popen(command, cwd=root, env=env, stdout=log, stderr=log) as child:
            _, status, usage = os.wait4(child.pid, 0)
            elapsed = time.perf_counter_ns() - start
            child.returncode = os.waitstatus_to_exitcode(status)
        log.seek(0)
        output = log.read()
    if child.returncode:
        raise SystemExit(
            f"{command} exited {child.returncode}\n{output[-2000:].decode(errors='replace')}"
        )
    rss = usage.ru_maxrss if sys.platform == "darwin" else usage.ru_maxrss * 1024
    return elapsed, rss, output


def measure(args: argparse.Namespace, root: Path, case: str, count: int) -> dict:
    fields = {
        "register": ("register", "resolve-empty"),
        "subscribe": ("register-subs", "resolve-subs"),
    }.get(case, (case,))
    cli = [str(args.hola), "provision", "--output", "plain", "case.rb"]
    script = root / "case.rb"
    if case == "help":
        cli = [str(args.hola), "--help"]
    elif case == "empty":
        script.write_text("")
    elif case == "noop":
        script.write_text(f"""{count}.times do |i|
  file "#{{ENV['HOME']}}/file-#{{i}}" do
    content "benchmark"
  end
end
""")
        run(root, cli)
    else:
        cli = [str(args.probe), case, str(count)]

    timings = {name: [] for name in fields}
    peaks = []
    for i in range(args.warmup + args.samples):
        elapsed, peak, output = run(root, cli)
        if case == "noop" and f" - 0 updated, {count} up to date, 0 skipped".encode() not in output:
            raise SystemExit(f"Unexpected no-op result: {output[-500:]!r}")
        values = list(map(int, output.split())) if cli[0] == str(args.probe) else [elapsed]
        if i >= args.warmup:
            for name, value in zip(fields, values, strict=True):
                timings[name].append(value)
            peaks.append(peak)
    return {
        name: {
            "samples_ns": samples,
            "median_ns": statistics.median(samples),
            "p95_ns": sorted(samples)[math.ceil(0.95 * len(samples)) - 1],
            "peak_rss_bytes": max(peaks),
        }
        for name, samples in timings.items()
    }


def main() -> None:
    parser = argparse.ArgumentParser(prog="zig build bench --")
    parser.add_argument("hola", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("probe", type=Path, help=argparse.SUPPRESS)
    for name in ("zig", "mode"):
        parser.add_argument(name, help=argparse.SUPPRESS)
    parser.add_argument("--sizes", nargs="+", type=positive)
    parser.add_argument("--samples", type=positive)
    parser.add_argument("--warmup", type=positive, default=1)
    parser.add_argument("--json", type=Path)
    parser.add_argument("--compare", type=Path)
    args = parser.parse_args()
    debug = args.mode == "debug"
    args.sizes = args.sizes or ([100] if debug else [100, 1000, 10000])
    args.samples = args.samples or (1 if debug else 5)
    args.hola = args.hola.resolve()
    args.probe = args.probe.resolve()
    commit = subprocess.check_output(
        ["git", "describe", "--always", "--abbrev=7", "--dirty", "--match", ""],
        cwd=Path(__file__).resolve().parent,
        text=True,
    ).strip()
    metadata = {
        "commit": commit,
        "zig": args.zig,
        "mode": args.mode,
        "platform": platform.platform(),
        "warmup": args.warmup,
        "samples": args.samples,
        "binary_bytes": args.hola.stat().st_size,
    }
    baseline = json.loads(args.compare.read_text()) if args.compare else None
    if baseline:
        for key in ("platform", "mode", "zig"):
            if baseline[key] != metadata[key]:
                parser.error(f"baseline {key} differs: {baseline[key]} vs {metadata[key]}")
    cases = [("help", 0), ("empty", 0), ("plain", 10000), ("live", 10000)]
    cases += [
        (case, size) for size in args.sizes for case in ("register", "subscribe", "delayed", "noop")
    ]
    results = {}
    print(
        f"{commit}  Zig {args.zig}  {args.mode}  {metadata['platform']}  {metadata['binary_bytes']} bytes"
    )
    print(f"{args.warmup} warmup, {args.samples} samples per case")
    print(
        f"{'case':<20} {'median ms':>11} {'p95 ms':>11} {'RSS MiB':>10} {'vs baseline' if baseline else ''}"
    )
    with tempfile.TemporaryDirectory(prefix="hola-bench-") as tmp:
        for case, count in cases:
            for name, result in measure(args, Path(tmp).resolve(), case, count).items():
                key = f"{name}/{count}" if count else name
                results[key] = result
                delta = ""
                if baseline and key in baseline["results"]:
                    previous = baseline["results"][key]["median_ns"]
                    if previous:
                        delta = f"{result['median_ns'] / previous - 1:+.1%}"
                print(
                    f"{key:<20} {result['median_ns'] / 1e6:11.3f} {result['p95_ns'] / 1e6:11.3f} "
                    f"{result['peak_rss_bytes'] / 2**20:10.2f} {delta}",
                    flush=True,
                )
    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps({**metadata, "results": results}, indent=2) + "\n")


if __name__ == "__main__":
    main()
