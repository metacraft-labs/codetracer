## ct_log.nim — `ct`'s own log records.
##
## `ct`'s stdout and stderr are its output: a command's result, its progress
## lines and its error messages, which a user or a script reads. Messages
## about `ct`'s internals ("found …", "using …") are log records instead, and
## a user sees them only on request:
##
## * `ct --log-level <level> <command> …`, or `CODETRACER_LOG_LEVEL=<level>`,
##   writes records at that level and above to stderr, one text line each;
## * `ct --debug <command> …` is `--log-level debug`;
## * otherwise nothing is written, so the default output is unchanged.
##
## The flags are global: they are taken only from the front of the command
## line, before the subcommand, so a recorded program's own `--debug` is never
## read as `ct`'s. A level given by flag is also exported as
## `CODETRACER_LOG_LEVEL`, so the processes `ct` starts log at the same level.
## There is no configuration key: a value in a file would change a script's
## output when someone edits the file.
##
## Records are written with `ctDebug "found recording", id = …` (and
## `ctTrace`, `ctInfo`, `ctNotice`, `ctWarn`, `ctError`, `ctFatal`) through a
## chronicles stream of ct's own, `ctLogStream`, whose sink is
## `textlines[stderr]`: one line per record on stderr, no colour, no thread id.
## The level is checked first, by ct, so a record below it costs one
## comparison and its properties are not evaluated. Every level is compiled
## in: `chronicles_log_level=TRACE` is set in `config.nims`.

import std/[options, os, strutils]
import chronicles
# Re-exported: chronicles' log templates are expanded in the caller's module
# and look up the caller's `activeChroniclesScope` there.
export chronicles

# chronicles imports a format's module only for the formats the build's
# `chronicles_sinks` names, under an alias of its own (`"chronicles_" & the
# format name in hex`), and `logStream` refers to it by that alias. The
# native build's sink is `json`, so the text format this stream uses is
# imported here when the build has not already done it.
when not declared(chronicles_746578746C696E6573):
  import chronicles/textlines as chronicles_746578746C696E6573
  # Exported too: a record's procs (`initLogRecord`, …) are looked up where
  # `ctDebug` and the others are expanded, in the caller's module.
  export chronicles_746578746C696E6573

const
  LogLevelEnv* = "CODETRACER_LOG_LEVEL"
  LogLevelFlag* = "--log-level"
  DebugFlag* = "--debug"

logStream ctLogStream[textlines[stderr, nocolors, localrfctime]]


var ctLogThreshold = LogLevel.NONE
  ## The lowest level written; NONE writes nothing.

proc ctLogLevel*(): LogLevel =
  {.gcsafe.}:
    ctLogThreshold

proc ctLogEnabled*(level: LogLevel): bool =
  {.gcsafe.}:
    ctLogThreshold != LogLevel.NONE and level >= ctLogThreshold

template ctTrace*(msg: static string; props: varargs[untyped]) =
  if ctLogEnabled(LogLevel.TRACE):
    ctLogStream.trace(msg, props, chroniclesThreadIds = false)
template ctDebug*(msg: static string; props: varargs[untyped]) =
  if ctLogEnabled(LogLevel.DEBUG):
    ctLogStream.debug(msg, props, chroniclesThreadIds = false)
template ctInfo*(msg: static string; props: varargs[untyped]) =
  if ctLogEnabled(LogLevel.INFO):
    ctLogStream.info(msg, props, chroniclesThreadIds = false)
template ctNotice*(msg: static string; props: varargs[untyped]) =
  if ctLogEnabled(LogLevel.NOTICE):
    ctLogStream.notice(msg, props, chroniclesThreadIds = false)
template ctWarn*(msg: static string; props: varargs[untyped]) =
  if ctLogEnabled(LogLevel.WARN):
    ctLogStream.warn(msg, props, chroniclesThreadIds = false)
template ctError*(msg: static string; props: varargs[untyped]) =
  if ctLogEnabled(LogLevel.ERROR):
    ctLogStream.error(msg, props, chroniclesThreadIds = false)
template ctFatal*(msg: static string; props: varargs[untyped]) =
  if ctLogEnabled(LogLevel.FATAL):
    ctLogStream.fatal(msg, props, chroniclesThreadIds = false)

proc setCtLogLevel*(level: LogLevel) =
  ctLogThreshold = (if level == LogLevel.DEFAULT: LogLevel.NONE else: level)

proc parseCtLogLevel*(value: string): Option[LogLevel] =
  ## A level name, in any case: trace, debug, info, notice, warn (or
  ## warning), error, fatal or none.
  case value.strip.toLowerAscii
  of "trace": some(LogLevel.TRACE)
  of "debug": some(LogLevel.DEBUG)
  of "info": some(LogLevel.INFO)
  of "notice": some(LogLevel.NOTICE)
  of "warn", "warning": some(LogLevel.WARN)
  of "error": some(LogLevel.ERROR)
  of "fatal": some(LogLevel.FATAL)
  of "none", "off": some(LogLevel.NONE)
  else: none(LogLevel)

const LevelNames = "trace, debug, info, notice, warn, error, fatal or none"

type LogArgsClaim* = object
  level*: Option[LogLevel]  ## The level the flags asked for, if any.
  rest*: seq[string]        ## The command line without them.
  error*: string            ## A usage error; empty when the flags were good.

proc claimLogArgs*(args: openArray[string]): LogArgsClaim =
  ## Takes `--debug`, `--log-level <level>` and `--log-level=<level>` from the
  ## front of `args`, up to the first token that is none of them. The last
  ## one given wins.
  var i = 0
  while i < args.len:
    let arg = args[i]
    if arg == DebugFlag:
      result.level = some(LogLevel.DEBUG)
    elif arg == LogLevelFlag or arg.startsWith(LogLevelFlag & "="):
      var value: string
      if arg == LogLevelFlag:
        if i + 1 >= args.len:
          result.error = "ct: " & LogLevelFlag & " needs a level: " & LevelNames
          return
        inc i
        value = args[i]
      else:
        value = arg[LogLevelFlag.len + 1 .. ^1]
      let level = parseCtLogLevel(value)
      if level.isNone:
        result.error = "ct: unknown log level '" & value & "' for " &
          LogLevelFlag & "; use " & LevelNames
        return
      result.level = level
    else:
      break
    inc i
  result.rest = @args[i .. ^1]

proc initCtLogging*(args: seq[string]): seq[string] =
  ## Applies the log level `args` and the environment ask for, and returns
  ## `args` without the logging flags. A bad flag is a usage error: one line
  ## on stderr and exit 2. A bad `CODETRACER_LOG_LEVEL` is ignored, because the
  ## variable is inherited and an unrelated program may have set it.
  let claim = claimLogArgs(args)
  if claim.error.len > 0:
    stderr.writeLine(claim.error)
    quit(2)
  if claim.level.isSome:
    setCtLogLevel(claim.level.get)
    putEnv(LogLevelEnv, ($claim.level.get).toLowerAscii)
  else:
    setCtLogLevel(parseCtLogLevel(getEnv(LogLevelEnv)).get(LogLevel.NONE))
  claim.rest
