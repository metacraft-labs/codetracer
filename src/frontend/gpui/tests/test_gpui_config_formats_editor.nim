## test_gpui_config_formats_editor.nim — GPUI's editor colours TOML, Cargo.lock
## and a Markdown file's fenced code blocks as the terminal does.
##
## GPUI's editor links no tree-sitter: it classifies each row with a line
## tokenizer (`leaves.editorRunsOf` over `lexical.lineLexerForPath`). This
## suite opens a real `EditorSurface` of a `Cargo.toml`, a `Cargo.lock` and a
## `README.md` — the EDIT-mode surface `editorSurfaceForProject` builds — and
## asserts the runs `editorRunsOf` gives each row:
##
##   1. a TOML file and `Cargo.lock` are coloured, not left plain: their
##      header, keys, strings (whole), numbers, booleans and brackets each get
##      the class the terminal gives them (the terminal's tree-sitter walk and
##      the line tokenizer are held to one answer on every character by
##      `tui/app/tests/test_toml_line_tokenizer.nim`);
##   2. a Markdown file's fenced block is coloured in its fence's language,
##      and the rows after the closing fence are Markdown again;
##   3. the runs of every row concatenate to the row's text, so nothing is
##      dropped or doubled on the way to the plan.
##
## No mocks: the real surface builder, the real `leaves.editorRunsOf`, the real
## tokenizers. The shim is loaded (this module links `isonim_gpui`), though
## `editorRunsOf` itself draws nothing.

import std/[strutils, unittest]

import gpui/app/leaves
import view_vocabulary/editor_surface
import viewmodel/syntax/lexical

var CHECKS = 0
template ck(cond: untyped) =
  inc CHECKS
  check(cond)

const
  CargoToml = """[package]
name = "rust_sample"
version = "0.1.0"

[dependencies]
serde = { version = "1.0", features = ["derive"] }
count = 42
enabled = true
"""

  CargoLock = """version = 4

[[package]]
name = "serde"
dependencies = [
 "serde_derive",
]
"""

  ReadmeMd = """# Title

```rust
fn main() {}
```

after
"""

proc runsFor(path, text: string): seq[seq[TokenRun]] =
  let surface = editorSurfaceForProject(path, text, GpuiMedium, false)
  editorRunsOf(surface)

proc classOf(runs: seq[TokenRun]; text: string): TokenClass =
  ## The class of the run that IS `text`, or that covers all of it.
  result = tcPlain
  var at = 0
  var joined = ""
  for r in runs: joined.add r.text
  let start = joined.find(text)
  if start < 0:
    checkpoint("no " & text.escape & " in " & joined.escape)
    return
  for r in runs:
    let stop = at + r.text.len
    if start >= at and start + text.len <= stop:
      return r.class
    at = stop
  checkpoint(text.escape & " spans more than one run")

proc rowsOf(text: string): seq[string] =
  text.strip(leading = false, chars = {'\n'}).split('\n')

suite "GPUI's editor colours TOML, Cargo.lock and fenced Markdown":

  test "a Cargo.toml is coloured as the terminal colours it":
    let rows = rowsOf(CargoToml)
    let runs = runsFor("/work/rust_sample/Cargo.toml", CargoToml)
    ck runs.len >= rows.len
    ck classOf(runs[0], "[package]") == tcMetatag
    ck classOf(runs[1], "name") == tcType
    ck classOf(runs[1], "=") == tcPunctuation
    ck classOf(runs[1], "\"rust_sample\"") == tcString
    ck classOf(runs[4], "[dependencies]") == tcMetatag
    ck classOf(runs[5], "{") == tcPunctuation
    ck classOf(runs[5], "[") == tcBracket
    ck classOf(runs[5], "\"derive\"") == tcString
    ck classOf(runs[6], "42") == tcNumber
    ck classOf(runs[7], "true") == tcKeyword

  test "a Cargo.lock is TOML in GPUI too, its multi-line array included":
    let runs = runsFor("/work/rust_sample/Cargo.lock", CargoLock)
    ck classOf(runs[0], "version") == tcType
    ck classOf(runs[0], "4") == tcNumber
    ck classOf(runs[2], "[[package]]") == tcMetatag
    ck classOf(runs[4], "[") == tcBracket
    # Row 6 is inside the array: its element is a value, not a key.
    ck classOf(runs[5], "\"serde_derive\"") == tcString
    ck classOf(runs[6], "]") == tcBracket

  test "a fenced block in a README is coloured in its fence's language":
    let runs = runsFor("/work/rust_sample/README.md", ReadmeMd)
    ck classOf(runs[0], "# Title") == tcKeyword
    ck classOf(runs[2], "```rust") == tcString
    ck classOf(runs[3], "fn") == tcKeyword
    ck classOf(runs[4], "```") == tcString
    ck classOf(runs[6], "after") == tcPlain

  test "every row's runs are exactly the row's text":
    for (path, text) in [("/w/Cargo.toml", CargoToml),
                         ("/w/Cargo.lock", CargoLock),
                         ("/w/README.md", ReadmeMd)]:
      let rows = rowsOf(text)
      let runs = runsFor(path, text)
      for i, row in rows:
        var joined = ""
        for r in runs[i]: joined.add r.text
        checkpoint(path & ":" & $(i + 1))
        ck joined == row

echo "CHECKS: ", CHECKS
