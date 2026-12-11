## test_container_wire_contract.nim
##
## Two values that arrive from the far side of a hosted deployment and must
## reach their reader whole, pinned at the edges the larger suites cross only
## in passing:
##
##   - The container's `welcome` names capabilities in two places: the
##     capability list, and the `capability` of each degradation row.
##     `endpoint_protocol.nim`'s header promises that "a name this build does
##     not know is kept in `unknownCapabilities` rather than discarded", and
##     that holds for BOTH places. A row this bundle cannot read adds no rule,
##     and every row after it is still decoded with its sentence.
##   - `allocationFailureText` reproduces the substrate's message whatever its
##     length. Its own documentation: it "puts the substrate's reason and the
##     substrate's message in front of the user and adds no judgement of its
##     own", so a one-character message is shown like any other, and only an
##     absent one leaves the sentence without a separator.
##
## Everything here is pure: no socket, no transport, no platform. Runs in
## `vm-unit` (C) and `vm-unit-js` (JS via node).
##
## Compile and run:
##   nim c -r --path:src/frontend/viewmodel \
##     src/frontend/viewmodel/tests/unit/test_container_wire_contract.nim

import std/[algorithm, json, unittest]

import ../../platform/capabilities
import ../../platform/endpoint_protocol
import ../../platform/session_allocation

proc welcomeWithLeadingDegradation(profile: PlatformProfile;
                                   leadingRow: JsonNode): string =
  ## A `welcome` for `profile` exactly as `encodeWelcome` sends it, with one
  ## extra degradation row placed FIRST.
  ##
  ## First rather than last on purpose: the rows that follow it are the
  ## evidence that the decoder went on past a row it could not read, instead
  ## of stopping there.
  let frame = parseJson(encodeWelcome(WelcomeFrame(
    contractMin: EndpointContractVersion,
    contractMax: EndpointContractVersion,
    profile: profile)))
  var rows = newJArray()
  rows.add leadingRow
  for row in frame["profile"]["degradations"]:
    rows.add row
  frame["profile"]["degradations"] = rows
  $frame

suite "a welcome reports every capability name this bundle cannot read":
  test "a degradation row naming an unknown capability is reported, not skipped":
    let got = decodeWelcome(welcomeWithLeadingDegradation(containerProfile,
      %*{"capability": "capTimeTravel",
         "behaviour": "rewinding a run needs the desktop recorder"}))
    # Within a negotiated version both ends agree on the capability names, so
    # this one means something is wrong upstream. Reported by name, it can be
    # seen; skipped, the client would present a profile that silently differs
    # from the one the server described.
    check got.unknownCapabilities == @["capTimeTravel"]
    # Nothing else moved: the unreadable row adds no rule of its own, and every
    # row the bundle CAN read (all of them after it) arrives with its sentence.
    check got.profile.degradations == containerProfile.degradations
    check got.profile.capabilities == containerProfile.capabilities
    check got.profile.kind == pkContainer

  test "names from the capability list and from the degradation rows are reported together":
    # `decodeProfile` is the exported half `decodeWelcome` delegates to; a
    # caller holding a profile node gets the same report through it.
    let node = encodeProfile(webProfile)
    node["capabilities"].add(%"capHologram")
    node["degradations"].add(%*{"capability": "capTimeTravel",
                                "behaviour": "rewinding needs the desktop"})
    var unknown: seq[string]
    let got = decodeProfile(node, unknown)
    # Compared as a set of names: the report says WHICH names are unknown, and
    # the order the two lists are read in is not part of that.
    check unknown.sorted() == @["capHologram", "capTimeTravel"]
    check got.capabilities == webProfile.capabilities
    check got.degradations == webProfile.degradations

suite "the substrate's message reaches the person whatever its length":
  test "an answer with no verdict shows its one-character message after the status":
    # JSON without `ok` is not an allocation verdict, so nothing allocated and
    # nothing was refused: the outcome is unreachable. The message it carried
    # is still the answering side's own word, and is reproduced as given.
    let o = readAllocationOutcome(502, """{"message":"x"}""")
    check o.status == asUnreachable
    check o.httpStatus == 502
    check o.message == "x"
    check allocationFailureText(o) ==
      "the session substrate did not answer (HTTP 502): x"

  test "a refusal shows its one-character message after the reason":
    let o = readAllocationOutcome(402,
      """{"ok":false,"reason":"budget","message":"x"}""")
    check o.status == asRefused
    check o.reason == "budget"
    check allocationFailureText(o) == "budget: x"

  test "without a message, neither sentence ends in a separator":
    # The other side of the same boundary: the `: ` belongs to a message and
    # appears only with one.
    let refused = readAllocationOutcome(402, """{"ok":false,"reason":"budget"}""")
    check refused.status == asRefused
    check allocationFailureText(refused) == "budget"
    # Built directly, because `readAllocationOutcome` never leaves an
    # unreachable outcome without a message: when the body carries none, it
    # supplies its own explanation.
    check allocationFailureText(AllocationOutcome(
      status: asUnreachable, httpStatus: 0)) ==
      "the session substrate did not answer"
