#!/usr/bin/env bash
#
# no-secrets-inherit.sh: refuse `secrets: inherit` in any workflow (SEC-787).
#
# A reusable-workflow call passes the secrets the called workflow uses by name,
# so each call states what it gives away and nothing else reaches it. This
# check fails, naming every file:line and calling job, while any workflow under
# .github/workflows/ still carries `secrets: inherit`.
#
# Shell builtins only (see ci/lib/lint-steps.sh on the isolation probe).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1

shopt -s nullglob
found=0
for f in .github/workflows/*.yml .github/workflows/*.yaml; do
  n=0 job=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    if [[ "$line" =~ ^\ \ ([A-Za-z0-9_-]+):[[:space:]]*$ ]]; then
      job="${BASH_REMATCH[1]}"
    fi
    if [[ "$line" =~ ^[[:space:]]*secrets:[[:space:]]*inherit[[:space:]]*(#.*)?$ ]]; then
      printf "%s:%d: job \"%s\" passes 'secrets: inherit'; pass the secrets the called workflow uses by name\n" "$f" "$n" "$job"
      found=$((found + 1))
    fi
  done < "$f"
done

if ((found > 0)); then
  printf "no-secrets-inherit: %d 'secrets: inherit' found (SEC-787)\n" "$found"
  exit 1
fi
printf "no-secrets-inherit: OK (no 'secrets: inherit' under .github/workflows)\n"
