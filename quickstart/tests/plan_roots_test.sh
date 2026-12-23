#!/usr/bin/env bash
#
# Plans every quickstart root against mocked providers: no credentials, nothing
# created. Needs terraform >= 1.7 (mock_provider) and downloads the providers
# on the first run.
#
# Run: bash quickstart/tests/plan_roots_test.sh [root ...]

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

fail=0
if [ $# -eq 0 ]; then
  roots=()
  for t in */tests; do roots+=("${t%/tests}"); done
  set -- "${roots[@]}"
fi
for root in "$@"; do
  if out="$(cd "$root" && terraform init -backend=false -input=false -no-color 2>&1 && terraform test -no-color 2>&1)"; then
    printf '  ok   %s\n' "$root"
  else
    printf '  FAIL %s\n' "$root"; printf '%s\n' "$out" | grep -A12 'Error:' | sed 's/^/       /'; fail=1
  fi
done
exit "$fail"
