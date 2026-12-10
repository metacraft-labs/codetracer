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

    # THE W3C APG ORACLE, VENDORED BYTE FOR BYTE.
    #
    # src/frontend/tests/vendor/aria-practices/ holds five scripts and the
    # licence copied verbatim from w3c/aria-practices. Its PROVENANCE.md --
    # ours, and still checked -- names the upstream commit and says not to
    # edit them. MEASURED, 2026-12-10, on a whole-tree run: markdownlint
    # fails the licence on MD041 (its first line is not a heading), which
    # `--fix` cannot repair and an edit would make differ from upstream's.
    # Take a newer upstream commit by copying it, never through a hook.
    "^src/frontend/tests/vendor/aria-practices/(LICENSE\\.md|[^/]+\\.js)$"

    # PLAT-38'S KEYSTROKE RECORD, a capture pinned by its digest.
    #
    # ci/test/plat38-keystroke.sh writes the record with Python's
    # `json.dump(..., indent=1)`, which ends it without a newline, and
    # src/frontend/gpui/tests/plat38-input-mutation-control.sha256 pins its
    # SHA-256. MEASURED, 2026-12-10, on a whole-tree run: end-of-file-fixer
    # appended the newline, ci/test/mutation-control-drift.sh then failed it
    # as NEW DRIFT, and the harness refuses to grade until it is re-graded.
    # Every re-take would meet the same hook. Re-take it with the harness,
    # never through a hook.
    "^src/tests/visual/plat38-keystrokes\\.json$"
  ];

  hooks = {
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
    clippy = {
      enable = true;
      name = "clippy";
      entry = "bash -c 'cd \"$(git rev-parse --show-toplevel)\" && cargo clippy --manifest-path src/db-backend/Cargo.toml --all-targets -- -D warnings'";
      language = "system";
      files = "\\.rs$";
      pass_filenames = false;
    };
    cargo-check = {
      enable = true;
      name = "cargo-check";
      entry = "bash -c 'cd \"$(git rev-parse --show-toplevel)\" && cargo check --manifest-path src/db-backend/Cargo.toml --all-targets'";
      language = "system";
      files = "\\.rs$";
      pass_filenames = false;
    };
    rustfmt = {
      enable = true;
      name = "rustfmt";
      entry = "bash -c 'cd \"$(git rev-parse --show-toplevel)\" && cargo fmt --manifest-path src/db-backend/Cargo.toml -- --check'";
      language = "system";
      files = "\\.rs$";
      pass_filenames = false;
    };

    # Shell hooks.
    #
    # THESE TWO DISAGREE WITH EACH OTHER ON REAL FILES. shellcheck is enforced
    # by ci/lint/bash.sh (`shellcheck ci/**/*.sh` and the per-directory steps
    # below it). shfmt runs at commit time on the files a commit touches, and
    # over every file in ci/test/pre-commit-all-files-test.sh (lint-nix), which
    # fails when any fixer would rewrite a committed file. Before that test, an
    # unformatted script could sit on a branch indefinitely: on `agents` at
    # 67e14451a, shfmt rewrote 21 scripts in a whole-tree run.
    #
    # That matters because of how the two tools interact. `-s` rewrites an
    # escaped double-quoted string into a single-quoted one:
    #
    #     echo "a \`b\` c"   ->   echo 'a `b` c'
    #
    # and if the string also contains a `$` or a backtick, shellcheck then
    # reports SC2016 ("expressions don't expand in single quotes"). shellcheck
    # exits 1 on a note, so CI fails, on a line the committer did not write.
    # The fix is per-file and is the established pattern here -- accept
    # shfmt's form and add an explicit `# shellcheck disable=SC2016` with a
    # sentence saying why, as ci/test/nimsuggest-check.sh,
    # ci/register-git-credential-helper.sh and
    # scripts/record-visual-replay-fixture.sh do. Do NOT resolve it by
    # widening an exclusion or lowering shellcheck's severity.
    shellcheck.enable = true;
    shfmt.enable = true;

    # Nix formatter
    nixfmt-rfc-style.enable = true;

    # TOML formatter
    taplo.enable = true;

    # Spell checker for markdown
    cspell = {
      enable = true;
      name = "cspell (cached)";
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
    trim-trailing-whitespace = {
      enable = true;
      # THE BOOK'S CAPTURES ARE A TERMINAL'S BYTES. A page under
      # docs/book-isonim/content/ cites a capture between
      # `<!-- capture scenario=... -->` markers, and ci/test/docs-captures.sh
      # writes the scenario's TermAssert render there verbatim, a blank row
      # kept as the row's width in spaces. `just docs-captures --check`
      # (tui-tests) compares the block with a fresh render byte for byte.
      # MEASURED, 2026-12-10, on a whole-tree run: this hook stripped 78
      # lines, every one inside the two captures of
      # usage_guide/nim-compile-time-tracing.md, which that check would then
      # fail. The TermAssert snapshots are excluded above for the same
      # reason. Re-capture with `just docs-captures`, never through a hook.
      excludes = [ "^docs/book-isonim/content/" ];
    };
    end-of-file-fixer.enable = true;
    check-yaml.enable = true;
    check-added-large-files = {
      enable = true;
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
      entry = "bash -c 'rc=0; for f in \"$@\"; do n=$(wc -c <\"$f\"); if [ \"$n\" -ge 512000 ]; then echo \"$f: $n bytes; GitHub starts no run of a workflow over 512,000 (docs/ci-server.md)\"; rc=1; fi; done; exit $rc' --";
      language = "system";
      files = "^\\.github/workflows/.*\\.ya?ml$";
    };

    check-merge-conflict = {
      enable = true;
      name = "check merge conflict markers";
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
