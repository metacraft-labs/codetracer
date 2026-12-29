#!/usr/bin/env bash

# depends on env `$ROOT_PATH` and `$CODETRACER_PREFIX`
#   and nim installed
#   and valid env `$LIBSQLITE3_PATH` at least for nixos

set -e

echo "==========="
echo "codetracer build: build based on nim"
echo "-----------"

pushd "$ROOT_PATH"

echo "links path const:"
echo "${APP_DIR}"

# --passL:"${APP_DIR}/lib/libsqlite3.so.0" \

# What plain `ct login` signs in with, from the release step's settings.
source "${ROOT_PATH}/appimage-scripts/licensing_values.sh"
licensing_values

# codetracer
nim -d:release \
	"${LICENSING_VALUES[@]}" \
	--d:asyncBackend=asyncdispatch \
	--dynlibOverride:std -d:staticStd \
	--mm:refc --hints:on --warnings:off \
	--dynlibOverride:"sqlite3" \
	--dynlibOverride:"pcre" \
	--dynlibOverride:"libzip" \
	--dynlibOverride:"libcrypto" \
	--dynlibOverride:"libssl" \
	--passL:"-Wl,-Bstatic -lsqlite3 -Wl,-Bdynamic" \
	--passL:"${APP_DIR}/lib/libpcre.so.1" \
	--passL:"${APP_DIR}/lib/libzip.so.5" \
	--passL:"${APP_DIR}/lib/libcrypto.so" \
	--passL:"${APP_DIR}/lib/libcrypto.so.3" \
	--passL:"${APP_DIR}/lib/libssl.so" \
	--boundChecks:on \
	-d:useOpenssl3 \
	-d:ssl \
	-d:chronicles_sinks=json -d:chronicles_line_numbers=true \
	-d:chronicles_timestamps=UnixTime \
	-d:ctTest -d:testing --hint"[XDeclaredButNotUsed]":off \
	-d:builtWithNix \
	-d:ctEntrypoint \
	-d:libcPath=libc \
	-d:pathToNodeModules=../node_modules \
	--nimcache:nimcache \
	--out:"${APP_DIR}/bin/ct_unwrapped" c ./src/ct/codetracer.nim

nim \
	-d:release -d:asyncBackend=asyncdispatch \
	--mm:refc --hints:off --warnings:off \
	--debugInfo --lineDir:on \
	--boundChecks:on --stacktrace:on --linetrace:on \
	-d:chronicles_sinks=json -d:chronicles_line_numbers=true \
	-d:chronicles_timestamps=UnixTime \
	-d:ssl \
	-d:ctTest -d:testing --hint"[XDeclaredButNotUsed]":off \
	-d:libcPath=libc \
	-d:builtWithNix \
	-d:ctEntrypoint \
	--dynlibOverride:"libsqlite3" \
	--dynlibOverride:"sqlite3" \
	--dynlibOverride:"pcre" \
	--dynlibOverride:"libzip" \
	--passL:"-Wl,-Bstatic -lsqlite3 -Wl,-Bdynamic" \
	--passL:"${APP_DIR}/lib/libpcre.so.1" \
	--passL:"${APP_DIR}/lib/libzip.so.5" \
	--nimcache:nimcache \
	--out:"${APP_DIR}/bin/db-backend-record" c ./src/ct/db_backend_record.nim

# ct-test: the ORC test runner, installed beside ct_unwrapped (CTC-3i).
# `ct test run` hands the run to it (src/ct_test/ct_test_delegate.nim) because
# the parallel runner is unsafe under the refc `ct` above. It links none of
# ct's native libraries; build_appimage.sh bundles its closure and wraps it
# with the bundled loader like every other binary in bin/. Its own nimcache:
# refc and ORC C output for the same modules must not share one.
nim \
	-d:release \
	--mm:orc --threads:on --hints:off --warnings:off \
	--debugInfo --lineDir:on \
	--boundChecks:on --stacktrace:on --linetrace:on \
	--nimcache:nimcache-ct-test \
	--out:"${APP_DIR}/bin/ct-test" c ./src/ct_test/ct_test.nim

# --passL:"-lsqlite3" \
#--passL:"${APPDIR}/lib/libcrypto.so.3" \
#--passL:"${APPDIR}/lib/libssl.so.3" \
# --passL:"${APP_DIR}/lib/libz.so.1" \

# this works    --passL:/nix/store/f6afb4jw9g5f94ixw0jn6cl0ah4liy35-sqlite-3.45.3/lib/libsqlite3.so.0 \

# TODO conditional for nixos?--passL:$LIBSQLITE3_PATH
#
# patchelf --set-rpath ${APP_DIR}/lib ${APP_DIR}/bin/ct

# -d:nimNoLentIterators is required for Nim 2.2: the index/ui frontend
# code captures cstring iterator values into async closures (see
# src/frontend/index/files.nim:541), which Nim 2.2's default lent-cstring
# iterators refuse with "cannot be captured as it would violate memory
# safety".  The product build already passes this flag (`CommonNimDefines`
# in repro.nim); the AppImage path needs it too.

# index.js
nim \
	--hints:on --warnings:off --sourcemap:on \
	-d:nimNoLentIterators \
	-d:ctIndex -d:chronicles_sinks=json \
	-d:nodejs --out:"${APP_DIR}/index.js" js src/frontend/index.nim
cp "${APP_DIR}/index.js" "${APP_DIR}/src/index.js"

nim \
	--hints:on --warnings:off --sourcemap:on \
	-d:nimNoLentIterators \
	-d:ctIndex -d:server -d:chronicles_sinks=json \
	-d:nodejs --out:"${APP_DIR}/server_index.js" js src/frontend/index.nim
cp "${APP_DIR}/server_index.js" "${APP_DIR}/src/server_index.js"

# content_id_worker.js: the main process's content-id worker thread
# (`src/frontend/index/content_id_worker.nim`), found beside index.js.
nim \
	--hints:on --warnings:off \
	-d:nimNoLentIterators \
	-d:ctIndex -d:chronicles_sinks=json \
	-d:nodejs --out:"${APP_DIR}/content_id_worker.js" js src/frontend/index/content_id_worker.nim
cp "${APP_DIR}/content_id_worker.js" "${APP_DIR}/src/content_id_worker.js"
cp src/frontend/index/codetracer_ui_mcp_server.mjs "${APP_DIR}/codetracer_ui_mcp_server.mjs"
cp src/frontend/index/codetracer_ui_mcp_server.mjs "${APP_DIR}/src/codetracer_ui_mcp_server.mjs"

# ui.js
nim \
	--hints:off --warnings:off \
	-d:nimNoLentIterators \
	-d:chronicles_enabled=off \
	-d:ctRenderer \
	--out:"${APP_DIR}/ui.js" js src/frontend/ui_js.nim
cp "${APP_DIR}/ui.js" "${APP_DIR}/src/ui.js"

# subwindow.js
nim \
	--hints:off --warnings:off \
	-d:nimNoLentIterators \
	-d:chronicles_enabled=off \
	-d:ctRenderer \
	--out:"${APP_DIR}/subwindow.js" js src/frontend/subwindow.nim
cp "${APP_DIR}/subwindow.js" "${APP_DIR}/src/subwindow.js"

popd

echo "==========="
