#!/usr/bin/env bash
# Diagnostic only: run every integration case alone under a per-case timeout, in parallel like
# `zig build integration-test`, and report each case's wall time and exit status. Two passes, so
# an intermittent hang has two chances to show.
set -u

root="$(pwd)"
bin="$root/zig-out/bin/1z"

run_case() {
  local file="$1"
  local base="${file%.1z}"
  local args=()
  local show_stack=1
  local envs=()

  if [[ -f "$base.flags" ]]; then
    while IFS= read -r flag || [[ -n "$flag" ]]; do
      flag="$(printf '%s' "$flag" | tr -d '\r' | xargs)"
      [[ -z "$flag" ]] && continue
      if [[ "$flag" == "--no-show-stack" ]]; then
        show_stack=0
      else
        args+=("$flag")
      fi
    done < "$base.flags"
  fi

  if [[ -f "$base.env" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="$(printf '%s' "$line" | tr -d '\r' | xargs)"
      [[ "$line" == *=* ]] && envs+=("$line")
    done < "$base.env"
  fi

  local pre=()
  [[ $show_stack -eq 1 ]] && pre+=("--show-stack")
  pre+=("--stdlib-path=$root/lib")

  local stdin_file=/dev/null
  [[ -s "$base.stdin" ]] && stdin_file="$base.stdin"

  local start end status
  start=$(date +%s%N)
  env "${envs[@]}" timeout "${CASE_TIMEOUT:-60}" "$bin" "${pre[@]}" "${args[@]}" "$file" < "$stdin_file" > /dev/null 2>&1
  status=$?
  end=$(date +%s%N)
  printf '%8d ms  exit=%-3s %s\n' "$(( (end - start) / 1000000 ))" "$status" "$(basename "$file")"
}

export -f run_case
export root bin

if [[ -n "${ONLY:-}" ]]; then
  export CASE_TIMEOUT=400
  echo "=== suspects alone, serially, ${CASE_TIMEOUT}s each ==="
  for name in $ONLY; do
    run_case "tests/integration/$name.1z"
  done
  exit 0
fi

for pass in 1 2; do
  out="/tmp/diag-pass-$pass.txt"
  ls tests/integration/*.1z | xargs -P "$(nproc)" -I{} bash -c 'run_case "$@"' _ {} > "$out"
  echo "=== pass $pass: slowest 30 of $(wc -l < "$out") cases ==="
  sort -n -r "$out" | head -30
  echo "=== pass $pass: timed out (exit 124) ==="
  grep 'exit=124' "$out" || echo none
done
