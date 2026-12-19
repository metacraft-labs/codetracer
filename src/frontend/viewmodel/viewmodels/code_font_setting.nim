## viewmodels/code_font_setting.nim — THE CODE FONTS A USER CAN PICK
## (View > Fonts, D-81).
##
## Owns: the list of faces offered for code and program data, in menu order,
## each with its menu label, its `ClientAction` name, its operation name and
## the CSS family list it is drawn with; the name the choice is remembered
## under; and reading a remembered choice back.
##
## Refuses to own: applying a choice (the desktop's `ui/code_font`), and the
## interface face, which stays Space Grotesk whatever is picked — the font
## rule (`styles/components/font_family.styl`) is unchanged: code and program
## data take the code face, everything else the interface face. Only WHICH
## face is the code face is the user's.
##
## Every family list ends in "SpaceMono", so a face the machine cannot show
## (Silka Mono where it is not installed, SF Mono off macOS) draws as the
## default and never as the browser's own monospace.
##
## Pure; compiles on C, JS and wasm32.

type
  CodeFontSource* = enum
    cfsBundled
      ## Shipped in `src/public/resources/fonts/` under the SIL Open Font
      ## License, so it shows on every machine.
    cfsInstalled
      ## Not ours to ship (Silka Mono is a commercial font): shown only where
      ## the user has installed it.
    cfsSystem
      ## The operating system's own copy (SF Mono, which macOS carries inside
      ## Terminal.app): shown on macOS only.

  CodeFontChoice* = object
    label*: string
      ## The menu's label, and the remembered value.
    action*: string
      ## The `ClientAction` that picks it.
    operation*: string
      ## The operation that picks it (`operation_catalogue`).
    face*: string
      ## The CSS family the face is registered under (`@font-face`), or the
      ## installed family's name.
    source*: CodeFontSource

const
  CodeFontChoices*: array[8, CodeFontChoice] = [
    CodeFontChoice(label: "Space Mono", action: "aCodeFont0",
                   operation: "view.code-font-0", face: "\"SpaceMono\"",
                   source: cfsBundled),
    CodeFontChoice(label: "Fira Code", action: "aCodeFont1",
                   operation: "view.code-font-1", face: "\"Fira Code\"",
                   source: cfsBundled),
    CodeFontChoice(label: "Silka Mono", action: "aCodeFont2",
                   operation: "view.code-font-2",
                   face: "\"Silka Mono\", \"SilkaMono-Regular\"",
                   source: cfsInstalled),
    CodeFontChoice(label: "Commit Mono", action: "aCodeFont3",
                   operation: "view.code-font-3", face: "\"Commit Mono\"",
                   source: cfsBundled),
    CodeFontChoice(label: "Cascadia Code", action: "aCodeFont4",
                   operation: "view.code-font-4", face: "\"Cascadia Code\"",
                   source: cfsBundled),
    CodeFontChoice(label: "Victor Mono", action: "aCodeFont5",
                   operation: "view.code-font-5", face: "\"Victor Mono\"",
                   source: cfsBundled),
    CodeFontChoice(label: "SF Mono", action: "aCodeFont6",
                   operation: "view.code-font-6",
                   face: "\"SF Mono\", \"SFMono-Regular\"",
                   source: cfsSystem),
    CodeFontChoice(label: "Recursive Mono", action: "aCodeFont7",
                   operation: "view.code-font-7", face: "\"Rec Mono Linear\"",
                   source: cfsBundled)]
    ## Space Mono first (the brand's code face and the default), then the
    ## seven Nikolay asked for (2026-12-17), in his order.

  DefaultCodeFont* = 0
    ## Space Mono.

  CodeFontStorageKey* = "codetracer.ui.codeFont"
    ## The renderer's `localStorage` key; the value is the choice's label.

  CodeFontMenuLabel* = "Fonts"
    ## View's folder of the choices.

func codeFontStack*(index: int): string =
  ## The CSS family list for choice `index` (an index out of range is the
  ## default): its face, then Space Mono for whatever the face cannot show.
  ## This is the value of `--ct-code-font`, which every code rule starts its
  ## `font-family` with (`styles/components/font_stacks.styl`).
  let i = if index in 0 .. CodeFontChoices.high: index else: DefaultCodeFont
  if i == DefaultCodeFont: CodeFontChoices[i].face
  else: CodeFontChoices[i].face & ", \"SpaceMono\""

func codeFontEditorFamily*(index: int): string =
  ## The family list the editors are given (Monaco's `fontFamily` option,
  ## which a stylesheet cannot reach): the stack, then any monospace.
  codeFontStack(index) & ", monospace"

func codeFontIndexOfLabel*(label: string): int =
  ## The choice a remembered label names; the default for anything else (an
  ## empty or unreadable value, or a face a later version no longer offers).
  for i, c in CodeFontChoices:
    if c.label == label: return i
  DefaultCodeFont

func codeFontIndexOfAction*(action: string): int =
  ## The choice an action picks, or -1 when `action` picks none.
  for i, c in CodeFontChoices:
    if c.action == action: return i
  -1
