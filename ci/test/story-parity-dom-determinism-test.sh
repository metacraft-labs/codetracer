#!/usr/bin/env bash
# story-parity-dom-determinism-test.sh -- the story-parity harness's DOM arm
# draws the same bytes every time, whatever fontconfig the runner has.
#
# The DOM arm is the reference every other renderer is held to
# (scripts/story-parity.sh), so a capture that moves by itself moves every
# floor with it. Two things moved it:
#
#   - the runner's fontconfig: Chromium asks it how to rasterize each face,
#     and an ephemeral runner with no /etc/fonts hinted every glyph fully
#     where the persistent NixOS runner hinted slightly, so every 1x capture
#     differed between the two (runs 46241442140 and 46252125469);
#   - the raster itself: consecutive captures of one story on one host
#     differed by a few pixels of 1/255 (Chromium's tiled raster, partial
#     raster and its color profile).
#
# This runs the harness's DOM arm (`--arms dom`) on one story at 1x and at
# 2x, three times under one ambient fontconfig and once more under another
# whose rendering choices are the opposite, and requires every capture of a
# size to be byte-identical.
#
# Needs the dev shell, the app's built stylesheets and StoryBook's component
# bundle, as `scripts/story-parity.sh` does; STORY_PARITY_BUILD_TREE and
# STORY_PARITY_REUSE_COMPONENTS pass through to it. Exit 0 when every capture
# of a size is identical, 1 otherwise, 2 when the harness could not run.
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo" || exit 2

story="panel/event-log/populated|Event Log"
sizes="1600x1000,1600x1000@2"
work="${STORY_PARITY_DETERMINISM_OUT:-$repo/build/story-parity-determinism}"
rm -rf "$work"
mkdir -p "$work/ambient" "$work/captures"
echo "$story" >"$work/stories.txt"

# Two ambient fontconfigs that disagree on every rendering choice the DOM arm
# depends on, over the same nix fonts. Without the harness's own fontconfig,
# the first draws full hinting with RGB subpixel colour, the second no
# hinting and grayscale.
font_dirs=""
IFS=: read -r -a data_dirs <<<"${XDG_DATA_DIRS:-}"
for d in "${data_dirs[@]}"; do
	[[ $d == /nix/store/* && -d $d/fonts ]] && font_dirs+="<dir>$d/fonts</dir>"
done
[ -n "$font_dirs" ] || {
	echo "determinism: no nix store path on XDG_DATA_DIRS has share/fonts (run inside the dev shell)" >&2
	exit 2
}
ambient() {
	cat >"$work/ambient/$1.conf" <<EOF
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  $font_dirs
  <cachedir>$work/ambient/cache-$1</cachedir>
  <match target="font">
    <edit name="hinting" mode="assign"><bool>$2</bool></edit>
    <edit name="hintstyle" mode="assign"><const>$3</const></edit>
    <edit name="rgba" mode="assign"><const>$4</const></edit>
    <edit name="antialias" mode="assign"><bool>true</bool></edit>
  </match>
</fontconfig>
EOF
}
ambient full true hintfull rgb
ambient none false hintnone none

runs=("full" "full" "full" "none")
for i in "${!runs[@]}"; do
	fc="${runs[$i]}"
	run=$((i + 1))
	echo "==> run $run: ambient fontconfig '$fc'"
	# After the first run the stylesheets and the component bundle are built:
	# the later runs reuse them rather than build them again.
	reuse=()
	[ "$run" -gt 1 ] && reuse=(STORY_PARITY_REUSE_COMPONENTS=1 STORY_PARITY_SKIP_STYLES=1)
	if ! env "${reuse[@]}" FONTCONFIG_FILE="$work/ambient/$fc.conf" bash scripts/story-parity.sh --arms dom \
		--stories "$work/stories.txt" --sizes "$sizes" --out "$work/harness" >"$work/run$run.log" 2>&1; then
		# The harness exits 1 for a floor it cannot check (no floor for a
		# DOM-only arm); only a capture it did not write is a failure here.
		:
	fi
	grep '==> fonts' "$work/run$run.log" | sed 's/^/   /' | head -3
	IFS=, read -r -a size_list <<<"$sizes"
	for size in "${size_list[@]}"; do
		png="$work/harness/panel_event-log_populated/$size/dom.png"
		if [ ! -f "$png" ]; then
			echo "determinism: run $run wrote no $size capture (log: $work/run$run.log)" >&2
			tail -20 "$work/run$run.log" >&2
			exit 2
		fi
		mkdir -p "$work/captures/$size"
		mv "$png" "$work/captures/$size/run$run-$fc.png"
	done
done

failed=0
IFS=, read -r -a size_list <<<"$sizes"
for size in "${size_list[@]}"; do
	echo "==> $size"
	(cd "$work/captures/$size" && sha256sum ./*.png | sed 's/^/   /')
	distinct="$(cd "$work/captures/$size" && sha256sum ./*.png | cut -d' ' -f1 | sort -u | wc -l)"
	if [ "$distinct" -eq 1 ]; then
		echo "   ok: ${#runs[@]} captures, one image"
	else
		echo "   FAIL: ${#runs[@]} captures, $distinct different images"
		failed=1
	fi
done
exit "$failed"
