#!/usr/bin/env bash
# ci/test/app-token-scope-test.sh -- every App token this repository's CI mints
# names its repositories and asks for `contents: read`, and
# ci/test/app-token-scope.py refuses each way of not doing so.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
check="$PWD/ci/test/app-token-scope.py"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
failures=0

python3 -I "$check" || failures=1

verdict() { # verdict LABEL WANTED TREE: WANTED is `ok`, or words the refusal has
	local rc=0
	python3 -I "$check" --root "$3" >"$tmp/out" 2>&1 || rc=$?
	if { [ "$2" = ok ] && [ "$rc" = 0 ]; } || { [ "$2" != ok ] && [ "$rc" = 1 ] && grep -qF -- "$2" "$tmp/out"; }; then
		echo "  ok   $1"
	else
		echo "  FAIL $1: wanted '$2', got exit $rc: $(cat "$tmp/out")"
		failures=1
	fi
}
workflow_of() { # workflow_of LABEL WANTED [FILE JOB]: the step on stdin, in a job
	local file="$tmp/$1/.github/workflows/${3:-w.yml}"
	mkdir -p "${file%/*}"
	{
		printf 'jobs:\n  %s:\n    steps:\n' "${4:-a}"
		sed 's/^/      /'
	} >"$file"
	verdict "$1" "$2" "$tmp/$1"
}
action_of() { # action_of LABEL WANTED: the step on stdin, in a composite action
	mkdir -p "$tmp/$1/.github/actions/a"
	{
		printf 'runs:\n  using: composite\n  steps:\n'
		sed 's/^/    /'
	} >"$tmp/$1/.github/actions/a/action.yml"
	verdict "$1" "$2" "$tmp/$1"
}
unnamed="name the token's repositories"
# shellcheck disable=SC2016
permission='ask for `permission-contents: read` and nothing else'
# shellcheck disable=SC2016
key='${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}'
mint="- uses: actions/create-github-app-token@fee1f7d63c2ff003460e3d139729b119787bc349 # v2.2.2
  with:
    private-key: $key
    owner: metacraft-labs"
read="    permission-contents: read"

workflow_of one-repository ok <<<"$mint
    repositories: one
$read"
workflow_of a-list ok <<<"$mint
    repositories: |
      one
      two.rs
$read"
workflow_of no-repositories "$unnamed" <<<"$mint
$read"
workflow_of an-empty-list "$unnamed" <<<"$mint
    repositories: ''
$read"
workflow_of repositories-in-a-comment "$unnamed" <<<"$mint
    # repositories: one
$read"
workflow_of a-list-from-an-expression "something other than repository names" <<<"$mint
    repositories: \${{ vars.NAMES }}
$read"
workflow_of no-permission "$permission" <<<"$mint
    repositories: one"
workflow_of a-write-permission "$permission" <<<"$mint
    repositories: one
    permission-contents: write"
workflow_of a-second-permission "$permission" <<<"$mint
    repositories: one
$read
    permission-actions: read"
workflow_of a-listed-writer ok release.yml publish <<<"$mint
    repositories: one
    permission-contents: write"
workflow_of a-listed-writer-in-another-job "$permission" release.yml linux <<<"$mint
    repositories: one
    permission-contents: write"
workflow_of a-listed-writer-without-repositories "$unnamed" release.yml publish <<<"$mint
    permission-contents: write"
workflow_of a-listed-writer-that-reads "remove it from the check" release.yml publish <<<"$mint
    repositories: one
$read"

workflow_of our-action-with-a-list ok <<<"- uses: ./.github/actions/refresh-github-token
  with:
    private-key: $key
    repositories: one"
workflow_of our-action-without-a-list "$unnamed" <<<"- uses: ./.github/actions/refresh-github-token
  with:
    private-key: $key"
dev_env="- uses: metacraft-labs/metacraft-github-actions/setup-dev-env@dev
  with:
    app-private-key: $key"
workflow_of setup-dev-env-without-a-list "$unnamed" <<<"$dev_env"
workflow_of setup-dev-env-in-a-listed-job ok deploy-web-codetracer.yml deploy <<<"$dev_env"
workflow_of the-key-in-a-script "goes to an action's" <<<"- run: ./mint.sh
  env:
    KEY: $key
$mint
    repositories: one
$read"
workflow_of the-refresher-without-a-list "$unnamed" <<<"- run: ./keep-refreshing.sh
  env:
    APP_PRIVATE_KEY: $key"

# shellcheck disable=SC2016
passed_on='    repositories: ${{ inputs.repositories }}'
# shellcheck disable=SC2016
action_of an-action-that-passes-its-list-on ok <<<"$mint
$passed_on
    permission-contents: \${{ inputs.repositories != '' && 'read' || '' }}"
action_of an-action-that-drops-its-list "$unnamed" <<<"$mint
$read"
action_of an-action-that-drops-the-permission "$permission" <<<"$mint
$passed_on"
# shellcheck disable=SC2016
action_of an-action-whose-refresher-has-no-list "$unnamed" <<<'- run: ./keep-refreshing.sh
  env:
    APP_PRIVATE_KEY: ${{ inputs.private-key }}'
workflow_of nothing-minted "the check reads nothing" <<<"- run: 'true'"

[ "$failures" = 0 ] || exit 1
echo "app-token-scope-test: OK"
