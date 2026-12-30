# Hola benchmarks

Run from the repository root on macOS or Linux with Zig and Python 3.10+.
Use the same machine and build flags for both runs.

```sh
zig build bench -Doptimize=ReleaseFast -- --samples 20 --json zig-out/before.json
# Repeat after changing the code.
zig build bench -Doptimize=ReleaseFast -- --samples 20 --compare zig-out/before.json --json zig-out/after.json
```

For a quick check, `zig build bench` uses the debug build with 100 resources
and one measured sample. Release builds default to 100, 1,000 and 10,000
resources with five samples. Override these defaults with `--sizes` and `--samples`.
The runner starts a fresh process for each sample. It discards one warmup by
default. Set `--warmup` to change that count.
With fewer than 20 samples the nearest-rank p95 is the slowest sample.

| Row | Timed work |
| --- | --- |
| `help` | Launch the CLI, print `--help` and exit with warm filesystem caches. |
| `empty` | Run `hola provision` with an empty script, including CLI and mruby startup. |
| `plain`, `live` | Format 10,000 command output lines into memory. Live mode redraws a simulated 100 × 24 terminal after every line. Both exclude terminal I/O. |
| `register`, `register-subs` | Evaluate Ruby declarations for `execute` resources with `action :nothing` in an open session. The second case adds one delayed subscription per resource. |
| `resolve-empty`, `resolve-subs` | Resolve subscriptions in the same session. The first case has none. In the second each resource subscribes to the next, wrapping at the end. The probe checks every notification count outside the timer. |
| `delayed` | Apply one Ruby block that queues each of N delayed targets twice. Check that N remain. Excludes declaration and target execution. |
| `noop` | Run the CLI against files created by an untimed setup run. Includes script loading, content checks and redirected logs. Each run must report every file up to date. |

The runner uses a
temporary home and working directory. JSON includes raw timings in nanoseconds,
the CLI binary size and the largest process peak RSS across measured runs.
Registration and resolution share one process, so both rows show the same RSS.
The comparison column shows the change in median time. Negative values mean
faster runs. The runner rejects differences in platform, Zig version or build mode.
