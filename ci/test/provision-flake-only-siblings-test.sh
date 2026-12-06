#!/usr/bin/env bash
# Contract test for scripts/provision-flake-only-siblings.sh: a fresh workspace
# that lacks the private siblings ends up with each one at the revision the
# REAL flake.lock locks, and `build-once.sh` runs the step before the
# require-siblings check that would otherwise refuse.
#
# The private siblings are the ones repro.lock cannot pin
# (ci/test/sibling-provisioning-test.sh's UNLOCKED_SIBLINGS) that flake.lock
# locks: codetracer-native-recorder, codetracer-native-backend,
# codetracer-visual-replay. Their expected revisions are read here with jq,
# independently of scripts/sibling-pins.sh, which the script under test uses.
#
#   (A) real flake.lock + a recording `git`, gh logged in: the three are cloned
#       over https with gh as the credential helper (clone and fetch), each
#       checked out at flake.lock's revision, nothing repro.lock pins is cloned,
#       and a sibling already present is not touched.
#   (B) real git against local bare repositories, with the three revisions in a
#       copy of flake.lock replaced by the bare repos' commits: the checkout
#       really lands detached at that commit.
#   (D) no credentials (gh logged out, ssh and https refused as real git
#       refuses them): the step fails, naming the sibling, its revision, each
#       method tried and the fix, and leaves no partial clone behind.
#   (E) gh logged out but ssh works: the clone uses the ssh URL derived from
#       CODETRACER_SIBLING_REMOTE_ORG.
#   (C) scripts/build-once.sh runs the step, and before require-siblings.sh.
#
# Network-free. Needs bash, git, jq and python3 (sibling-pins.sh's reader).
# Run: bash ci/test/provision-flake-only-siblings-test.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PRIVATE=(codetracer-native-recorder codetracer-native-backend codetracer-visual-replay)
failures=0
ok() { printf '  ok   %s\n' "$1"; }
fail() {
	printf '  FAIL %s\n' "$1"
	shift
	printf '       %s\n' "$@"
	failures=$((failures + 1))
}
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

flake_rev() { # $1 = flake.lock, $2 = root input name
	jq -r --arg n "$2" '.nodes[.nodes[.root].inputs[$n]].locked.rev // empty' "$1"
}
new_workspace() { # $1 = dir -> $1/codetracer with the files the step reads
	mkdir -p "$1/codetracer/scripts"
	cp "$REPO_ROOT/flake.lock" "$REPO_ROOT/repro.lock" "$1/codetracer/"
	cp "$REPO_ROOT/scripts/sibling-pins.sh" "$1/codetracer/scripts/"
	cp "$REPO_ROOT/scripts/provision-flake-only-siblings.sh" "$1/codetracer/scripts/" 2>/dev/null
}

# --- (A) -------------------------------------------------------------------
wa="$work/a"
new_workspace "$wa"
mkdir -p "$wa/bin" "$wa/codetracer-visual-replay"
echo keep >"$wa/codetracer-visual-replay/marker"
write_shims() { # $1 = bin dir: a recording `git` and a `gh` whose login is $GH_LOGGED_IN
	cat >"$1/git" <<'SHIM'
#!/usr/bin/env bash
# Records clone/fetch/checkout with the -c options given; creates the clone
# directory. GIT_SHIM_FAIL=all fails every clone, =https only the https ones,
# each after leaving a partial directory, with the message real git prints.
dir=. cfg=""
while :; do
	case "$1" in
	-c) cfg="${cfg:+$cfg }$2"; shift 2 ;;
	-C) dir="$2"; shift 2 ;;
	*) break ;;
	esac
done
case "$1" in
clone)
	url="${@: -2:1}" dest="${@: -1}"
	printf 'clone %s cfg=%s\n' "$url" "$cfg" >>"$GIT_TRACE_FILE"
	mkdir -p "$dest/.git"
	case "${GIT_SHIM_FAIL:-}:$url" in
	all:git@* ) echo "$url: Permission denied (publickey)." >&2; exit 128 ;;
	all:https:* | https:https:*) echo "fatal: could not read Username for 'https://example.invalid': terminal prompts disabled" >&2; exit 128 ;;
	esac
	;;
cat-file) exit 1 ;;
fetch) printf 'fetch %s %s cfg=%s\n' "$dir" "${@: -1}" "$cfg" >>"$GIT_TRACE_FILE" ;;
checkout) printf 'checkout %s %s\n' "$dir" "${@: -1}" >"$dir/.git/HEAD_REV" ;;
*) exit 0 ;;
esac
SHIM
	cat >"$1/gh" <<'SHIM'
#!/usr/bin/env bash
[ "$1 $2" = "auth status" ] && exit $([ "${GH_LOGGED_IN:-0}" = 1 ] && echo 0 || echo 1)
exit 2
SHIM
	chmod +x "$1/git" "$1/gh"
}
write_shims "$wa/bin"
GH_HELPER='credential.helper= credential.https://github.com.helper=!gh auth git-credential'
trace="$wa/trace"
: >"$trace"
if [ ! -f "$wa/codetracer/scripts/provision-flake-only-siblings.sh" ]; then
	fail "(A) scripts/provision-flake-only-siblings.sh exists" "absent: a fresh workspace stops at require-siblings.sh"
else
	out="$(PATH="$wa/bin:$PATH" GH_LOGGED_IN=1 GIT_TRACE_FILE="$trace" CODETRACER_SIBLING_REMOTE_ORG=https://example.invalid/org \
		bash "$wa/codetracer/scripts/provision-flake-only-siblings.sh" "$wa/codetracer" 2>&1)" ||
		fail "(A) the step exits 0" "$out"
	problems=()
	for name in "${PRIVATE[@]}"; do
		want="$(flake_rev "$REPO_ROOT/flake.lock" "$name")"
		[ "${#want}" -eq 40 ] || {
			problems+=("flake.lock has no 40-hex rev for $name")
			continue
		}
		if [ "$name" = codetracer-visual-replay ]; then
			[ "$(cat "$wa/$name/marker" 2>/dev/null)" = keep ] && [ ! -e "$wa/$name/.git" ] ||
				problems+=("$name was present and must be left untouched")
			continue
		fi
		grep -qxF "clone https://example.invalid/org/$name cfg=$GH_HELPER" "$trace" ||
			problems+=("$name was not cloned over https with gh as the credential helper: $(grep "/$name " "$trace" || echo '<no clone>')")
		fetches="$(grep -F "fetch $wa/$name.provisioning." "$trace" || true)"
		[ -n "$fetches" ] && ! grep -qF "cfg=$GH_HELPER" <<<"$fetches" &&
			problems+=("$name's follow-up fetch did not use gh's credentials")
		got="$(awk '{print $3}' "$wa/$name/.git/HEAD_REV" 2>/dev/null)"
		[ "$got" = "$want" ] || problems+=("$name checked out at '${got:-<nothing>}', flake.lock locks $want")
	done
	other="$(grep '^clone ' "$trace" | grep -v -e native-recorder -e native-backend || true)"
	[ -z "$other" ] || problems+=("cloned a sibling repro.lock pins or none of the three: $other")
	if [ "${#problems[@]}" -eq 0 ]; then
		ok "(A) with gh logged in, the missing private siblings are cloned through gh's credentials at flake.lock's revisions; a present one is untouched"
	else
		fail "(A) the missing private siblings are cloned at flake.lock's revisions" "${problems[@]}"
	fi
fi

# --- (B) -------------------------------------------------------------------
wb="$work/b"
new_workspace "$wb"
mkdir -p "$wb/remotes"
lock="$wb/codetracer/flake.lock"
expect=()
for name in "${PRIVATE[@]}"; do
	src="$wb/src-$name"
	git init -q "$src"
	git -C "$src" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m "one $name"
	rev="$(git -C "$src" rev-parse HEAD)"
	git -C "$src" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m "two $name"
	git clone -q --bare "$src" "$wb/remotes/$name"
	jq --arg n "$name" --arg r "$rev" '.nodes[.nodes[.root].inputs[$n]].locked.rev = $r' "$lock" >"$lock.new" && mv "$lock.new" "$lock"
	expect+=("$name=$rev")
done
if [ -f "$wb/codetracer/scripts/provision-flake-only-siblings.sh" ]; then
	mkdir -p "$wb/bin"
	printf '#!/usr/bin/env bash\nexit 1\n' >"$wb/bin/gh"
	chmod +x "$wb/bin/gh"
	out="$(PATH="$wb/bin:$PATH" CODETRACER_SIBLING_REMOTE_ORG="$wb/remotes" bash "$wb/codetracer/scripts/provision-flake-only-siblings.sh" "$wb/codetracer" 2>&1)" ||
		fail "(B) the step exits 0 against local bare repos" "$out"
	problems=()
	for e in "${expect[@]}"; do
		name="${e%%=*}" rev="${e#*=}"
		got="$(git -C "$wb/$name" rev-parse HEAD 2>/dev/null)"
		[ "$got" = "$rev" ] || problems+=("$name HEAD is '${got:-<none>}', want $rev (the remote tip is a later commit)")
		git -C "$wb/$name" symbolic-ref -q HEAD >/dev/null && problems+=("$name is on a branch, not detached")
	done
	if [ "${#problems[@]}" -eq 0 ]; then
		ok "(B) real clones land detached at the locked commit, not the remote tip"
	else
		fail "(B) real clones land detached at the locked commit" "${problems[@]}"
	fi
else
	fail "(B) scripts/provision-flake-only-siblings.sh exists" "absent"
fi

# --- (D) no credentials at all ---------------------------------------------
we="$work/e"
new_workspace "$we"
mkdir -p "$we/bin"
write_shims "$we/bin"
: >"$we/trace"
if [ -f "$we/codetracer/scripts/provision-flake-only-siblings.sh" ]; then
	rc=0
	out="$(PATH="$we/bin:$PATH" GH_LOGGED_IN=0 GIT_SHIM_FAIL=all GIT_TRACE_FILE="$we/trace" \
		CODETRACER_SIBLING_REMOTE_ORG=https://example.invalid/org \
		bash "$we/codetracer/scripts/provision-flake-only-siblings.sh" "$we/codetracer" 2>&1)" || rc=$?
	problems=()
	[ "$rc" -ne 0 ] || problems+=("exited 0 with nothing cloned")
	first="${PRIVATE[0]}"
	want="$(flake_rev "$REPO_ROOT/flake.lock" "$first")"
	for needle in "could not clone $first at $want" "gh is not logged in" "Permission denied (publickey)" \
		"could not read Username" "gh auth login" "ssh key"; do
		grep -qF "$needle" <<<"$out" || problems+=("the error does not say '$needle'")
	done
	grep -qxF "clone git@example.invalid:org/$first.git cfg=" "$we/trace" || problems+=("ssh was not tried")
	grep -qxF "clone https://example.invalid/org/$first cfg=" "$we/trace" || problems+=("the plain https clone was not tried")
	grep -qF 'gh auth git-credential' "$we/trace" && problems+=("used gh's credentials although gh is not logged in")
	left="$(cd "$we" && ls -d -- codetracer-native-* codetracer-visual-replay *.provisioning.* 2>/dev/null || true)"
	[ -z "$left" ] || problems+=("left a directory behind: $left")
	if [ "${#problems[@]}" -eq 0 ]; then
		ok "(D) with no credentials the step fails naming the sibling, its revision, what was tried and the fix, and leaves nothing behind"
	else
		fail "(D) with no credentials the step fails clearly and leaves nothing behind" "${problems[@]}" "output: $out"
	fi
else
	fail "(D) scripts/provision-flake-only-siblings.sh exists" "absent"
fi

# --- (E) no gh login, but an ssh key ---------------------------------------
wf="$work/f"
new_workspace "$wf"
mkdir -p "$wf/bin"
write_shims "$wf/bin"
: >"$wf/trace"
if [ -f "$wf/codetracer/scripts/provision-flake-only-siblings.sh" ]; then
	out="$(PATH="$wf/bin:$PATH" GH_LOGGED_IN=0 GIT_SHIM_FAIL=https GIT_TRACE_FILE="$wf/trace" \
		CODETRACER_SIBLING_REMOTE_ORG=https://example.invalid/org \
		bash "$wf/codetracer/scripts/provision-flake-only-siblings.sh" "$wf/codetracer" 2>&1)" ||
		fail "(E) the step exits 0 over ssh" "$out"
	problems=()
	for name in "${PRIVATE[@]}"; do
		grep -qxF "clone git@example.invalid:org/$name.git cfg=" "$wf/trace" || problems+=("$name was not cloned over ssh")
		[ "$(awk '{print $3}' "$wf/$name/.git/HEAD_REV" 2>/dev/null)" = "$(flake_rev "$REPO_ROOT/flake.lock" "$name")" ] ||
			problems+=("$name is not at flake.lock's revision")
	done
	if [ "${#problems[@]}" -eq 0 ]; then
		ok "(E) without a gh login the org's ssh URL, derived from CODETRACER_SIBLING_REMOTE_ORG, is used"
	else
		fail "(E) without a gh login the org's ssh URL is used" "${problems[@]}"
	fi
else
	fail "(E) scripts/provision-flake-only-siblings.sh exists" "absent"
fi

# --- (C) -------------------------------------------------------------------
bo="$REPO_ROOT/scripts/build-once.sh"
p_line="$(grep -n '^[^#]*provision-flake-only-siblings\.sh' "$bo" | head -n 1 | cut -d: -f1)"
r_line="$(grep -n '^[^#]*require-siblings\.sh' "$bo" | head -n 1 | cut -d: -f1)"
if [ -n "$p_line" ] && [ -n "$r_line" ] && [ "$p_line" -lt "$r_line" ]; then
	ok "(C) build-once.sh provisions the flake-only siblings before require-siblings.sh"
else
	fail "(C) build-once.sh provisions the flake-only siblings before require-siblings.sh" \
		"provision at line ${p_line:-<none>}, require-siblings at line ${r_line:-<none>}"
fi

if [ "$failures" -ne 0 ]; then
	printf '%d check(s) failed\n' "$failures"
	exit 1
fi
printf 'all checks passed\n'
