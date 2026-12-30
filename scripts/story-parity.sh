#!/usr/bin/env bash
# story-parity.sh -- the story-parity harness: the same declared story, drawn
# by every renderer at the same size, compared pixel by pixel with the DOM
# arm (CodeTracer's own Electron).
#
#   just story-parity [--arms dom,zgui] [--sizes 1600x1000,1100x760,1920x1080,1600x1000@2]
#                     [--stories <file>] [--out <dir>] [--check] [--update-floors]
#                     [--rebaseline-reference <sha>]
#
# A story is `<kind>/<surface>/<fixture>[|<title>]`, one per line of the
# stories file (default tools/story-parity/stories.txt); `#` starts a comment.
# For every story and size:
#   - the DOM arm (tools/story-parity/capture-dom.mjs) draws it in Electron
#     under the app's stylesheets, through StoryBook's own `renderSurface`,
#     and writes the panes' rectangles;
#   - each other arm draws it with its own renderer: zgui through
#     `codetracer-zgui-story` (src/frontend/zgui/story_host.nim);
#   - tools/story-parity/story_diff.nim compares each arm's PNG with the DOM
#     arm's: differing pixels overall and per pane, how far off, FLIP mean.
# Everything lands in <out> (default build/story-parity): the PNGs, a heat
# map per comparison, one JSON per comparison and report.json / report.md.
#
# --check holds the result to src/tests/visual/story-parity-floors.json: for
# every arm, story and size there, the differing pixels may not exceed the
# floor. A floor only falls: --update-floors writes the new, lower counts
# (and refuses to raise one). Exit 0 when every comparison is within its
# floor, 1 otherwise, 2 when the harness itself could not run.
#
# --rebaseline-reference <sha> (implies --update-floors) is the one way a
# floor rises: when commit <sha> changed what the DOM arm draws. A floor is
# raised only where the arm's capture is byte-identical (SHA-256) to the one
# that set the floor, which proves the arm did not change; any other rise is
# refused and nothing is written. The sha is recorded in the floors file.
#
# Needs the dev shell and isonim-zgui beside this checkout. It builds the
# app's stylesheets and public resources into src/build-debug-repro itself
# (STORY_PARITY_BUILD_TREE names a tree built elsewhere instead).
# On Linux without a display it starts its own Xvfb, and zgui draws with
# Mesa's software Vulkan driver.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
workspace="$(dirname "$repo")"
cd "$repo"

arms="dom,zgui"
sizes="1600x1000,1100x760,1920x1080,1600x1000@2"
stories="$repo/tools/story-parity/stories.txt"
out="$repo/build/story-parity"
floors="$repo/src/tests/visual/story-parity-floors.json"
check=0
update=0
rebaseline=""
while [ $# -gt 0 ]; do
	case "$1" in
	--arms)
		arms="$2"
		shift
		;;
	--sizes)
		sizes="$2"
		shift
		;;
	--stories)
		stories="$2"
		shift
		;;
	--out)
		out="$2"
		shift
		;;
	--check) check=1 ;;
	--update-floors) update=1 ;;
	--rebaseline-reference)
		update=1
		rebaseline="$2"
		shift
		;;
	*)
		echo "story-parity: unknown argument $1" >&2
		exit 2
		;;
	esac
	shift
done

die() {
	echo "story-parity: $*" >&2
	exit 2
}
build_tree="${STORY_PARITY_BUILD_TREE:-$repo/src/build-debug-repro}"
if [ -z "${STORY_PARITY_BUILD_TREE:-}" ] && [ "${STORY_PARITY_SKIP_STYLES:-0}" != 1 ]; then
	# The app's stylesheets and the public resources they reference (fonts,
	# icons), built from this checkout through repro.nim's targets, so a
	# harness run after a `.styl` edit draws the edited CSS in both arms.
	echo "==> the app's stylesheets and public resources"
	for target in frontend-styles frontend-public-resources; do
		CODETRACER_CONFIG=debug CODETRACER_REPROBUILD_COMMAND=build \
			CODETRACER_REPROBUILD_PARTIAL=1 CODETRACER_REPROBUILD_TARGET=".#$target" \
			bash scripts/build-once.sh
	done
fi
[ -f "$build_tree/frontend/styles/default_dark_theme_electron.css" ] ||
	die "$build_tree has no built styles"
mkdir -p "$out/bin" "$out/www"

# --- the tools --------------------------------------------------------------
echo "==> story_diff"
nim c --hints:off -d:release --path:"$workspace/codetracer-image-diff/src" \
	--nimcache:"$out/nimcache/story_diff" -o:"$out/bin/story_diff" \
	tools/story-parity/story_diff.nim

if [[ ",$arms," == *",dom,"* ]]; then
	echo "==> the DOM arm's static tree"
	[ -f storybook/dist/components.js ] && [ "${STORY_PARITY_REUSE_COMPONENTS:-0}" = 1 ] ||
		just build-storybook-components
	www="$out/www"
	rm -rf "$www"
	mkdir -p "$www/codetracer-storybook" "$www/libs"
	ln -s "$repo/storybook/dist/components.js" "$www/codetracer-storybook/components.js"
	ln -s "$repo/storybook/stories/lib" "$www/codetracer-storybook/lib"
	ln -s "$build_tree/frontend" "$www/frontend"
	ln -s "$build_tree/public" "$www/public"
	ln -s "$repo/libs/codetracer-design-system" "$www/libs/codetracer-design-system"
fi

if [[ ",$arms," == *",zgui,"* ]]; then
	echo "==> codetracer-zgui-story"
	zgui_rust="$workspace/isonim-zgui/rust"
	[ -f "$zgui_rust/Cargo.toml" ] || die "isonim-zgui is not checked out beside this repository"
	# The same flags `just build-zgui` builds the shim with, so a tree that
	# lane already built is reused rather than rebuilt.
	if [ -n "${CODETRACER_GPUI_RUNTIME_LIB_PATH:-}" ]; then
		export RUSTFLAGS="${RUSTFLAGS:-} -C link-arg=-Wl,-rpath,${CODETRACER_GPUI_RUNTIME_LIB_PATH}"
	fi
	quietly="$repo/ci/lib/build-quietly.sh"
	(cd "$zgui_rust" && "$quietly" "the zgui shim" cargo build --release --locked)
	target="${CARGO_TARGET_DIR:-$zgui_rust/target}"
	shim="$target/release/libzgui_nim_shim.so"
	[ -e "$shim" ] || shim="$target/release/libzgui_nim_shim.dylib"
	"$quietly" codetracer-zgui-story nim c --hints:off --mm:orc -d:release --path:src/frontend/viewmodel \
		-d:zguiShimPath="$shim" --nimcache:"$out/nimcache/zgui-story" \
		-o:"$out/bin/codetracer-zgui-story" src/frontend/zgui/story_host.nim
	# The shim links the windowing and font libraries the dev shell's GPUI
	# runtime set provides (`just build-zgui` bakes them in as an rpath).
	shim_dir="$(dirname "$shim")"
	export LD_LIBRARY_PATH="$shim_dir${CODETRACER_GPUI_RUNTIME_LIB_PATH:+:$CODETRACER_GPUI_RUNTIME_LIB_PATH}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
	if [ "$(uname -s)" = Linux ] && [ -z "${VK_ICD_FILENAMES:-}" ]; then
		IFS=: read -r -a dirs <<<"${CODETRACER_GPUI_RUNTIME_LIB_PATH:-}:/run/opengl-driver/lib"
		for d in "${dirs[@]}"; do
			icd="${d%/lib}/share/vulkan/icd.d/lvp_icd.$(uname -m).json"
			if [ -f "$icd" ]; then
				export VK_ICD_FILENAMES="$icd"
				break
			fi
		done
		export ZGUI_BACKENDS="${ZGUI_BACKENDS:-vulkan}"
	fi
fi

if [ "$(uname -s)" = Linux ] && [ -z "${DISPLAY:-}" ] && [[ ",$arms," == *",dom,"* ]]; then
	. "$repo/scripts/lib/own-xvfb.sh"
	trap 'own_xvfb_stop' EXIT
	own_xvfb_start -screen 0 4000x2400x24 -dpi 96 -nolisten tcp || die "Xvfb did not start"
	echo "==> display: own Xvfb ${DISPLAY:-} at 96 dpi"
elif [[ ",$arms," == *",dom,"* ]]; then
	echo "==> display: inherited DISPLAY=${DISPLAY:-} (no own Xvfb)"
fi
# The DOM arm's fontconfig: the repository's (tools/story-parity/fonts.conf),
# never the runner's. Chromium asks fontconfig how to rasterize each face, and
# a runner's own configuration decided the hinting of every 1x capture (an
# ephemeral runner with no /etc/fonts hinted fully, a NixOS one slightly). The
# fonts are the share/fonts of every nix store path on XDG_DATA_DIRS -- the dev
# shell's closure -- and the cache lives under $out. Only the DOM arm's
# Electron is given it (dom_env below).
# Absolute: fontconfig resolves a relative <cachedir> against its own
# working directory, and the harness's callers pass --out relative to theirs.
mkdir -p "$out"
out="$(cd "$out" && pwd)"
dom_fontconfig="$out/fontconfig/fonts.conf"
if [[ ",$arms," == *",dom,"* ]]; then
	mkdir -p "$out/fontconfig/cache"
	font_dirs=""
	IFS=: read -r -a data_dirs <<<"${XDG_DATA_DIRS:-}"
	for d in "${data_dirs[@]}"; do
		[[ $d == /nix/store/* && -d $d/fonts ]] || continue
		[[ $font_dirs == *"<dir>$d/fonts</dir>"* ]] || font_dirs+="<dir>$d/fonts</dir>"
	done
	[ -n "$font_dirs" ] || die "no nix store path on XDG_DATA_DIRS has share/fonts (run inside the dev shell)"
	sed -e "s|<!-- @FONT_DIRS@ -->|$font_dirs|" \
		-e "s|<!-- @CACHE_DIR@ -->|<cachedir>$out/fontconfig/cache</cachedir>|" \
		tools/story-parity/fonts.conf >"$dom_fontconfig"
	# What the DOM arm draws with, so a capture that differs between runners
	# can be traced to it (each capture also logs its computed font sizes).
	# `:family=` because fontconfig reads a bare `sans-serif` as family `sans`
	# at size `serif`, which named an arbitrary face on a runner with no
	# alias for `sans`.
	if command -v fc-match >/dev/null 2>&1; then
		echo "==> fonts: FONTCONFIG_FILE=$dom_fontconfig dirs=$(echo "$font_dirs" | sed 's|</dir><dir>| |g; s|</\?dir>||g')"
		echo "==> fonts: sans=$(FONTCONFIG_FILE=$dom_fontconfig fc-match :family=sans-serif 2>/dev/null)" \
			"monospace=$(FONTCONFIG_FILE=$dom_fontconfig fc-match :family=monospace 2>/dev/null)"
		echo "==> fonts: $(FONTCONFIG_FILE=$dom_fontconfig fc-match -v :family=sans-serif 2>/dev/null |
			grep -E '^\s+(antialias|hinting|hintstyle|autohint|rgba|lcdfilter|embeddedbitmap):' |
			sed 's/^\s*//; s/(.*)$//' | tr -s ' \n' ' ')"
	fi
fi
# The environment of the DOM arm's Electron: the repository's fontconfig.
dom_env=(env "FONTCONFIG_FILE=$dom_fontconfig")

# --- the captures -----------------------------------------------------------
results="$out/results.jsonl"
: >"$results"
failed=0
IFS=, read -r -a size_list <<<"$sizes"
IFS=, read -r -a arm_list <<<"$arms"
while IFS= read -r line || [ -n "$line" ]; do
	line="${line%%#*}"
	line="${line%"${line##*[![:space:]]}"}"
	[ -n "$line" ] || continue
	story="${line%%|*}"
	title=""
	[[ $line == *"|"* ]] && title="${line#*|}"
	slug="$(echo "$story" | tr '/' '_')"
	for size in "${size_list[@]}"; do
		dims="${size%@*}"
		scale=1
		[[ $size == *@* ]] && scale="${size#*@}"
		w="${dims%x*}"
		h="${dims#*x}"
		dir="$out/$slug/$size"
		mkdir -p "$dir"
		echo "==> $story at $size"
		# The default debugging layout is drawn in a frame of the app's
		# window; the DOM arm also holds that frame to the app's caption bar
		# and tabs (tools/story-parity/app-chrome.mjs), so the reference the
		# other arms chase is what the app draws.
		assert=()
		[[ $story == layout/default-debug/* ]] && assert=(--assert app-chrome)
		if ! "${dom_env[@]}" node tools/story-parity/capture-dom.mjs --www "$out/www" --story "$story" \
			--title "$title" --width "$w" --height "$h" --scale "$scale" "${assert[@]}" \
			--out "$dir/dom.png" --regions "$dir/regions.json" >"$dir/dom.log" 2>&1; then
			echo "   the DOM arm failed (log: $dir/dom.log)" >&2
			cat "$dir/dom.log" >&2
			failed=1
			continue
		fi
		grep '^environment:' "$dir/dom.log" | sed 's/^/   /' || true
		for arm in "${arm_list[@]}"; do
			[ "$arm" = dom ] && continue
			case "$arm" in
			zgui)
				# No ZGUI_TEXT_AA override: on a display that states no subpixel
				# layout zgui now draws grayscale text by default, as Chromium does.
				"$out/bin/codetracer-zgui-story" --story="$story" --title="$title" \
					--width="$w" --height="$h" --scale="$scale" \
					--build-root="$build_tree" --out="$dir/zgui.png" >"$dir/zgui.log" 2>&1 || {
					echo "   the zgui arm failed (log: $dir/zgui.log)" >&2
					cat "$dir/zgui.log" >&2
					failed=1
					continue
				}
				;;
			*) die "no arm $arm" ;;
			esac
			"$out/bin/story_diff" "$dir/dom.png" "$dir/$arm.png" --regions="$dir/regions.json" \
				--json="$dir/$arm.diff.json" --heat="$dir/$arm.heat.png" | sed 's/^/   /' || true
			node -e '
				const [file, png, arm, story, size] = process.argv.slice(1);
				const fs = require("fs");
				const d = JSON.parse(fs.readFileSync(file, "utf8"));
				const armSha256 = require("crypto").createHash("sha256").update(fs.readFileSync(png)).digest("hex");
				console.log(JSON.stringify({ arm, story, size, armSha256, ...d }));
			' "$dir/$arm.diff.json" "$dir/$arm.png" "$arm" "$story" "$size" >>"$results"
		done
	done
done <"$stories"

# --- the report and the floors ---------------------------------------------
report_flags=()
[ "$check" = 1 ] && report_flags+=(--check)
[ "$update" = 1 ] && report_flags+=(--update)
[ -n "$rebaseline" ] && report_flags+=(--rebaseline-reference "$rebaseline")
node "$repo/tools/story-parity/report.mjs" --results "$results" --out "$out" \
	--floors "$floors" "${report_flags[@]}" || failed=1
exit "$failed"
