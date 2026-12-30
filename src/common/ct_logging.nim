import std/[strutils]
import env

type
  CtLogLevel* {.pure.} = enum
    Debug,
    Info,
    Warn,
    Error,
    None    ## writes nothing

# top priority is runtime env variable: `CODETRACER_LOG_LEVEL`
# if this is not set, then it's a compile `-d:codetracerLogLevel` define flag
# if it's not set, then the default from here: "INFO"
const codetracerLogLevel {.strdefine.} = "INFO"

proc parseCtLogLevel*(value: string, default: CtLogLevel): CtLogLevel =
  ## `CODETRACER_LOG_LEVEL` is shared with `ct`'s own records
  ## (`src/ct/utilities/ct_log.nim`), which take the level names in any case
  ## and add trace, notice, fatal and none, so every one of them is read here
  ## as the nearest level this module has. A value nobody knows means the
  ## default: the variable is inherited, so a bad one must not stop a program
  ## from starting.
  case value.strip.toLowerAscii
  of "trace", "debug": CtLogLevel.Debug
  of "info", "notice": CtLogLevel.Info
  of "warn", "warning": CtLogLevel.Warn
  of "error", "fatal": CtLogLevel.Error
  of "none", "off": CtLogLevel.None
  else: default

let LOG_LEVEL* = parseCtLogLevel(env.get("CODETRACER_LOG_LEVEL"),
                                 parseCtLogLevel(codetracerLogLevel, CtLogLevel.Info))

template debugPrint*(args: varargs[untyped]) =
  if LOG_LEVEL <= CtLogLevel.Debug:
    let i = instantiationInfo(0)
    echo "INFO [ct](", i.filename & ":" & $i.line, "):", args

template infoPrint*(args: varargs[untyped]) =
  if LOG_LEVEL <= CtLogLevel.Info:
    let i = instantiationInfo(0)
    echo "INFO [ct](", i.filename & ":" & $i.line, "):", args

template warnPrint*(args: varargs[untyped]) =
  if LOG_LEVEL <= CtLogLevel.Warn:
    let i = instantiationInfo(0)
    echo "WARN [ct](", i.filename & ":" & $i.line, "):", args

template errorPrint*(args: varargs[untyped]) =
  if LOG_LEVEL <= CtLogLevel.Error:
    let i = instantiationInfo(0)
    echo "ERROR [ct](", i.filename & ":" & $i.line, "):", args
