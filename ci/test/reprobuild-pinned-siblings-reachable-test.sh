#!/usr/bin/env bash
# Contract suite for ci/reprobuild-pinned-siblings-reachable.sh.
#
# A sibling checkout reprobuild compiles against must PROVE, in its own
# history, that it is at or ahead of the revision the pinned reprobuild pins
# for it: reprobuild's sibling-source check runs
# `git merge-base --is-ancestor <pin> HEAD` there and refuses the sibling
# otherwise. On a persistent runner the checkouts an earlier job left behind
# were depth-1 clones, so the check failed for siblings that were ahead of the
# pin (zgui.yml run 46139386810, gpu-server-002-mcl-004: "no acceptable source
# for STACKABLE_HOOKS_SRC ... the sibling is at 07319306758c, which is not at
# or ahead of the revision c34e3252d413").
#
# Arms:
#   1. a shallow sibling AHEAD of reprobuild's pin: the fixture reproduces the
#      CI state (reprobuild's own test fails), the script makes the pin
#      reachable, HEAD does not move, and reprobuild's test then passes;
#   2. a sibling really BEHIND reprobuild's pin: the script fails, names both
#      revisions, and leaves HEAD alone;
#   3. the provisioning action runs the script after `repro develop`.
#
# Pure bash + git over mktemp fixtures (file:// remotes); no nix, no network.
# Run: bash ci/test/reprobuild-pinned-siblings-reachable-test.sh
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
script="$here/ci/reprobuild-pinned-siblings-reachable.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

fails=0
ok() { echo "ok - $*"; }
not_ok() {
	echo "not ok - $*"
	fails=$((fails + 1))
}

# An upstream with three commits; prints their revisions.
make_upstream() { # make_upstream DIR
	git init -q -b main "$1"
	local i
	for i in 1 2 3; do
		echo "$i" >"$1/f"
		git -C "$1" add f
		git -C "$1" commit -q -m "c$i"
		git -C "$1" rev-parse HEAD
	done
}

# A reprobuild checkout whose lock pins NAME at PIN from URL.
make_reprobuild() { # make_reprobuild ROOT NAME URL PIN
	mkdir -p "$1/reprobuild"
	cat >"$1/reprobuild/repro.lock" <<EOF
[lock]
deps = [{ name = "reprobuild", self = "true", coord_kind = "vcs", url = "https://github.com/metacraft-labs/reprobuild", revision = "$(printf '%040d' 0)" }, { name = "$2", coord_kind = "vcs", url = "$3", revision = "$4", integrity = "git-sha1:$4", version = "", visibility = "public", participation = "", depends = "", tags = "" }]
EOF
}

# reprobuild's own test, as repro_core/sibling_source_policy runs it.
reprobuild_accepts() { # reprobuild_accepts CHECKOUT PIN
	git -C "$1" merge-base --is-ancestor "$2" HEAD >/dev/null 2>&1
}

# --- 1. shallow sibling ahead of the pin ------------------------------------
up="$tmp/up1"
mapfile -t revs < <(make_upstream "$up")
root="$tmp/ws1"
mkdir -p "$root"
git clone -q --depth 1 "file://$up" "$root/nim-stackable-hooks"
make_reprobuild "$root" nim-stackable-hooks "file://$up" "${revs[0]}"
if reprobuild_accepts "$root/nim-stackable-hooks" "${revs[0]}"; then
	not_ok "1: the fixture does not reproduce the CI state (reprobuild accepts the shallow sibling already)"
else
	ok "1: fixture: reprobuild refuses the shallow sibling, as on gpu-server-002-mcl-004"
fi
if bash "$script" "$root" 2>"$tmp/err1"; then
	ok "1: the script succeeds"
else
	not_ok "1: the script failed: $(cat "$tmp/err1")"
fi
if reprobuild_accepts "$root/nim-stackable-hooks" "${revs[0]}"; then
	ok "1: reprobuild now accepts the sibling"
else
	not_ok "1: reprobuild still refuses the sibling"
fi
if [ "$(git -C "$root/nim-stackable-hooks" rev-parse HEAD)" = "${revs[2]}" ]; then
	ok "1: HEAD did not move"
else
	not_ok "1: HEAD moved"
fi

# --- 2. sibling behind the pin ----------------------------------------------
up="$tmp/up2"
mapfile -t revs < <(make_upstream "$up")
root="$tmp/ws2"
mkdir -p "$root"
git clone -q "file://$up" "$root/io-mon"
git -C "$root/io-mon" checkout -q --detach "${revs[0]}"
make_reprobuild "$root" io-mon "file://$up" "${revs[2]}"
if bash "$script" "$root" 2>"$tmp/err2"; then
	not_ok "2: the script accepted a sibling behind reprobuild's pin"
else
	ok "2: a sibling behind reprobuild's pin fails the step"
fi
if grep -q "${revs[0]:0:12}" "$tmp/err2" && grep -q "${revs[2]:0:12}" "$tmp/err2"; then
	ok "2: the error names both revisions"
else
	not_ok "2: the error does not name both revisions: $(cat "$tmp/err2")"
fi
if [ "$(git -C "$root/io-mon" rev-parse HEAD)" = "${revs[0]}" ]; then
	ok "2: HEAD was left alone"
else
	not_ok "2: HEAD moved"
fi

# --- 3. the provisioning action runs it -------------------------------------
action="$here/.github/actions/provision-repro-lock-siblings/action.yml"
if awk '/repro develop --all --only="\$\{build_inputs\}"/{seen=1} seen && /reprobuild-pinned-siblings-reachable\.sh/{found=1} END{exit !found}' "$action"; then
	ok "3: provision-repro-lock-siblings runs the script after repro develop"
else
	not_ok "3: provision-repro-lock-siblings does not run ci/reprobuild-pinned-siblings-reachable.sh after repro develop"
fi

if [ "$fails" -ne 0 ]; then
	echo "$fails failure(s)"
	exit 1
fi
echo "all passed"
