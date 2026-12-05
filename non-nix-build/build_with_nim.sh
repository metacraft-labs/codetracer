#!/usr/bin/env bash

# depends on env `$ROOT_DIR` and `$DIST_DIR`
#   and nim installed
#   and valid env `$LIBSQLITE3_PATH` at least for nixos
# Set NIM env var to override nim command (defaults to nim)

set -e

NIM=${NIM:-nim}

GIT_ROOT=$(git rev-parse --show-toplevel)
export GIT_ROOT

brew install libzip

echo "==========="
echo "codetracer build: build based on nim"
echo "==========="

# TODO: The defines pointing to directories should be investigated.
#       Such defines are reasonable only for loading resources at
#       compile-time. The paths should not be used for making any
#       run-time decisions.

# codetracer
$NIM -d:release \
	-d:asyncBackend=asyncdispatch \
	--passL:"-headerpad_max_install_names" \
	--mm:refc --hints:on --warnings:off \
	--debugInfo --lineDir:on \
	--boundChecks:on --stacktrace:on --linetrace:on \
	-d:chronicles_sinks=json -d:chronicles_line_numbers=true \
	-d:chronicles_timestamps=UnixTime \
	-d:ctTest -d:ssl -d:testing "--hint[XDeclaredButNotUsed]:off" \
	-d:libcPath=libc \
	-d:useLibzipSrc \
	-d:builtWithNix \
	-d:ctEntrypoint \
	--nimcache:nimcache \
	-d:ctmacos \
	--out:"$DIST_DIR/bin/ct" c ./src/ct/codetracer.nim

install_name_tool \
	-add_rpath "@executable_path/../../Frameworks" \
	"${DIST_DIR}/bin/ct"

install_name_tool -add_rpath "@loader_path" "${DIST_DIR}/bin/ct"

codesign -s - --force --deep "${DIST_DIR}/bin/ct"

$NIM -d:release \
	-d:asyncBackend=asyncdispatch \
	--passL:"-headerpad_max_install_names" \
	--mm:refc --hints:on --warnings:off \
	--debugInfo --lineDir:on \
	--boundChecks:on --stacktrace:on --linetrace:on \
	-d:chronicles_sinks=json -d:chronicles_line_numbers=true \
	-d:chronicles_timestamps=UnixTime \
	-d:ctTest -d:ssl -d:testing "--hint[XDeclaredButNotUsed]:off" \
	-d:libcPath=libc \
	-d:useLibzipSrc \
	-d:builtWithNix \
	-d:ctEntrypoint \
	--nimcache:nimcache \
	-d:ctmacos \
	--out:"$DIST_DIR/bin/db-backend-record" c ./src/ct/db_backend_record.nim

install_name_tool \
	-add_rpath "@executable_path/../../Frameworks" \
	"${DIST_DIR}/bin/db-backend-record"

codesign -s - --force --deep "${DIST_DIR}/bin/db-backend-record"

# ct-test: the ORC test runner, installed beside `ct` (CTC-3i). `ct test run`
# hands the run to it (src/ct_test/ct_test_delegate.nim) because the parallel
# runner is unsafe under the refc `ct` above. It links none of ct's native
# libraries. Its own nimcache: refc and ORC C output for the same modules must
# not share one.
$NIM -d:release \
	--passL:"-headerpad_max_install_names" \
	--mm:orc --threads:on --hints:on --warnings:off \
	--debugInfo --lineDir:on \
	--boundChecks:on --stacktrace:on --linetrace:on \
	--nimcache:nimcache-ct-test \
	--out:"$DIST_DIR/bin/ct-test" c ./src/ct_test/ct_test.nim

install_name_tool \
	-add_rpath "@executable_path/../../Frameworks" \
	"${DIST_DIR}/bin/ct-test"

codesign -s - --force --deep "${DIST_DIR}/bin/ct-test"

# The io-mon monitor `ct-test` captures its tests' reads with: `bin/io-mon`
# beside it and the shim in `lib/` (`$DIST_DIR` is `Contents/MacOS`), built by
# io-mon's own recipe from the io-mon sibling (scripts/build-io-mon.sh).
bash "$GIT_ROOT/scripts/build-io-mon.sh" "$DIST_DIR"
codesign -s - --force "${DIST_DIR}/bin/io-mon"
codesign -s - --force "${DIST_DIR}/lib/librepro_monitor_shim.dylib"

# this works    --passL:/nix/store/f6afb4jw9g5f94ixw0jn6cl0ah4liy35-sqlite-3.45.3/lib/libsqlite3.so.0 \

# TODO conditional for nixos?--passL:$LIBSQLITE3_PATH

# index.js
$NIM \
	--hints:on --warnings:off --sourcemap:on \
	-d:ctIndex -d:chronicles_sinks=json \
	-d:ctmacos \
	-d:nodejs --out:"$DIST_DIR/index.js" js src/frontend/index.nim
cp "$DIST_DIR/index.js" "$DIST_DIR/src/index.js"

# content_id_worker.js: the main process's content-id worker thread
# (`src/frontend/index/content_id_worker.nim`), found beside index.js.
$NIM \
	--hints:on --warnings:off \
	-d:ctIndex -d:chronicles_sinks=json \
	-d:ctmacos \
	-d:nodejs --out:"$DIST_DIR/content_id_worker.js" js src/frontend/index/content_id_worker.nim
cp "$DIST_DIR/content_id_worker.js" "$DIST_DIR/src/content_id_worker.js"
cp src/frontend/index/codetracer_ui_mcp_server.mjs "$DIST_DIR/codetracer_ui_mcp_server.mjs"
cp src/frontend/index/codetracer_ui_mcp_server.mjs "$DIST_DIR/src/codetracer_ui_mcp_server.mjs"

# ui.js
$NIM \
	--hints:off --warnings:off \
	-d:chronicles_enabled=off \
	-d:ctRenderer \
	-d:ctmacos \
	--out:"$DIST_DIR/ui.js" js src/frontend/ui_js.nim
cp "$DIST_DIR/ui.js" "$DIST_DIR/src/ui.js"

# subwindow.js
$NIM \
	--hints:off --warnings:off \
	-d:chronicles_enabled=off \
	-d:ctRenderer \
	-d:ctmacos \
	--out:"$DIST_DIR/subwindow.js" js src/frontend/subwindow.nim
cp "$DIST_DIR/subwindow.js" "$DIST_DIR/src/subwindow.js"

echo "==========="
