## ct_output.nim — `ct`'s command output.
##
## `outputLine` is what `ct` prints for a user or a script to read: a
## command's result, its progress lines and its error messages. It writes
## exactly the bytes `echo` writes for the same arguments (it IS `echo`, under
## a name of its own), so moving a call site from `echo` to `outputLine` keeps
## `ct`'s output byte for byte; `ct_output_test.nim` holds that to account.
##
## The name is what separates output from logging: messages about `ct`'s
## internals are records (`ct_log.nim`: `ctDebug` and the others), which a
## user sees only with `--log-level`, and a bare `echo` left in `src/ct` is
## one nobody has classified yet.

template outputLine*(args: varargs[untyped]) =
  echo(args)
