import ../utilities/ct_output
import std/[ strformat ]

template errorMessage*(message: string) =
  outputLine message

proc notSupportedCommand*(commandName: string) =
  outputLine fmt"{commandName} not supported with this backend"
