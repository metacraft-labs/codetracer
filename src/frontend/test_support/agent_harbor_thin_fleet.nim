## test_support/agent_harbor_thin_fleet.nim — one invented Agent Harbor
## listing for the hosts' tests of CTF-M3 slice 3d: what each session is
## called when its prompt is withheld (the label chain, nim-agents'
## `titleOf`), and the session list's live-first order
## (nim-agents-isonim-viewmodels' `listedSessions`).
##
## Five sessions in launch order, each called by a different link of the
## chain, in each of the list's three groups. Every value is invented.

import std/json
import nim_agents/agent_harbor/fleet_records
import nim_agents_isonim_viewmodels

const
  ThinFleetNow* = 1_800_000_000_000'i64
  ThinFleetLabelsInListOrder* = [
    "Nightly flake hunt",          # needs input: its description
    "Fix the step counter",        # running: its prompt
    "orbit-ws-2",                  # running: its workspace
    "xps-nixos · 11111111",        # ended: its host and short id
    "orbit · fix/step-count"]      # failed: its repository and branch
  ThinFleetIdsInListOrder* = [
    "33333333-0000-4000-8000-000000000003",
    "22222222-0000-4000-8000-000000000002",
    "55555555-0000-4000-8000-000000000005",
    "11111111-0000-4000-8000-000000000001",
    "44444444-0000-4000-8000-000000000004"]

proc thinFleetJson*(): JsonNode =
  ## The listing as the server answers `GET /api/v1/sessions`, oldest launch
  ## first.
  proc at(i: int): string = "2027-01-15T08:00:0" & $i & ".000Z"
  %*{"total": 5, "items": [
    {"id": "11111111-0000-4000-8000-000000000001", "status": "completed",
     "createdAt": at(1), "updatedAt": at(1), "withheld": ["prompt", "workspace"],
     "workspace": {"host": "xps-nixos"}},
    {"id": "22222222-0000-4000-8000-000000000002", "status": "running",
     "createdAt": at(2), "updatedAt": at(2),
     "task": {"prompt": "Fix the step counter\nand its tests"}},
    {"id": "33333333-0000-4000-8000-000000000003", "status": "running",
     "awaiting_input": true, "createdAt": at(3), "updatedAt": at(3),
     "withheld": ["prompt"], "description": "Nightly flake hunt",
     "workspace": {"host": "xps-nixos"}},
    {"id": "44444444-0000-4000-8000-000000000004", "status": "failed",
     "createdAt": at(4), "updatedAt": at(4), "withheld": ["prompt"],
     "vcs": {"repo_url": "https://github.com/acme/orbit.git",
             "branch": "fix/step-count"}},
    {"id": "55555555-0000-4000-8000-000000000005", "status": "running",
     "createdAt": at(5), "updatedAt": at(5), "withheld": ["prompt"],
     "workspace": {"mountPath": "/work/orbit-ws-2", "host": "xps-nixos"}}]}

proc thinFleetSnapshot*(): FleetSnapshot =
  ## The listing as a fleet snapshot, read the way a source reads it.
  result = FleetSnapshot(capturedAtMs: ThinFleetNow)
  for item in thinFleetJson()["items"]:
    result.sessions.add fleetSessionFromJson(item)
