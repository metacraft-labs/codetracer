#!/usr/bin/env bash
# ci/test/action-pins-test.sh -- the third-party actions of this repository are
# named by their commits, and ci/test/action-pins.py refuses each way of not
# doing so.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
check="$PWD/ci/test/action-pins.py"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
failures=0
commit=fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09

python3 -I "$check" || failures=1

case_of() { # case_of LABEL WANTED_EXIT KIND USES: a tree whose one KIND has USES
	local tree="$tmp/$1" rc=0 named="${4%% *}"
	named="${named//\"/}"
	mkdir -p "$tree/.github/workflows" "$tree/.github/actions/a"
	case "$3" in
	step) printf 'jobs:\n  a:\n    steps:\n      - uses: actions/cache@%s # v4\n      - name: x\n        uses: %s\n' "$commit" "$4" >"$tree/.github/workflows/w.yml" ;;
	job) printf 'jobs:\n  a:\n    uses: %s\n' "$4" >"$tree/.github/workflows/w.yaml" ;;
	composite) printf 'runs:\n  using: composite\n  steps:\n    - uses: %s\n' "$4" >"$tree/.github/actions/a/action.yml" ;;
	esac
	python3 -I "$check" --root "$tree" >"$tmp/out" 2>&1 || rc=$?
	if [ "$rc" = "$2" ] && { [ "$2" = 0 ] || grep -qF "$named" "$tmp/out"; }; then
		echo "  ok   $1"
	else
		echo "  FAIL $1: expected exit $2, got $rc: $(cat "$tmp/out")"
		failures=1
	fi
}

case_of a-commit 0 step "actions/checkout@$commit # v5.1.0"
case_of a-commit-of-a-subfolder 0 composite "actions/cache/restore@$commit # v4.3.0"
case_of an-image-by-digest 0 step "docker://alpine@sha256:$commit${commit:0:24} # 3.20"
case_of our-own-action-by-branch 0 step "metacraft-labs/metacraft-github-actions/clone-repo@dev"
case_of a-tag 1 step "actions/checkout@v5"
case_of a-tag-in-quotes 1 step '"actions/checkout@v5"'
case_of a-tag-with-the-commit-in-the-comment 1 step "actions/checkout@v5 # $commit"
case_of a-branch 1 composite "dtolnay/rust-toolchain@stable"
case_of a-short-commit 1 step "actions/checkout@${commit:0:12} # v5.1.0"
case_of no-revision 1 step "actions/checkout"
case_of an-image-by-tag 1 step "docker://alpine:3.20"
case_of a-reusable-workflow-by-tag 1 job "someone/repo/.github/workflows/x.yml@v1"
case_of a-commit-without-its-release 1 step "actions/checkout@$commit"
mkdir -p "$tmp/none/.github/workflows"
if python3 -I "$check" --root "$tmp/none" >/dev/null 2>&1; then
	echo "  FAIL a tree without actions passes"
	failures=1
else
	echo "  ok   a tree without actions is refused"
fi

[ "$failures" = 0 ] || exit 1
echo "action-pins-test: OK"
