#!/usr/bin/env bash
# origin-dap-route-provisioning-test.sh: every Windows origin-DAP job routes
# (CT_TEST_LANGS) only languages whose interpreter its env.ps1 bootstrap
# provisions (WINDOWS_DIY_ONLY), and every such component exists in env.ps1.
#
# The Windows nightly routed `all`, Ruby included, while env.ps1 has no Ruby
# component: every Ruby test failed at origin_ruby_dap_test.rs:22 ("ruby is
# not available on PATH"), run 46568972886 (codetracer-pm issue
# 2026-12-01-origin-ruby-dap-tests-panic-at-origin-ruby-dap-test-rs-22.md).
#
# Usage: ci/test/origin-dap-route-provisioning-test.sh [workflow.yml ...]
# (default: .github/workflows/origin-dap-windows*.yml). Exit 0 when every
# routed language is provisioned, 1 otherwise.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"

# The env.ps1 component that puts each routed language's interpreter on PATH.
component_for() {
	case "$1" in
	python) echo UV ;;
	javascript) echo NODE ;;
	ruby) echo RUBY ;;
	*) echo "" ;;
	esac
}

# The languages a CT_TEST_LANGS value routes, spelled as
# scripts/test-origin-dap.sh reads them.
routed_languages() {
	local raw="$1" token
	printf '%s\n' "$raw" | tr ',' '\n' | while IFS= read -r token; do
		token="$(printf '%s' "$token" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
		case "$token" in
		all) printf '%s\n' python ruby javascript ;;
		python | py) echo python ;;
		ruby | rb) echo ruby ;;
		javascript | js | node) echo javascript ;;
		'') ;;
		*) echo "unknown:$token" ;;
		esac
	done
}

if [ "$#" -gt 0 ]; then
	files=("$@")
else
	files=(.github/workflows/origin-dap-windows*.yml)
fi

fail=0
checked=0
for wf in "${files[@]}"; do
	only="$(sed -n 's/^[[:space:]]*WINDOWS_DIY_ONLY:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' "$wf" | head -1)"
	langs="$(sed -n 's/^[[:space:]]*CT_TEST_LANGS:[[:space:]]*"\{0,1\}\([^"#]*\)"\{0,1\}[[:space:]]*$/\1/p' "$wf" | head -1)"
	[ -n "$langs" ] || continue
	checked=$((checked + 1))
	if [ -z "$only" ]; then
		echo "FAIL $wf: routes '$langs' but names no WINDOWS_DIY_ONLY components"
		fail=1
		continue
	fi
	while IFS= read -r lang; do
		[ -n "$lang" ] || continue
		case "$lang" in
		unknown:*)
			echo "FAIL $wf: CT_TEST_LANGS has an unknown selector '${lang#unknown:}'"
			fail=1
			continue
			;;
		esac
		comp="$(component_for "$lang")"
		if ! printf '%s\n' "$only" | tr ',' '\n' | tr -d ' \t' | grep -qx "$comp"; then
			echo "FAIL $wf: routes $lang, whose interpreter comes from the $comp component, which WINDOWS_DIY_ONLY ($only) does not install"
			fail=1
		elif ! grep -q -- "-Step \"$comp\"" env.ps1; then
			echo "FAIL $wf: routes $lang through the $comp component, which env.ps1 does not have"
			fail=1
		else
			echo "ok   $wf: $lang is provisioned by $comp"
		fi
	done < <(routed_languages "$langs")
done

[ "$checked" -gt 0 ] || { echo "FAIL no Windows origin-DAP workflow routes any language"; exit 1; }
exit "$fail"
