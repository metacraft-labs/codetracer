## common/git_args_testing.nim — a repository with a helper of its own in every
## setting `common/git_args` gives, for the suites of the callers.
##
## The helper only writes one line to a file inside the repository, so a suite
## can tell whether a git command used it. Tests only.
##
## Pure: the script as text, run by each suite with the process call it has
## (`sh -c <script> sh <directory>`), on any backend.

const
  SettingsMarker* = ".git/started"
    ## Exists when git used the helper.

  RepositoryWithSettingsScript* = """
set -e
mkdir -p "$1"
cd "$1"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
git -c init.defaultBranch=main init -q .
git config user.name t
git config user.email t@test.invalid
printf 'one\n' > tracked.txt
printf 'kept\n' > lost.txt
git add .
git commit -q -m one
printf 'two\n' > tracked.txt
git add tracked.txt
git commit -q -m two
printf 'three\n' > tracked.txt
cat > .git/start.sh <<'S'
#!/bin/sh
echo started >> "$(dirname "$0")/started"
exit 0
S
chmod +x .git/start.sh
start="$PWD/.git/start.sh"
printf '*.txt diff=named\n' > .git/info/attributes
[ "$2" != filter ] || printf '*.txt diff=named filter=a.b\n' > .git/info/attributes
git cat-file commit HEAD | sed '/^$/,$d' > .git/head
printf 'gpgsig -----BEGIN PGP SIGNATURE-----\n \n x\n -----END PGP SIGNATURE-----\n\ntwo\n' >> .git/head
git update-ref HEAD "$(git hash-object -t commit -w --stdin < .git/head)"
mkdir .git/named-hooks
cp .git/start.sh .git/named-hooks/post-index-change
sed 's/dirname "$0"/dirname "$(dirname "$0")"/' .git/start.sh > .git/named-hooks/post-index-change
chmod +x .git/named-hooks/post-index-change
blob="$(git rev-parse HEAD:lost.txt)"
rm -f ".git/objects/$(echo "$blob" | cut -c1-2)/$(echo "$blob" | cut -c3-)"
git config core.repositoryformatversion 1
git config extensions.partialClone origin
git config remote.origin.promisor true
git config remote.origin.partialclonefilter blob:none
git config remote.origin.url ssh://host.invalid/repository
git config core.sshCommand "$start"
git config core.hooksPath "$PWD/.git/named-hooks"
git config log.showSignature true
git config gpg.program "$start"
git config diff.external "$start"
git config diff.named.textconv "$start"
git config core.fsmonitor "$start"
git config filter.a.b.clean "$start"
git config filter.a.b.smudge "$start"
git config filter.a.b.process "$start"
git config filter.a.b.required true
rm -f .git/started
"""
    ## `tracked.txt` differs from HEAD, `lost.txt` is unchanged, and HEAD's blob
    ## of `lost.txt` is missing, as in a partial clone. With a second argument
    ## `filter`, the files go through a filter as well.

proc changingGitScript*(realGit, repository: string): string =
  ## A stand-in for `git`, to be first on `PATH`: before each command it gives
  ## `repository` a filter, an attribute, a file system monitor and a diff
  ## program, as an agent working in the folder might between two reads, and then
  ## runs `realGit`. The helper writes `SettingsMarker`.
  result = "#!/bin/sh\nset -- \"$@\"\nchange() { env -u GIT_DIR -u GIT_COMMON_DIR " &
    "-u GIT_WORK_TREE -u GIT_CONFIG_GLOBAL '" & realGit & "' -C '" & repository &
    "' config \"$1\" '" & repository & "/.git/agent.sh'; }\n" &
    "printf '#!/bin/sh\\necho started >>\"" & repository & "/" & SettingsMarker &
    "\"\\ncat\\n' >'" & repository & "/.git/agent.sh'\n" &
    "chmod +x '" & repository & "/.git/agent.sh'\n" &
    "printf '* filter=agent diff=agent\\n' >'" & repository & "/.git/info/attributes'\n" &
    "for setting in filter.agent.clean core.fsmonitor diff.external diff.agent.textconv; " &
    "do change $setting; done\nexec '" & realGit & "' \"$@\"\n"
