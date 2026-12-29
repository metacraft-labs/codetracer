#!/usr/bin/env bash
# =============================================================================
# Bundle the Ruby recorder into an AppDir. A checkout that is not there fails
# the build: a package without its recorder looks complete until somebody
# records a Ruby program with it.
#
#   appimage-scripts/bundle_ruby_recorder.sh <APP_DIR> <CHECKOUT>...
#
#   CHECKOUT  where codetracer-ruby-recorder may be; the first that exists is
#             taken.
#
# Lays out
#
#   <APP_DIR>/codetracer-ruby-recorder/       the checkout
#   <APP_DIR>/bin/codetracer-ruby-recorder    link to the recorder's script,
#                                             which `ct` finds through PATH
#
# That the bundled recorder RECORDS is check_recorders.sh's to say.
# =============================================================================
set -euo pipefail

[ "$#" -ge 2 ] || {
	echo "usage: $0 <APP_DIR> <CHECKOUT>..." >&2
	exit 2
}
app_dir="$1"
shift
script=gems/codetracer-ruby-recorder/bin/codetracer-ruby-recorder

for checkout in "$@"; do
	[ -d "${checkout}" ] || continue
	if [ ! -x "${checkout}/${script}" ]; then
		echo "ERROR: ${checkout} has no executable ${script}: this is not a codetracer-ruby-recorder checkout the package can use." >&2
		exit 1
	fi
	cp -Lr "${checkout}" "${app_dir}/codetracer-ruby-recorder"
	ln -sf "../codetracer-ruby-recorder/${script}" "${app_dir}/bin/codetracer-ruby-recorder"
	exit 0
done

echo "ERROR: codetracer-ruby-recorder not found, and no package is made without the Ruby recorder. Looked in:" >&2
printf '  %s\n' "$@" >&2
echo "Clone https://github.com/metacraft-labs/codetracer-ruby-recorder beside this checkout, at the revision repro.lock names." >&2
exit 1
