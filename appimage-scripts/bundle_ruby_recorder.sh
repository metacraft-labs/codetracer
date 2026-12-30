#!/usr/bin/env bash
# =============================================================================
# Bundle the Ruby recorder into an AppDir. A checkout that is not there fails
# the build: a package without its recorder looks complete until somebody
# records a Ruby program with it.
#
#   appimage-scripts/bundle_ruby_recorder.sh <APP_DIR> <NATIVE> <CHECKOUT>...
#
#   NATIVE    the flake's `ruby-recorder-native` package: the recorder's native
#             extension, built for the Ruby this package ships. The checkout
#             holds only its sources. The Nix package ships the same build.
#   CHECKOUT  where codetracer-ruby-recorder may be; the first that exists is
#             taken.
#
# Lays out
#
#   <APP_DIR>/codetracer-ruby-recorder/       the checkout's gems, licence and
#                                             version, and nothing else of it
#   <APP_DIR>/bin/codetracer-ruby-recorder    link to the recorder's script,
#                                             which `ct` finds through PATH
#
# with the extension as one ordinary file under the name the recorder loads. It
# needs glibc and libgcc_s, which the AppDir has. With the compiler's own name
# (`lib…`) beside it the recorder would try to link the one to the other, in a
# package nobody can write.
#
# That the bundled recorder RECORDS is check_recorders.sh's to say.
# =============================================================================
set -euo pipefail

[ "$#" -ge 3 ] || {
	echo "usage: $0 <APP_DIR> <NATIVE> <CHECKOUT>..." >&2
	exit 2
}
app_dir="$1"
native="$2"
shift 2
target=ext/native_tracer/target/release
script=gems/codetracer-ruby-recorder/bin/codetracer-ruby-recorder

for checkout in "$@"; do
	[ -d "${checkout}" ] || continue
	if [ ! -x "${checkout}/${script}" ]; then
		echo "ERROR: ${checkout} has no executable ${script}: this is not a codetracer-ruby-recorder checkout the package can use." >&2
		exit 1
	fi
	# Not the whole checkout: its git history and test data alone are over 400 MB.
	mkdir "${app_dir}/codetracer-ruby-recorder"
	for part in gems LICENSE version.txt; do
		cp -Lr "${checkout}/${part}" "${app_dir}/codetracer-ruby-recorder/"
	done
	gem="${app_dir}/codetracer-ruby-recorder/gems/codetracer-ruby-recorder"
	# What the checkout's own build left there may be for another Ruby.
	chmod -R u+w "${gem}"
	rm -rf "${gem:?}/ext/native_tracer/target"
	mkdir -p "${gem}/${target}"
	cp -L "${native}/gems/${target}/codetracer_ruby_recorder.so" "${gem}/${target}/"
	ln -sf "../codetracer-ruby-recorder/${script}" "${app_dir}/bin/codetracer-ruby-recorder"
	exit 0
done

echo "ERROR: codetracer-ruby-recorder not found, and no package is made without the Ruby recorder. Looked in:" >&2
printf '  %s\n' "$@" >&2
echo "Clone https://github.com/metacraft-labs/codetracer-ruby-recorder beside this checkout, at the revision repro.lock names." >&2
exit 1
