# Output failure fixtures

These fixtures exercise four focused execution flows in each output mode:

- `hola run diagnostics`: one task containing handled command, filesystem,
  rescue, guard, and nested-resource failures.
- `hola run abort`: one unhandled nested-resource failure.
- `hola provision provision.rb`: one converge containing handled failures.
- `hola provision provision_abort.rb`: one fatal converge.

## Automated checks

Run the CLI tests with Python 3.11 or later from the repository root.
Set `HOLA_BIN` to the binary for your platform.

```bash
zig build
HOLA_BIN=zig-out/bin/hola-macos-aarch64 python3 test/test_provision_output.py -v
```

Each test uses a temporary directory. The suite checks diagnostics, exit codes,
redirected logs, terminal resizing, timer cleanup, removed output modes and
repeat provisioning.

## Manual inspection

Build Hola, then run one mode at a time:

```bash
zig build
./test/output_failures/run.sh pretty
./test/output_failures/run.sh plain
```

Run both modes with:

```bash
./test/output_failures/run.sh both
```

The driver verifies exit statuses silently and reports only mismatches. It uses
only `/tmp/hola-output-failures` and removes that directory between flows.
Run it as a normal user so the permission-denied case remains meaningful. Set
`HOLA_BIN=/absolute/path/to/hola` to test a different binary.

Individual cases can also be run directly:

```bash
./zig-out/bin/hola-macos-aarch64 run \
  --holafile test/output_failures/Holafile \
  --output pretty diagnostics

./zig-out/bin/hola-macos-aarch64 provision \
  --output plain test/output_failures/provision.rb
```
