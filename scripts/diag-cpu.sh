#!/usr/bin/env bash
# Diagnostic only: find where the integration step's CPU goes.
set -u
bin=./zig-out/bin/1z
TIMEFORMAT='%R s real  %U s user  %S s sys'

echo "=== cores ==="
nproc

echo "=== binary sections, largest first ==="
ls -l "$bin"
size -A "$bin" | sort -k2 -n -r | head -15

echo "=== single cases: wall against CPU ==="
for f in tests/integration/jit_compile.1z tests/integration/tail_calls.1z tests/integration/arithmetic.1z tests/integration/strings.1z; do
  [[ -f "$f" ]] || continue
  echo "--- $f"
  time "$bin" --show-stack --stdlib-path=lib "$f" < /dev/null > /dev/null 2>&1
done

echo "=== empty program, 20 runs ==="
printf '1 drop\n' > /tmp/empty.1z
time (for i in $(seq 20); do "$bin" --stdlib-path=lib /tmp/empty.1z > /dev/null 2>&1; done)

echo "=== every case serially, no build runner ==="
time (for f in tests/integration/*.1z; do
  case "$f" in *deadlock_detect.1z|*test_timeout.1z|*debugger*.1z) continue ;; esac
  timeout 60 "$bin" --show-stack --stdlib-path=lib "$f" < /dev/null > /dev/null 2>&1
done)

echo "=== zig build integration-test ==="
time timeout 1200 zig build integration-test > /dev/null 2>&1
