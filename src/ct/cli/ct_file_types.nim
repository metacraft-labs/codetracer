## The file types `ct`'s path-taking commands accept, by extension (with the
## dot).  Two readers: the help delegate advertises them in
## `ct-describe-commands` (`launch/help_delegate.nim`), and the completers
## `ct`'s command-line description names for clispec's engine
## (`cli/ct_completion.nim`) narrow a typed path with them.  One list, so the
## help screen and completion cannot drift apart.
##
## A leaf module (no imports), so both can use it: the description is
## compiled inside `codetracerconf.nim`, which the help delegate imports.

const
  recordFileTypes* = [
      ".py", ".rb", ".js", ".mjs", ".ts", ".php", ".ex", ".exs", ".erl",
      ".hrl", ".sh", ".bash", ".zsh", ".nim", ".nims", ".nr", ".wasm",
      ".sol", ".masm", ".sw", ".move", ".cairo", ".circom", ".leo",
      ".tolk", ".ak", ".cdc"
    ]
    ## The extensions `ct record` (and `ct run`, which records first --
    ## src/ct/trace/run.nim `runWithRestart`) actually dispatches to a
    ## recorder for.  This is the *same* list as the `record` / `run`
    ## lines of `resources/codetracer-desktop-capabilities`, and both are
    ## checked against the core's own tables
    ## (`src/ct/utilities/language_detection.nim`'s `LANGS` +
    ## `src/ct/trace/recorder_dispatch.nim`) by
    ## `just test-desktop-capabilities`.  Keeping the two in sync matters
    ## because the capability file drives the launcher's *routing* while
    ## this list drives the launcher's *help screen* (spec §2.6
    ## `ct-describe-commands`) and ct's *completion* (the description's
    ## completers): a file type that routes but never completes is just as
    ## wrong as one that completes but never routes.

  recordTestFileTypes* = [".py"]
    ## `ct record-test` is narrower than `ct record`: for a
    ## materialized-trace language only the Python arm exists
    ## (src/ct/trace/record.nim, `recordTest`), every other one falls
    ## through to "currently `ct record-test` not supported for this
    ## db-based language" and exits 1.  Non-materialized languages are
    ## handled by the separate commercial rr-backend component, which
    ## declares its own `record-test` file types.

  reviewFileTypes* = [".json"]
    ## `ct review <PATH>` opens a review dataset: a `review.json` file, or
    ## a directory `ct review collect` produced (directories are always
    ## offered).
