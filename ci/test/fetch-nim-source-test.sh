#!/usr/bin/env bash
# ci/test/fetch-nim-source-test.sh -- ci/fetch-nim-source.sh asks Nix for the
# source by name, hash and GitHub address and never fails a job, and every
# job that sets up Nix through setup-dev-env runs it before it enters a dev
# shell, itself or through a shared action. A fake `nix` records its arguments.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
failures=0
check() { # LABEL COMMAND...
	local label="$1"
	shift
	if "$@"; then echo "  ok   $label"; else
		echo "  FAIL $label"
		failures=1
	fi
}
mkdir "$tmp/bin"
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >"$FAKE/args"\nexit "$FAKE_RC"\n' >"$tmp/bin/nix"
chmod +x "$tmp/bin/nix"

run_with() { # NIX_EXIT_CODE
	FAKE="$tmp" FAKE_RC="$1" PATH="$tmp/bin:$PATH" bash ci/fetch-nim-source.sh >"$tmp/out" 2>&1
}
says() { grep -qF -- "$1" "$tmp/out"; }
silent() { [ ! -s "$tmp/out" ]; }
after() { [ "$(grep -xF -A1 -- "$1" "$tmp/args" | tail -n 1)" = "$2" ]; }
last_arg() { [ "$(tail -n 1 "$tmp/args")" = "$1" ]; }

check "a fetch that works" run_with 0
check "says nothing then" silent
check "stores the file under the name the toolchains use" after --name nim-2.2.8.tar.xz
check "names the hash" after --expected-hash "sha256-EUGRr6CDxQWdy+XOiNvk9CVCz/BOLDAXZo7kOLwLjPw="
check "asks GitHub" last_arg "https://github.com/nim-lang/website/releases/download/downloads/nim-2.2.8.tar.xz"
check "a fetch that fails does not fail the job" run_with 1
check "and is reported" says "::warning::nim-2.2.8.tar.xz was not fetched in advance"

runs_it() { grep -qE 'ci/fetch-nim-source\.sh"?(;|$)' <<<"$(grep -v '^ *#' "$1")"; }
for action in setup-nix setup-db-backend-siblings provision-repro-lock-siblings; do
	check "the $action action runs it" runs_it ".github/actions/$action/action.yml"
done
# Job by job: `JOB ok` or `JOB missing` for each job that sets up Nix through
# setup-dev-env (the other env flavours install none). The step after the
# set-up may be another one, so what counts is that no step that enters a dev
# shell comes before the fetch.
jobs_of() { # WORKFLOW
	awk '
		# A shell entered on this line, and not only named inside a string.
		function enters_shell(line, head) {
			if (line ~ /echo /) return 0
			if (!match(line, /(^|[ (])nix (develop|build) /)) return 0
			head = substr(line, 1, RSTART)
			return gsub(/"/, "", head) % 2 == 0
		}
		function verdict() { if (job != "" && nix && flavor) print job, (state == "fetched" ? "ok" : "missing") }
		/^jobs:/ { in_jobs = 1; next }
		!in_jobs || /^ *#/ { next }
		/^  [A-Za-z0-9_-]+:$/ { verdict(); job = $1; nix = flavor = 0; state = ""; next }
		/metacraft-github-actions\/setup-dev-env@/ { nix = 1 }
		/^ +env-flavor: nix$/ { flavor = 1 }
		state == "" && (/ci\/fetch-nim-source\.sh(;|$)/ || /uses: \.\/\.[a-z-]+(\/actions)?\/(setup-nix|setup-db-backend-siblings|provision-repro-lock-siblings)$/) { state = "fetched" }
		state == "" && enters_shell($0) { state = "too late" }
		END { verdict() }
	' "$1"
}
seen=0
for workflow in .github/workflows/*.yml; do
	while read -r job verdict; do
		seen=$((seen + 1))
		check "$workflow ${job%:}" [ "$verdict" = ok ]
	done < <(jobs_of "$workflow")
done
check "jobs were found" [ "$seen" -gt 0 ]

[ "$failures" = 0 ] || exit 1
echo "fetch-nim-source-test: OK ($seen jobs)"
