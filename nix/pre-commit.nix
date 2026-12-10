{
  pkgs,
  rustPkgs ? null,
}:
{
  # Exclude third-party and generated files from all hooks
  excludes = [
    "^src/public/third_party/"
    "^node-packages/"
    "^libs/" # Git submodules
    "^src/db-backend/Cargo\\.lock$"
    "\\.min\\.js$"
    "\\.min\\.css$"

    # THE UNICODE CORPUS, where the bytes ARE the fixture.
    #
    # Nine classes of text chosen because they break naive editors, and three
    # of the nine are made of exactly what a whitespace hook removes: class 8
    # is tabs, class 9 is ASCII control codes, and class 6 is line
    # terminators. `trim-trailing-whitespace` was measured against it on
    # 2026-09-18 and rewrote FIVE of the eighteen documents, deleting 44
    # bytes: c8-tabs-short (-6), c9-ascii-control-short (-1),
    # c9-ascii-control-long (-13), c1-zwj-long (-9), c2-combining-long (-15).
    #
    # `.gitattributes` already marks the directory `-text`, and that is a
    # different guard for a different attacker: `-text` stops GIT translating
    # line endings on checkout and check-in, and stops nothing a hook does to
    # the working tree. The corpus needs both, and a reader who sees one is
    # likely to assume it covers the other.
    #
    # The suite would have caught the damage -- `manifest.tsv` is asserted per
    # document against a fresh measurement, so the next run goes red naming
    # the file -- which makes this a loud failure rather than a silent one.
    # It is still the wrong place to find out: the hook fires on the commit
    # that ADDS the corpus, so the bytes a reviewer approves and the bytes
    # that land would differ, and the red would arrive attributed to whoever
    # touched the suite next.
    "^src/frontend/viewmodel/tests/corpus/unicode/"

    # PLAT-36's VIM-CONFIGURATION CORPUS, where the bytes are UPSTREAM's.
    #
    # Eighteen published `.vimrc` files pinned by SHA-256 in
    # `provenance.tsv`, whose digests `fetch-corpus.py --digests` checks
    # offline and `--verify` re-downloads. A whitespace hook does not merely
    # edit a fixture here — it makes the committed bytes differ from the
    # upstream commit they claim to be, which is the whole of the corpus's
    # reproducibility claim.
    #
    # MEASURED, 2026-09-22, not assumed: with the corpus copied aside and the
    # two fixers run over it, `trim-trailing-whitespace` and
    # `end-of-file-fixer` between them rewrite THREE of the eighteen and
    # delete 52 bytes — v16-amix-extended (-7), v17-amix-filetypes (-11),
    # v18-spf13-vimrc (-34). It was found the way the Unicode corpus's entry
    # above predicts it would be: on the run of `prek run --files` over the
    # commit that ADDS the corpus.
    #
    # `.gitattributes` in that directory already marks it `-text -diff`, and
    # that is a different guard for a different attacker — see the paragraph
    # above. The corpus needs both.
    "^src/frontend/viewmodel/tests/corpus/vimrc/.*\\.vim$"

    # PLAT-47'S LEXER SAMPLES, where the bytes are compared against a capture.
    #
    # Each `sample.<ext>` is lexer INPUT, not a program: it is never run, and
    # its mixed quoting and spacing are there to exercise token rules.
    # `src/tests/visual/answers/plat47-monaco-lexers.electron.json` holds the
    # desktop Monaco's tokens for every line of every sample, and
    # `src/frontend/tui/tests/test_plat47_monaco_lexers.nim` checks the line
    # count and then the token type and colour at every character offset of
    # the file on disk against it. A formatter that touches a sample makes
    # the file disagree with the capture.
    #
    # MEASURED, 2026-10-22: shfmt (`-w -l -ln auto -s`, 3.12.0) rewrote
    # `sample.sh`. It changed the indentation, split `local level="$1"; shift`
    # into two lines and removed quotes inside `[[ ]]`, so the line count and
    # most column offsets moved. The way to change a sample is to edit it and
    # recapture (`just plat47-capture-electron`), not to let a hook rewrite it.
    "^src/frontend/tui/tests/fixtures/monaco_lexers/"

    # A VENDORED COPY, and byte-identity IS the contract.
    #
    # tools/check-test-assertions.sh is a byte-for-byte copy of
    # codetracer-pm/tools/check-test-assertions.sh. The lint can run without
    # siblings; ci/test/test-assertion-baseline.sh requires the canonical copy
    # and compares the two by sha256 in lint-nim, whose job provisions that
    # checkout. The editable original, the one with a self-test, lives there.
    #
    # shfmt would reformat 77 lines of it on the first commit that touches its
    # mode, breaking that sha256 against an upstream nobody had changed and
    # turning the drift check into noise about whitespace. Formatting hooks
    # must not have opinions about a file this repository does not own.
    "^tools/check-test-assertions\\.sh$"

    # THE TUI'S COMMITTED TERMASSERT SNAPSHOTS, where the bytes are a screen.
    #
    # `plaintext.txt` is TermAssert's `renderPlain` of a terminal: a blank
    # row is kept as the row's width in spaces and the file ends without a
    # newline, and the suites compare the file byte for byte with a fresh
    # render (`styledSnapshotDiffs`). MEASURED, 2026-11-09, on the 236
    # snapshots of `test_ctf_p1b_tui_views_cover_web_states`: with the
    # directory copied aside, `trim-trailing-whitespace` and
    # `end-of-file-fixer` rewrote ALL 236 `plaintext.txt` files (none of the
    # `styles.txt`), so every snapshot would have failed on the commit that
    # adds it. Re-record them with `SNAP_RECORD=1`, never through a hook.
    "^src/frontend/tui/tests/snapshots/"
  ];

  hooks = {
    # THE LOCAL GATE, AND WHAT EACH CHECK IN IT COSTS.
    #
    # A commit runs the hooks below on its staged files; a push runs the ones
    # in the `pre-push` stage over the pushed range (pre-commit diffs the
    # remote's sha against the local one). Together they are kept to a few
    # minutes on a warm checkout: full suites, whole-tree sweeps and the other
    # long checks run in CI, never as a precondition of a commit or a push.
    #
    # So that the cost is decided where the check is, every hook records its
    # measured duration in its own `description` -- a git-hooks.nix option that
    # is metadata only and is not rendered into the generated config -- as
    #
    #   measured: <warm> warm[, <cold> cold[ (<note>)]]; <what ran>; <host>, <date>, at <commit>
    #
    # ci/test/pre-commit-hook-inventory-test.sh fails a hook with no record, a
    # record in any other form, and a total of the warm figures over five
    # minutes. The total is an upper bound: a figure measured for several hooks
    # at once is counted for each of them, as the Rust hooks' joint one is
    # below. Re-measure a hook when you change what it runs:
    # `pre-commit run <id> --files <file> --verbose` prints its duration.

    # LINT-NIM'S FAST GATES, AT PUSH TIME.
    #
    # Without this hook, a ViewModel module importing a view was committed and
    # pushed with only trim-trailing-whitespace and check-added-large-files
    # run, and only the `lint-nim` CI job could refuse it. `--fast` runs the
    # stage's source scans that need no compiler, sibling or network and are
    # green on `agents` (the list and each one's cost are in ci/lint/nim.sh,
    # LINT_NIM_FAST_GATES); the contract suites and the slow scans stay in CI.
    #
    # It reads src/ and its own machinery under ci/, so a push touching
    # neither skips it. It is passed no file names: the gates scan the whole
    # tree, and nim.sh refuses arguments it does not know. The `cd` is the one
    # the Rust hooks below explain.
    lint-nim-fast = {
      enable = true;
      name = "lint-nim fast gates";
      description = "measured: 12.6 s warm; ci/lint/nim.sh --fast over the whole tree through the pre-push stage, the median of three runs (12.2 to 13.3 s, and the scans keep no cache, so there is no separate cold cost), with the fast mode applied to the commit named; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
      entry = "bash -c 'cd \"$(git rev-parse --show-toplevel)\" && exec bash ci/lint/nim.sh --fast'";
      language = "system";
      files = "^(src|ci)/";
      pass_filenames = false;
      stages = [ "pre-push" ];
    };

    # Rust hooks — these always operate on `src/db-backend/Cargo.toml`
    # regardless of which nested .pre-commit-config.yaml symlink prek
    # is processing.  Without the cd-to-repo-root prefix, prek invokes
    # the hooks from each nested directory's cwd (e.g. src/db-backend
    # itself), and `--manifest-path src/db-backend/Cargo.toml` then
    # resolves to a nonexistent `src/db-backend/src/db-backend/Cargo.toml`,
    # surfacing as "Failed to run hook ... No such file or directory".
    # Wrapping in bash + `git rev-parse --show-toplevel` makes cwd
    # canonical before cargo runs.  Cargo itself comes from the Nix
    # dev shell PATH (fenix-combined toolchain in nix/shells/main.nix).
    #
    # The three were timed together, as one staged .rs file runs them: the
    # db-backend builds only beside its sibling checkouts, which the VM the
    # other hooks were timed on did not have. Each records the joint figure,
    # so the local gate's total counts it three times -- a conservative upper
    # bound until each hook is timed on its own beside the siblings.
    clippy = {
      enable = true;
      name = "clippy";
      description = "measured: 16 s warm, 203 s cold (fresh target directory); cargo-check, clippy and rustfmt together on one staged .rs file; 32-core Linux workstation, 2026-12-09, at 0e0491385";
      entry = "bash -c 'cd \"$(git rev-parse --show-toplevel)\" && cargo clippy --manifest-path src/db-backend/Cargo.toml --all-targets -- -D warnings'";
      language = "system";
      files = "\\.rs$";
      pass_filenames = false;
    };
    cargo-check = {
      enable = true;
      name = "cargo-check";
      description = "measured: 16 s warm, 203 s cold (fresh target directory); cargo-check, clippy and rustfmt together on one staged .rs file; 32-core Linux workstation, 2026-12-09, at 0e0491385";
      entry = "bash -c 'cd \"$(git rev-parse --show-toplevel)\" && cargo check --manifest-path src/db-backend/Cargo.toml --all-targets'";
      language = "system";
      files = "\\.rs$";
      pass_filenames = false;
    };
    rustfmt = {
      enable = true;
      name = "rustfmt";
      description = "measured: 16 s warm, 203 s cold (fresh target directory); cargo-check, clippy and rustfmt together on one staged .rs file; 32-core Linux workstation, 2026-12-09, at 0e0491385";
      entry = "bash -c 'cd \"$(git rev-parse --show-toplevel)\" && cargo fmt --manifest-path src/db-backend/Cargo.toml -- --check'";
      language = "system";
      files = "\\.rs$";
      pass_filenames = false;
    };

    # Shell hooks.
    #
    # THESE TWO DISAGREE WITH EACH OTHER ON REAL FILES, AND ONLY ONE OF THEM
    # RUNS IN CI. shellcheck is enforced by ci/lint/bash.sh (`shellcheck
    # ci/**/*.sh` and the per-directory steps below it). shfmt is NOT invoked
    # anywhere in ci/ or .github/ -- pre-commit is its only enforcement, and
    # pre-commit only ever sees the files a commit touches. So an unformatted
    # script can sit on dev indefinitely: as of 37fe0a75, 34 of the 366 tracked
    # *.sh files are listed by `shfmt -l -ln auto -s`.
    #
    # That matters because of how the two tools interact. `-s` rewrites an
    # escaped double-quoted string into a single-quoted one:
    #
    #     echo "a \`b\` c"   ->   echo 'a `b` c'
    #
    # and if the string also contains a `$`, shellcheck then reports SC2016
    # ("expressions don't expand in single quotes"). shellcheck exits 1 on a
    # note, so CI fails. Of the 34 files above, 9 are clean under shellcheck
    # today and acquire SC2016 the moment shfmt formats them:
    #
    #     ci/test/backend-manager-check-phase-test.sh    ci/test/web-bundle-assets.sh
    #     ci/test/grep-q-pipefail-gate.sh                ci/verdict/workspace-lock-freshness-test.sh
    #     ci/test/shell-gate-coverage.sh                 scripts/build-desktop-component.sh
    #     ci/test/shell-gate-coverage-test.sh            scripts/require-runtime-assets.sh
    #     scripts/test-python-version-alignment.sh
    #
    # Each is a trap for whoever next edits one: pre-commit's `shfmt -w`
    # reformats the file they touched, and CI then fails on an SC2016 they did
    # not write, in a line they did not change. The fix is per-file and is
    # already the established pattern here -- accept shfmt's form and add an
    # explicit `# shellcheck disable=SC2016` with a sentence saying why, as
    # ci/test/nimsuggest-check.sh, ci/test/windows-install-root-test.sh,
    # ci/test/stale-artefact-guards-test.sh and ci/test/vm-js-lane-test.sh all
    # do. Do NOT resolve it by widening an exclusion or lowering shellcheck's
    # severity; the nine are listed here so the work can be done file by file,
    # in the change that touches each file anyway, rather than as one
    # unreviewable whitespace commit.
    shellcheck = {
      enable = true;
      description = "measured: 0.19 s warm, 0.23 s cold; one staged script, ci/test/front-end-layering.sh; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
    };
    shfmt = {
      enable = true;
      description = "measured: 0.01 s warm; one staged script, ci/test/front-end-layering.sh; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
    };

    # Nix formatter
    nixfmt-rfc-style = {
      enable = true;
      description = "measured: 0.02 s warm; nix/pre-commit.nix; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
    };

    # TOML formatter
    taplo = {
      enable = true;
      description = "measured: 0.01 s warm, 0.02 s cold; config.toml; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
    };

    # Spell checker for markdown
    cspell = {
      enable = true;
      name = "cspell (cached)";
      description = "measured: 0.47 s warm, 1.2 s cold (no cache yet); one staged .md file, ci/runner/README.md; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
      entry = "cspell --no-progress --cache --no-must-find-files --config .cspell.json";
      language = "system";
      pass_filenames = true;
      files = "\\.(md)$";
      extraPackages = [ pkgs.nodePackages.cspell ];
    };

    # Markdown linter
    markdownlint-fix = {
      enable = true;
      name = "markdownlint-cli2 (fix)";
      description = "measured: 0.25 s warm, 0.27 s cold; one staged .md file, ci/runner/README.md; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
      entry = "markdownlint-cli2 --fix";
      language = "system";
      pass_filenames = true;
      files = "\\.md$";
      excludes = [
        "AGENTS\\.md$" # Agent instruction files
        "^tasks\\.md$"
        "^docs/" # Many legacy docs with formatting issues
        "^src/db-backend/" # db-backend internal docs
        "^examples/" # Example project READMEs with varied formatting
        "^test-programs/" # Test program READMEs
        "^src/tracer/" # Tracer docs
        "^CHANGELOG\\.md$" # Auto-generated changelog
        "^CONTRIBUTING\\.md$"
        "^SUPPORT\\.md$"
        "^SECURITY\\.md$"
        "^README\\.md$" # Main README with complex formatting
        "^CODE_OF_CONDUCT\\.md$"
        "^release_checklist\\.md$"
        "^PLAN_OPEN_DIR\\.md$" # Large planning document
        "^ct-dap\\.md$" # DAP protocol doc
        "^0\\d{3}-.*\\.md$" # RFC-style docs (e.g. 0007-ct-host-...)
        "-implementation-plan\\.md$" # Implementation plan docs
        "-status\\.md$" # Status docs
      ];
      extraPackages = [ pkgs.markdownlint-cli2 ];
    };

    # General hooks
    #
    # THERE IS DELIBERATELY NO `.ct` EXEMPTION ON THE TWO WHITESPACE HOOKS,
    # AND THAT IS A CORRECTION, NOT AN OVERSIGHT. Read this before adding one
    # back.
    #
    # Both hooks used to carry `excludes = [ "\\.ct/" ]`, introduced with the
    # reasoning that a committed recording is recorder *output* and must stay
    # byte-for-byte what the recorder wrote. The reasoning is sound; the
    # exemption was not, on two independent counts, both measured on this tree.
    #
    # 1. IT MATCHED NOTHING. `\.ct/` needs a `/` after `.ct`, i.e. a path
    #    *inside* a `.ct` directory. Every committed recording here is a `.ct`
    #    *file*, so at `c6c45fd13` `git ls-files | grep -cE '\.ct/'` is 0 while
    #    `grep -cE '\.ct($|/)'` is 21. The exemption has never been in
    #    force for a single path, so removing it changes no behaviour — and
    #    "correcting" the regex to `\.ct($|/)` would not restore an intended
    #    behaviour, it would newly exempt 21 files that the committed-binary
    #    policy (metacraft-dev-guidelines/policies/repo-requirements.md §4.3)
    #    exists to retire.
    #
    # 2. IT WAS NEVER NEEDED. Both hooks are `types = [ "text" ]`, and every
    #    one of those 21 recordings is binary (git reports `-` for their
    #    numstat; `file` says `data`), so pre-commit's `identify` never tags
    #    them `text` and never passes them to either hook. The type filter,
    #    not the exclude, is what protects a recording — and it protects it
    #    whatever the file is called.
    #
    # Verified both directions on an isolated repo with the same pre-commit
    # 4.3.0 / pre-commit-hooks 6.0.0 entry points: a *text* `foo.ct` is
    # rewritten under `\.ct/` and under no exclude at all, and skipped under
    # `\.ct($|/)`; a *binary* `foo.ct` is untouched in all three cases.
    #
    # trim-trailing-whitespace and check-added-large-files also run at push
    # time, over the pushed range; their cost there is this one per file.
    trim-trailing-whitespace = {
      enable = true;
      description = "measured: 0.03 s warm; one staged .nim file; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
    };
    end-of-file-fixer = {
      enable = true;
      description = "measured: 0.03 s warm; one staged .nim file; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
    };
    check-yaml = {
      enable = true;
      description = "measured: 0.08 s warm; .github/workflows/codetracer.yml, the largest YAML file; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
    };
    check-added-large-files = {
      enable = true;
      description = "measured: 0.05 s warm; one staged .nim file; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
      excludes = [ "^storybook/package-lock\\.json$" ];
    };

    # GitHub refuses a workflow file over 512,000 bytes: every run of it, pushed
    # or dispatched, ends as a startup failure with no jobs ("This run likely
    # failed because of a workflow file issue"). codetracer.yml crossed it at
    # 10deaa18de6 (512,978 bytes) and no check inside the workflow can say so,
    # because the workflow no longer starts. Long explanations go to
    # docs/ci-server.md, with a pointer in the workflow.
    workflow-size = {
      enable = true;
      name = "workflow files stay under GitHub's 512,000-byte limit";
      description = "measured: 0.01 s warm; .github/workflows/codetracer.yml; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
      entry = "bash -c 'rc=0; for f in \"$@\"; do n=$(wc -c <\"$f\"); if [ \"$n\" -ge 512000 ]; then echo \"$f: $n bytes; GitHub starts no run of a workflow over 512,000 (docs/ci-server.md)\"; rc=1; fi; done; exit $rc' --";
      language = "system";
      files = "^\\.github/workflows/.*\\.ya?ml$";
    };

    check-merge-conflict = {
      enable = true;
      name = "check merge conflict markers";
      description = "measured: 0.01 s warm; one staged .nim file; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
      # Match exact conflict markers (7 chars), not RST-style headings like ==================
      #
      # ALL FOUR markers, and the fourth is the one that actually gets through.
      # This repository is worked with `merge.conflictStyle = diff3`, which emits
      # a FOURTH marker — `|||||||`, opening the merge-base section — between
      # `<<<<<<<` and `=======`. A resolver that pattern-matches the familiar
      # three-marker shape deletes the outer three, keeps the base section as if
      # it were content, and leaves the `|||||||` line behind.
      #
      # That is not hypothetical: three separate stray `|||||||` lines reached
      # `origin/dev` in `.agents/codebase-insights.txt` during 2026-09, from two
      # different authors, and one of them dragged a duplicated paragraph of
      # prose in with it. Every one of them passed this hook, because the hook
      # looked for three markers out of four. A guard that covers the failure
      # modes nobody hits is not a guard.
      entry = ''
        bash -c 'set -e; rc=0; for f in "$@"; do [ -f "$f" ] || continue; if grep -En "^(<{7}|\|{7}|={7}|>{7})( |$)" "$f" >/dev/null 2>&1; then echo "Merge conflict markers in $f"; rc=1; fi; done; exit $rc' --
      '';
      language = "system";
      pass_filenames = true;
      types = [ "text" ];
    };

    # Custom hook: Ensure submodule URLs use HTTPS (required for Nix access-tokens)
    check-submodule-https-urls = {
      enable = true;
      name = "check submodule URLs are HTTPS";
      description = "measured: 0.01 s warm; .gitmodules; 4-vCPU Linux VM, 2026-12-10, at 67e14451a";
      entry = ''
        bash -c '
          set -e
          GITMODULES=".gitmodules"
          if [ ! -f "$GITMODULES" ]; then
            exit 0
          fi
          non_https_urls=$(grep -E "^\s*url\s*=" "$GITMODULES" | grep -vE "(https://|\.\.\/)" || true)
          if [ -n "$non_https_urls" ]; then
            echo "ERROR: Non-HTTPS submodule URLs detected in .gitmodules"
            echo ""
            echo "The following URLs must be changed to HTTPS:"
            echo "$non_https_urls"
            echo ""
            echo "SSH URLs (git@github.com:) do not work with Nix access-tokens authentication."
            echo "Please use HTTPS URLs instead (https://github.com/...)."
            exit 1
          fi
          exit 0
        '
      '';
      language = "system";
      files = "^\\.gitmodules$";
      pass_filenames = false;
    };
  };
}
