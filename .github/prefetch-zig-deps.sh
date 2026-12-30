#!/usr/bin/env bash
# Download all Zig dependencies before building, because Zig does not retry
# failed downloads and one dropped connection fails the whole build.
set -euo pipefail

readonly ATTEMPTS=4

retry() {
  local attempt
  for ((attempt = 1; attempt <= ATTEMPTS; attempt++)); do
    "$@" && return 0
    echo "Attempt $attempt/$ATTEMPTS failed: $*" >&2
    ((attempt == ATTEMPTS)) || sleep $((attempt * 5))
  done
  return 1
}

# Codeberg is often unreachable from CI. Zig looks packages up by content hash,
# so fetching the same commits from GitHub first avoids contacting Codeberg.
# When translate_c changes in build.zig.zon, update both entries. An outdated
# entry is harmless: Zig then fetches from the original URL.
# Use git URLs: `zig fetch` of a tarball URL caches an extra top-level directory
# (Zig 0.17.1), which later fails the hash check.
mirrors=(
  "git+https://github.com/ziglang/translate-c#cfac21f3199b2b02ce3fd7db652aa456421fe4ab"
  # Dependency of translate_c.
  "git+https://github.com/Vexu/arocc#630d99ed60fe61ccabe721f1af60881f8b2adde3"
)
for url in "${mirrors[@]}"; do
  retry zig fetch "$url" || echo "::warning::Could not prefetch $url"
done

# Packages that already arrived stay cached between attempts.
retry zig build --fetch=all
