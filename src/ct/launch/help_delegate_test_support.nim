## Test support for the help-delegate routing suites
## (`help_delegate_command_routing_test.nim`,
## `help_delegate_version_choice_test.nim`): where
## `help_delegate.scanInstalledComponents` says the launcher runs a command.
##
## Production code reads that answer for every command at once
## (`restrictSurfacesToRouting` keeps in each entry's help surface only the
## commands its `declaredCommands` hold), so only these suites ask it one
## command at a time.

import ./help_delegate

proc findComponentForCommand*(cmdName: string): InstalledComponent =
  ## The entry, other than the help delegate, that the launcher runs
  ## `cmdName` from: the first whose `declaredCommands` hold it
  ## (`scanInstalledComponents` returns its entries in the launcher's order
  ## and leaves a command declared only by the entry that reaches it). Empty
  ## (`name == ""`) when no entry declares it, or when the help delegate is
  ## the one that does.
  for comp in scanInstalledComponents():
    if cmdName in comp.declaredCommands:
      if comp.name == helpDelegateComponentName:
        return InstalledComponent()
      return comp
  InstalledComponent()

proc declaredAnywhere*(): seq[string] =
  ## Every command some scanned entry declares, so the launcher routes it
  ## somewhere, in scan order without repeats.
  for comp in scanInstalledComponents():
    for c in comp.declaredCommands:
      if c notin result:
        result.add c
