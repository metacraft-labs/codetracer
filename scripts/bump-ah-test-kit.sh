#!/usr/bin/env bash
# Pin the Agent Harbor test kit published for one agent-harbor commit:
# reads its published .sha256 and rewrites `kit = …;` in nix/ah-test-kit.nix.
# Re-run the CTF-M13 suites (`just test-tui`, `just test-gpui-shell`) before
# committing the bump.
#
# Usage: scripts/bump-ah-test-kit.sh <full agent-harbor commit sha>
#
# NOT-A-CI-GATE: a maintenance tool, not a check -- it downloads a published
# digest and rewrites nix/ah-test-kit.nix, run by hand (`just bump-ah-test-kit`)
# when the kit's pin moves.
set -euo pipefail

commit="${1:-}"
if [[ ! ${commit} =~ ^[0-9a-f]{40}$ ]]; then
	echo "usage: $0 <full 40-character agent-harbor commit sha>" >&2
	exit 2
fi
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pin="${here}/../nix/ah-test-kit.nix"
url="https://downloads.agent-harbor.com/ct-test-kit/${commit}/ah-test-kit-x86_64-linux.tar.gz"

line="$(curl -fsSL "${url}.sha256")" || {
	echo "no published kit for ${commit} (${url}.sha256)" >&2
	exit 1
}
sum="$(awk '{print $1}' <<<"${line}")"
if [[ ! ${sum} =~ ^[0-9a-f]{64}$ ]]; then
	echo "unexpected .sha256 contents for ${commit}: ${line}" >&2
	exit 1
fi

python3 - "${pin}" "${commit}" "${sum}" <<'PY'
import re, sys
path, commit, sha = sys.argv[1:]
text = open(path).read()
new = f'kit = {{\n    commit = "{commit}";\n    sha256 = "{sha}";\n  }};'
text, n = re.subn(r"kit = (null|\{.*?\});", new, text, count=1, flags=re.S)
if n != 1:
    sys.exit(f"could not find the kit pin in {path}")
open(path, "w").write(text)
PY
echo "pinned ah-test-kit ${commit} sha256 ${sum} in nix/ah-test-kit.nix"
