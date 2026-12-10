## plugin_grants_fixture.nim — the user's capability grants, for a
## `Supervisor` a suite builds by hand.
##
## `activate` hands a plugin only what the user's stored grants say `grant`
## for (`Supervisor.grantLedger`, `grantedCapabilitiesOf`), and a supervisor
## with no ledger grants nothing. A front-end's supervisor gets its session's
## ledger (`host/plugin_processes.openSessionPlugins`); a suite that drives a
## supervisor directly, over packages it installed itself, has no user who
## decided anything, so it states the decision here: the one a user makes by
## accepting each package's grant screen (`grant_ledger.grantDeclared`).
##
## Shared by the suites that need it, on both backends (the process host's
## C and Node suites, the WASM host's, ct-lens's), so the statement has one
## spelling.

import std/tables

import ../../../../common/plugin_model
import ../../plugin_host/supervisor

const
  GrantedAt = "2026-12-01T00:00:00Z"
  GrantNote = "the suite's user accepted the package's grant screen"

proc grantDeclaredCapabilities*(sup: Supervisor) =
  ## Grant every plugin the supervisor knows NOW what its manifest declares.
  ## It rebuilds the ledger from every slot, so a suite that adds another
  ## package calls it again after that.
  var ledger: GrantLedger
  for id, s in sup.slots:
    let accepted = ledger.grantDeclared(id, s.spec.parsed.manifest.capabilities,
                                        GrantedAt, GrantNote)
    doAssert accepted.outcome.decisionStands,
      "could not record the grants of '" & id & "': " &
      outcomeText(accepted.outcome)
  sup.grantLedger = proc(): GrantLedger = ledger
