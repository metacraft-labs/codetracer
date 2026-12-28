## `mkdtemp`, declared from the header that has it on each POSIX system.
##
## `std/posix` imports it from `<stdlib.h>`, where POSIX puts it. macOS
## declares it in `<unistd.h>` only, so a C compiler that refuses implicit
## declarations rejects every module that calls the `std/posix` one there.
## A module that needs `mkdtemp` writes `import std/posix except mkdtemp` and
## imports this one.

const MkdtempHeader = when defined(macosx): "<unistd.h>" else: "<stdlib.h>"

proc mkdtemp*(tmpl: cstring): cstring
  {.importc: "mkdtemp", header: MkdtempHeader, sideEffect.}
  ## Replaces the trailing `XXXXXX` of `tmpl` in place and makes that folder
  ## with mode 0700. Nil on failure, with the reason in `errno`.
