#!/bin/bash
# Decide whether a CI build changes only files that no build or test step reads. When it does, write the marker
# file named by $1, and the later CI steps pass without building or testing.
#
# Any doubt runs the full suite: no git history, a base that cannot be fetched, an empty diff, or any changed path
# outside the list below. A wrong answer here can only cost CI time, never skip a test.
#
# A pull request build compares against its base branch, from $BASE_BRANCH. A push build compares against the first
# parent of the pushed commit.
set -uo pipefail

marker="${1:?usage: ci-untestable-only.sh <marker-file>}"
rm -f "$marker"

run_suite() {
  echo "ci-untestable-only: running the full suite: $1"
  exit 0
}

# Paths that build.zig, the Makefile, tests/, scripts/, and tools/ never read.
untestable() {
  case "$1" in
    docs/* | contrib/* | share/*) return 0 ;;
    LICENSE) return 0 ;;
    */*) return 1 ;;
    *.md) return 0 ;;
  esac
  return 1
}

git rev-parse --git-dir >/dev/null 2>&1 || run_suite "no git repository in the workspace"
head=$(git rev-parse HEAD) || run_suite "no HEAD commit"

# CI checks out a shallow clone, so the merge base or the parent may be missing at first. Deepen in growing steps
# until it appears. The steps are bounded so a far-diverged branch falls back to the full suite.
if [ -n "${BASE_BRANCH:-}" ]; then
  git fetch --quiet origin "$BASE_BRANCH" || run_suite "could not fetch origin/$BASE_BRANCH"
  base_tip=$(git rev-parse FETCH_HEAD)

  for depth in 50 200 1000; do
    base=$(git merge-base "$base_tip" "$head" 2>/dev/null) && break
    git fetch --quiet --deepen="$depth" origin "$BASE_BRANCH" "$head" || run_suite "could not deepen the history"
  done
  base=${base:-$(git merge-base "$base_tip" "$head" 2>/dev/null)} || run_suite "no merge base with origin/$BASE_BRANCH"
else
  base=$(git rev-parse --verify --quiet HEAD^1) || {
    git fetch --quiet --deepen=1 origin "$head" || run_suite "could not fetch the parent commit"
    base=$(git rev-parse --verify --quiet HEAD^1) || run_suite "no parent commit to compare against"
  }
fi

changed=$(git diff --name-only "$base" HEAD) || run_suite "could not diff against $base"
[ -n "$changed" ] || run_suite "no changed files against $base"

while IFS= read -r path; do
  untestable "$path" || run_suite "$path can affect the build or tests"
done <<< "$changed"

echo "ci-untestable-only: every changed file is untestable, skipping the build and tests:"
echo "$changed"
touch "$marker"
