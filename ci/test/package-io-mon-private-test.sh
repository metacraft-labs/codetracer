#!/usr/bin/env bash
# ci/test/package-io-mon-private-test.sh -- the `codetracer` package keeps the
# io-mon monitor private, and `ct-test` still finds the pair it shipped with.
#
#   package-io-mon-private-test.sh <codetracer package>   (a `nix build .#codetracer` result)
#
# Why: the package's `bin/` and `lib/` are what a profile (Home Manager, `nix
# profile`) links into one tree. io-mon's interpose shim used to sit at
# `lib/librepro_monitor_shim.*`, the path other tools ship their own build of
# the same shim at, so a profile holding the package and such a tool refused
# to build ("two given paths contain a conflicting subpath"). The monitor is a
# private helper of `ct-test`; nothing else in the package loads it.
#
# What is checked, against the built package (no mocks; io-mon really runs):
#   1. Nothing of io-mon is in the profile-visible `bin/` or `lib/`.
#   2. The CLI and the shim are a pair under `libexec/codetracer/{bin,lib}`,
#      and the CLI finds that shim by its own discovery (`<bin>/../lib`): a
#      monitored `/bin/echo` writes a dependency file with no pin set.
#   3. `ct-test`'s wrapper pins exactly that pair by default: `IO_MON` (read
#      first by `findSnoopCli`) and `REPRO_MONITOR_SHIM_LIB` (read first by
#      io-mon's `findShimLibrary`), and a run with those pins captures.
#   Control: the same io-mon CLI copied away from its `lib/` refuses to run
#   ("cannot find librepro_monitor_shim"), so check 2 is not vacuous.
#
# A package built before this layout (the shim in `lib/`, io-mon in `bin/`)
# fails checks 1-3.
set -uo pipefail

pkg="${1:?usage: package-io-mon-private-test.sh <codetracer package>}"
pkg="$(cd "$pkg" && pwd -P)"
case "$(uname -s)" in Darwin) ext=dylib ;; *) ext=so ;; esac
shim_name="librepro_monitor_shim.${ext}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail=0
ok() { echo "ok: $*"; }
bad() { echo "FAIL: $*"; fail=1; }

# 1. Nothing of io-mon in the profile-visible directories.
if compgen -G "$pkg/lib/librepro_monitor_shim.*" >/dev/null; then
	bad "the shim is in the package's lib/: $(ls "$pkg"/lib/librepro_monitor_shim.*)"
else
	ok "no io-mon shim in lib/"
fi
if [ -e "$pkg/bin/io-mon" ]; then bad "io-mon is in the package's bin/"; else ok "no io-mon in bin/"; fi

# 2. The private pair, and the CLI's own discovery of its shim.
cli="$pkg/libexec/codetracer/bin/io-mon"
shim="$pkg/libexec/codetracer/lib/$shim_name"
if [ -x "$cli" ] && [ -f "$shim" ]; then
	ok "io-mon and its shim are under libexec/codetracer"
	if env -u IO_MON -u REPRO_MONITOR_SHIM_LIB "$cli" run --depfile "$work/own.dep" -- /bin/echo io-mon-probe >"$work/own.out" 2>&1 &&
		[ -s "$work/own.dep" ]; then
		ok "the private io-mon finds its shim by its own discovery"
	else
		bad "the private io-mon did not capture: $(tail -2 "$work/own.out")"
	fi
	# Control: the CLI away from its lib/ has no shim to find.
	cp "$cli" "$work/io-mon"
	if env -u IO_MON -u REPRO_MONITOR_SHIM_LIB "$work/io-mon" run --depfile "$work/ctl.dep" -- /bin/echo x >"$work/ctl.out" 2>&1 &&
		[ -s "$work/ctl.dep" ]; then
		bad "control: io-mon away from its lib/ still captured, so the check above proves nothing"
	elif grep -q "cannot find librepro_monitor_shim" "$work/ctl.out"; then
		ok "control: io-mon away from its lib/ refuses (no shim found)"
	else
		bad "control: io-mon away from its lib/ failed for another reason: $(tail -2 "$work/ctl.out")"
	fi
else
	bad "no io-mon pair under libexec/codetracer (cli: $cli, shim: $shim)"
fi

# 3. ct-test's wrapper pins that pair, and the pins capture.
# makeWrapper writes `--set-default NAME VALUE` as `export NAME=${NAME-'VALUE'}`.
# An unwrapped `ct-test` is a binary: read it bytewise and find no pin.
pin() { LC_ALL=C sed -n "s/^export $1=\${$1-'\(.*\)'}\$/\1/p" "$pkg/bin/ct-test" 2>/dev/null | head -1; }
io_mon_pin="$(pin IO_MON)"
shim_pin="$(pin REPRO_MONITOR_SHIM_LIB)"
if [ "$io_mon_pin" = "$cli" ] && [ "$shim_pin" = "$shim" ]; then
	ok "ct-test pins IO_MON and REPRO_MONITOR_SHIM_LIB to the private pair"
	if env IO_MON="$io_mon_pin" REPRO_MONITOR_SHIM_LIB="$shim_pin" \
		"$io_mon_pin" run --depfile "$work/pinned.dep" -- /bin/echo io-mon-probe >"$work/pinned.out" 2>&1 &&
		[ -s "$work/pinned.dep" ]; then
		ok "a run with ct-test's pins captures"
	else
		bad "a run with ct-test's pins did not capture: $(tail -2 "$work/pinned.out")"
	fi
else
	bad "ct-test's wrapper pins IO_MON='$io_mon_pin' REPRO_MONITOR_SHIM_LIB='$shim_pin', not the private pair"
fi

exit "$fail"
