#!/usr/bin/env bash
#
# ctss-m1-demo-activation.sh -- a fictional customer who has just bought
# CodeTracer signs in with `ct login`, runs `ct activate`, and CodeTracer
# accepts the licence: test_client_activates_from_the_licensing_server of
# CTSS-M1 (codetracer-pm milestones/2026-12-21-CodeTracer-Shared-Services),
# run against a demo's real identity service and licensing server.
#
# It runs from the packed demo archive, on the demo's host. It touches nothing
# outside a temporary home of its own and never prints a token. Of the host it
# needs bash, coreutils, sed, grep and awk.
#
# In the archive beside it:
#   bin/ct                                the CodeTracer CLI
#   bin/ct-native-replay-DEBUG-TEST-KEY   a DEBUG build of the replay backend:
#                                         only a debug build reads
#                                         CODETRACER_DEV_LICENSE_KEYRING, which
#                                         is how it trusts the demo's key.
#                                         Delete it after the run.
#   LOADER.txt, STORE-PATHS.txt, MANIFEST.txt   what the programs were linked
#                                         against and built from
# From the demo:
#   --descriptor FILE   the identity service's licensing-descriptor.json
#                       (issuer, ca_file, audience, native_client_id)
#   --server URL        the licensing server
#   --keyring FILE      the demo's public licence keyring: lines of
#                       `<key id> <hex>`, or the client's own form
#   --approve CMD       optional: a command that approves the device sign-in as
#                       the customer. It gets CT_DEVICE_URI and
#                       CT_DEVICE_USER_CODE in its environment. Without it the
#                       script prints the code and waits for a person.
#   --end-entitlement CMD   optional: a command that ends the customer's
#                       entitlement at the demo. With `ask` the script waits
#                       for Enter instead, while somebody ends it in the
#                       console. ct then fetches again in the same home and
#                       must keep the licence it holds, byte for byte. Without
#                       the option this step is left out, and the script says so.
#   --staged-not-before UNIX   optional: the not_before of a staged renewal;
#                       the script then checks it is held, and applied at that
#                       time (the debug build's test clock; no check is
#                       weakened).
#
# Exit status 0 only when every step passed; otherwise the failed step is named.

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
descriptor="" server="" keyring="" approve="" staged_not_before="" end_entitlement=""
while [ $# -gt 0 ]; do
	case "$1" in
	--descriptor | --server | --keyring | --approve | --staged-not-before | --end-entitlement)
		[ $# -ge 2 ] || {
			echo "$1 needs a value" >&2
			exit 64
		}
		;;&
	--descriptor) descriptor="$2" ;;
	--server) server="$2" ;;
	--keyring) keyring="$2" ;;
	--approve) approve="$2" ;;
	--end-entitlement) end_entitlement="$2" ;;
	--staged-not-before) staged_not_before="$2" ;;
	*)
		echo "unknown argument: $1" >&2
		exit 64
		;;
	esac
	shift 2
done
for need in descriptor server keyring; do
	if [ -z "${!need}" ]; then
		echo "missing --${need}" >&2
		exit 64
	fi
done

CT="${here}/bin/ct"
REPLAY="${here}/bin/ct-native-replay-DEBUG-TEST-KEY"
step() { printf '\n== %s\n' "$*"; }
fail() {
	printf 'FAILED: %s\n' "$*" >&2
	exit 1
}

# --- 0. The programs can run on this host ------------------------------------
step "0. the programs' loader and libraries are on this host"
for file in "$descriptor" "$keyring" "$here/LOADER.txt" "$here/STORE-PATHS.txt"; do
	[ -r "$file" ] || fail "step 0: cannot read $file"
done
missing=0
while read -r path; do
	if [ -n "$path" ] && [ ! -e "$path" ]; then
		echo "  missing: $path"
		missing=1
	fi
done <"$here/STORE-PATHS.txt"
loader="$(cat "$here/LOADER.txt")"
if [ "$missing" -eq 0 ]; then
	for bin in "$CT" "$REPLAY"; do
		[ -x "$bin" ] || fail "step 0: $bin is missing or not executable"
		# The loader itself lists what it finds: no ldd or readelf needed.
		listing="$("$loader" --list "$bin" 2>&1)" || {
			echo "$listing"
			missing=1
		}
		if grep "not found" <<<"$listing"; then
			missing=1
		fi
	done
fi
if [ "$missing" -ne 0 ]; then
	nixpkgs_rev="$(sed -n 's/^nixpkgs: //p' "$here/MANIFEST.txt" || true)"
	cat >&2 <<EOF
FAILED: step 0. The programs were linked against the store paths listed in
  $here/STORE-PATHS.txt
which are nixpkgs revision ${nixpkgs_rev:-<see MANIFEST.txt>}, as cache.nixos.org serves
it. Fetch them with
  nix-store --realise \$(cat $here/STORE-PATHS.txt)
and run this script again.
EOF
	exit 1
fi
echo "  ok"

# --- the customer's machine: a home of its own --------------------------------
home="$(mktemp -d "${TMPDIR:-/tmp}/ctss-m1-demo.XXXXXX")"
export HOME="$home" XDG_CONFIG_HOME="$home/config" XDG_DATA_HOME="$home/data"
unset CODETRACER_HOME CODETRACER_DATA_HOME CODETRACER_LICENSE_FILE \
	CODETRACER_REMOTE_CONFIG_DIR CODETRACER_DEV_LICENSE_VERIFYING_KEY_BASE64
# `<key id> <hex>` becomes the client's `<key id> = <hex>, <status>, , <format>`.
CODETRACER_DEV_LICENSE_KEYRING="$(awk '
	/^[[:space:]]*(#|$)/ { next }
	/=/ { print; next }
	NF == 2 { print $1 " = " $2 ", active, , v2"; next }
	{ bad = 1 }
	END { exit bad }' "$keyring")" ||
	fail "step 0: $keyring is not a keyring"
[ -n "$CODETRACER_DEV_LICENSE_KEYRING" ] || fail "step 0: $keyring holds no key"
export CODETRACER_DEV_LICENSE_KEYRING
export CODETRACER_NATIVE_REPLAY_PATH="$REPLAY"
licence="$XDG_CONFIG_HOME/codetracer/license.dat"
session="$XDG_CONFIG_HOME/codetracer/remote.config"

field() { # NAME: a string field of the flat descriptor
	value="$(tr -d '\n' <"$descriptor" | sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
	[ -n "$value" ] || fail "step 0: $descriptor names no $1"
	printf '%s' "$value"
}
issuer="$(field issuer)"
ca_file="$(field ca_file)"
audience="$(field audience)"
client_id="$(field native_client_id)"

# --- 1. ct login ----------------------------------------------------------------
step "1. ct login (device grant at the demo's identity service)"
login_log="$home/login.log"
"$CT" login --licensing-issuer "$issuer" --licensing-client-id "$client_id" \
	--licensing-audience "$audience" --licensing-ca-file "$ca_file" \
	--licensing-server "$server" >"$login_log" 2>&1 &
login_pid=$!
uri="" code=""
for _ in $(seq 1 120); do
	line="$(grep -m1 '^To sign in, visit ' "$login_log" || true)"
	if [ -n "$line" ]; then
		uri="${line#To sign in, visit }"
		uri="${uri%% and enter the code *}"
		code="${line##* and enter the code }"
		break
	fi
	kill -0 "$login_pid" 2>/dev/null || break
	sleep 0.5
done
[ -n "$code" ] || {
	cat "$login_log" >&2
	fail "step 1: ct login printed no device code"
}
complete="$(sed -n 's/^Or open //p' "$login_log" | head -n 1)"
if [ -n "$approve" ]; then
	CT_DEVICE_URI="${complete:-$uri}" CT_DEVICE_USER_CODE="$code" bash -c "$approve" ||
		fail "step 1: the approval command failed"
else
	echo "  As the fictional customer, open ${complete:-$uri} and enter $code."
fi
wait "$login_pid" || {
	cat "$login_log" >&2
	fail "step 1: ct login"
}
sed 's/^/  /' "$login_log"

# activate STEP: ct activate, its words indented, a licence in force required
activate() {
	local status=0
	"$CT" activate >"$home/activate.log" 2>&1 || status=$?
	sed 's/^/  /' "$home/activate.log"
	[ "$status" -eq 0 ] || fail "$1: ct activate exited $status"
	grep -Eq '^(Licence activated|Your licence is up to date): ' "$home/activate.log" ||
		fail "$1: ct activate did not report a licence in force"
}

# --- 2. ct activate ---------------------------------------------------------------
step "2. ct activate (the licensing server's answer, verified)"
activate "step 2"

# --- 3. CodeTracer accepts the licence -----------------------------------------
step "3. CodeTracer accepts the licence (ct check-license)"
"$REPLAY" license verify --license-file "$licence" >"$home/verify.log" 2>&1 ||
	{
		cat "$home/verify.log" >&2
		fail "step 3: the licence does not verify"
	}
"$CT" check-license >"$home/status.log" 2>&1 ||
	{
		cat "$home/status.log" >&2
		fail "step 3: ct check-license"
	}
sed 's/^/  /' "$home/status.log"
grep -Eq '^Status: +valid$' "$home/status.log" || fail "step 3: the licence is not valid"

# --- 4. the sign-in renews itself --------------------------------------------------
# The stored access token is marked as run out, in this temporary home only, so
# that ct has to use its refresh token at the real issuer. Values are never shown.
step "4. the sign-in is renewed with the stored refresh token"
expiry_key="CodeTracer-Licensing-Access-Expires-At"
grep -q "^$expiry_key=" "$session" || fail "step 4: no stored sign-in"
sed -i "s/^$expiry_key=.*/$expiry_key=1/" "$session"
activate "step 4"
renewed="$(sed -n "s/^$expiry_key=//p" "$session")"
[ "${renewed:-1}" -gt "$(date +%s)" ] || fail "step 4: the sign-in was not renewed"
echo "  renewed"

# --- 5. the entitlement ends, the licence stays --------------------------------------
# Ending an entitlement means that no renewal is signed. The licence held runs
# to its own end.
if [ -n "$end_entitlement" ]; then
	step "5. the entitlement ends; ct fetches again and keeps its licence"
	cp "$licence" "$home/licence.before"
	holder="$(grep -E '^User:' "$home/status.log")" || fail "step 5: no holder was shown"
	expires="$(grep -E '^Expires:' "$home/status.log")" || fail "step 5: no end date was shown"
	if [ "$end_entitlement" = ask ]; then
		read -r -p "  End the customer's entitlement in the console, then press Enter. " _ ||
			fail "step 5: nobody pressed Enter"
	else
		bash -c "$end_entitlement" || fail "step 5: the --end-entitlement command failed"
	fi
	activate "step 5"
	cmp -s "$home/licence.before" "$licence" || fail "step 5: the licence file changed"
	"$CT" check-license >"$home/status-after.log" 2>&1 || {
		cat "$home/status-after.log" >&2
		fail "step 5: ct check-license"
	}
	grep -Eq '^Status: +valid$' "$home/status-after.log" || fail "step 5: the licence is not valid"
	for shown in "$holder" "$expires"; do
		grep -Fxq "$shown" "$home/status-after.log" ||
			fail "step 5: ct check-license no longer shows: $shown"
	done
	sed 's/^/  /' "$home/status-after.log"
	echo "  the same licence file, byte for byte"
else
	step "5. left out: no --end-entitlement given"
fi

# --- 6. the staged renewal --------------------------------------------------------
if [ -n "$staged_not_before" ]; then
	step "6. the staged renewal is held, then applied at its not_before"
	staged_dir="$XDG_CONFIG_HOME/codetracer/license-staged"
	[ -n "$(ls -A "$staged_dir" 2>/dev/null)" ] || fail "step 6: no renewal was staged"
	before="$("$REPLAY" license install --staged-only --now "$((staged_not_before - 1))")"
	echo "  before: $before"
	grep -q '"outcome":"kept"' <<<"$before" || fail "step 6: applied too early"
	after="$("$REPLAY" license install --staged-only --now "$staged_not_before")"
	echo "  at not_before: $after"
	grep -q '"outcome":"applied"' <<<"$after" || fail "step 6: not applied at not_before"
fi

step "PASSED"
cat <<EOF

The run is over. $REPLAY
is a DEBUG build that trusts a test key from its environment. Delete it now,
with the rest of this folder and the temporary home:
  rm -r -- "$here" "$home"
EOF
