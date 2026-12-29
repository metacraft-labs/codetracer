#!/bin/sh
# Install one release file on a clean system and use it as its user would:
# started by ct-verify-packages.sh inside a throwaway container, as root.
#
#   ct-check-installed.sh <deb|rpm|appimage> <package file or unpacked AppImage tree>
#
# Environment:
#   WANT                the version `ct --version` must name
#   WINDOW_PACKAGES     for an AppImage, which cannot declare anything: what the
#                       desktop window needs from the system (Debian or rpm
#                       dependency syntax). Must be empty for a deb or rpm.
#   RECORDING           directory with the one recording to open
#   EXPECT, EXPECT_TEXT its first step, PATH:LINE, and the source text there
#   OPEN_RECORDING      ct-open-recording.py
#   SCREENSHOT          optional file for a picture of the window
#
# In this order, because each stage installs more and could hide what the one
# before it must find:
#
#   1. Only the package and its hard dependencies. `ct --version` and `ct --help` run, and every shipped
#      program and library finds all its libraries through the loader the
#      package starts it with: its own (bin/ld-linux-*) and lib/.
#   2. Still only those (for an AppImage: WINDOW_PACKAGES). Every ELF file of
#      the bundled Electron finds its libraries through the SYSTEM's loader,
#      which is what starts Electron. A dependency the package forgot to declare
#      fails here; nothing adds it by hand.
#   3. python3 and a virtual screen, for the test itself. The shipped
#      replay-server opens the recording and stops at its first step; then an
#      ordinary user runs `ct replay` on it and the window shows that step.
#
# Nothing is skipped: whatever cannot be checked fails. A fault found in one
# stage does not end the run, so one run names every fault of a package.
set -eu

format="$1"
package="$2"

# A container engine can be set up to pass the host's environment on.
unset LD_PRELOAD LD_LIBRARY_PATH

say() { printf '== %s\n' "$*"; }
die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

[ ! -e /nix ] || die 'this is not a clean system: /nix exists'
if command -v apt-get >/dev/null 2>&1; then
	family=debian
	export DEBIAN_FRONTEND=noninteractive
	apt-get update -qq
elif command -v dnf >/dev/null 2>&1; then
	family=fedora
else
	die 'neither apt-get nor dnf: unknown system'
fi

[ "$format" = appimage ] || [ -z "${WINDOW_PACKAGES:-}" ] ||
	die "WINDOW_PACKAGES is set for a $format, which declares what it needs itself"

# ── 1. the package alone ─────────────────────────────────────────────────────
say "installing $(basename "$package")"
case "$format" in
deb) apt-get install -y -qq --no-install-recommends "$package" >/dev/null ;;
rpm) dnf install -y -q --setopt=install_weak_deps=False "$package" >/dev/null ;;
appimage)
	if [ -d "$package" ]; then
		tree="$package"
	else
		# The image unpacks itself, so its own runtime is started too. No FUSE
		# in a container.
		mkdir -p /opt/codetracer
		cp "$package" /opt/codetracer/CodeTracer.AppImage
		chmod 0755 /opt/codetracer/CodeTracer.AppImage
		(cd /opt/codetracer && ./CodeTracer.AppImage --appimage-extract >/dev/null)
		tree=/opt/codetracer/squashfs-root
	fi
	;;
*) die "unknown format $format" ;;
esac
if [ "$format" = appimage ]; then
	ct="$tree/AppRun"
else
	ct="$(command -v ct)" || die 'the package installs no ct on PATH'
	tree=/usr/lib/codetracer
fi

out="$("$ct" --version 2>&1)" || die "ct --version failed: $out"
printf '%s\n' "$out"
case "$out" in *"$WANT"*) ;; *) die "ct --version does not name $WANT" ;; esac
"$ct" --help >/dev/null 2>&1 || {
	"$ct" --help || true
	die 'ct --help failed'
}

# The terminal and GPUI front-ends are not in these packages. The day one is,
# this check has to open the recording through it as well.
for f in "$tree"/bin/*codetracer-tui* "$tree"/bin/*codetracer-gpui* "$tree"/bin/*codetracer_gpui*; do
	[ ! -e "$f" ] || die "the package ships ${f#"$tree"/}, and nothing here opens the recording through it: extend ct-check-installed.sh"
done

# number <file> <offset> <size>: into $value. A file it cannot read ends the
# check, because the file would count as one that needs no library.
number() {
	value="$(od -An -v -t "u$3" -j "$2" -N "$3" "$1" | tr -d ' ')"
	case "$value" in '' | *[!0-9]*) die "cannot read the header of $1" ;; esac
}

# A static program has no dynamic section (program header type 2), so no loader
# is involved in starting it.
is_dynamic() {
	number "$1" 32 8
	_phoff="$value"
	number "$1" 54 2
	_size="$value"
	number "$1" 56 2
	_left="$value"
	while [ "$_left" -gt 0 ]; do
		number "$1" "$_phoff" 4
		[ "$value" != 2 ] || return 0
		_phoff=$((_phoff + _size))
		_left=$((_left - 1))
	done
	return 1
}

# check_libraries <file that must be among them> <directory to leave out>
#                 <directory to search> <loader> [loader argument...]
failed=0
missing=/tmp/missing-libraries
check_libraries() {
	_must="$1"
	_leave_out="$2"
	_dir="$3"
	shift 3
	_n=0
	_bad_files=0
	_must_seen=0
	: >"$missing"
	# "Nothing found" is status 1 of a grep. The first four bytes decide, so the
	# pattern only has to find every candidate.
	find "$_dir" -path "$_leave_out" -prune -o -type f -print >/tmp/all-files
	[ -s /tmp/all-files ] || die "no files in $_dir"
	tr '\n' '\0' </tmp/all-files | LC_ALL=C xargs -0 sh -c 'grep -laP "\\x7fELF" "$@" || [ $? = 1 ]' grep >/tmp/elf-files
	while IFS= read -r _elf; do
		number "$_elf" 0 1
		[ "$value" = 127 ] && [ "$(od -An -c -j 1 -N 3 "$_elf" | tr -d ' ')" = ELF ] || continue
		is_dynamic "$_elf" || continue
		_n=$((_n + 1))
		[ "$_elf" != "$_must" ] || _must_seen=1
		_rc=0
		_found="$("$@" --list "$_elf" 2>&1)" || _rc=$?
		_bad="$(printf '%s\n' "$_found" | grep -E 'not found|error while loading' || true)"
		if [ -n "$_bad" ]; then
			printf '%s: %s\n' "${_elf#"$tree"/}" "$_bad" >>"$missing"
			_bad_files=$((_bad_files + 1))
		elif [ "$_rc" -ne 0 ]; then
			printf '%s: the loader failed with status %s: %s\n' "${_elf#"$tree"/}" "$_rc" "$_found" >>"$missing"
			_bad_files=$((_bad_files + 1))
		fi
	done </tmp/elf-files
	[ "$_must_seen" = 1 ] || die "the library check did not look at $_must"
	if [ "$_bad_files" -gt 0 ]; then
		cat "$missing" >&2
		printf 'FAILED (libraries): %s of %s files do not find their libraries through %s\n' \
			"$_bad_files" "$_n" "$1" >&2
		failed=1
	else
		say "ok  $_n programs and libraries find all their libraries through $1"
	fi
}

loader="$(find "$tree/bin" -maxdepth 1 -name 'ld-linux-*' | head -n 1)"
[ -n "$loader" ] || die 'the package has no loader of its own in bin/'
check_libraries "$tree/bin/replay-server.real" "$tree/electron" "$tree" "$loader" --library-path "$tree/lib"

# ── 2. what the window needs from the system ─────────────────────────────────
if [ "$format" = appimage ]; then
	[ -n "${WINDOW_PACKAGES:-}" ] || die 'WINDOW_PACKAGES is empty: the window cannot be checked'
	say 'installing what the window needs from the system'
	if [ "$family" = debian ]; then
		apt-get satisfy -y -qq --no-install-recommends "$WINDOW_PACKAGES" >/dev/null
	else
		# shellcheck disable=SC2086 # a list of dependencies without spaces
		dnf install -y -q --setopt=install_weak_deps=False $WINDOW_PACKAGES >/dev/null
	fi
fi
system_loader=
for f in /lib64/ld-linux-x86-64.so.2 /lib/ld-linux-aarch64.so.1; do
	[ ! -e "$f" ] || system_loader="$f"
done
[ -n "$system_loader" ] || die 'the system has no loader where Electron looks for one'
check_libraries "$tree/electron/node_modules/electron/dist/electron" /none "$tree/electron" "$system_loader"

# ── 3. the recording ─────────────────────────────────────────────────────────
if [ "$family" = debian ]; then
	apt-get install -y -qq --no-install-recommends python3 xvfb xauth >/dev/null
else
	dnf install -y -q --setopt=install_weak_deps=False python3 xorg-x11-server-Xvfb xorg-x11-xauth shadow-utils util-linux >/dev/null
fi
useradd -m tester
cp -R "$RECORDING" /home/tester/recording
install -m 0644 "$OPEN_RECORDING" /home/tester/ct-open-recording.py
chown -R tester /home/tester

# as_user <command line>: a login of an ordinary user, with nothing of root's
# environment. The values reach the shell as its arguments.
as_user() { su - tester -s /bin/sh -c "$1"; }
quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
open="python3 ~/ct-open-recording.py"
what="--recording ~/recording --expect $(quote "$EXPECT")"

say 'opening the recording with the shipped replay-server'
as_user "$open replay $what -- $(quote "$tree/bin/replay-server")" || failed=1
say 'opening the recording in the window'
as_user "xvfb-run -a -s '-screen 0 1600x1000x24' $open window $what \
	--expect-text $(quote "$EXPECT_TEXT") --screenshot ~/window.png -- $(quote "$ct")" || failed=1
if [ -n "${SCREENSHOT:-}" ] && [ -f /home/tester/window.png ]; then
	cp /home/tester/window.png "$SCREENSHOT"
fi
[ "$failed" = 0 ] || die "$(basename "$package") does not open the recording"
say "$(basename "$package") works"
