# runquota-bridge-test's private daemon reads the host's runquotad config

| field       | value |
| ----------- | ----- |
| Status      | open |
| Recorded    | 2026-12-08 |
| Kind        | DEFECT, Medium (the test fails on any host whose RunQuota config oversubscribes CPU, so it cannot tell a regression from the host) |
| Observed in | codetracer `agents` @ `2cb68c13a`, `bash ci/test/runquota-bridge-test.sh` on nixos-ci-bare-001, runquota 0.1.3 (`/nix/store/xc4wipa9xx94zx164hs02mhvmyh6lgjz-runquota-0.1.3`) and runquota `9427b53` (local build) |
| Area        | `ci/test/runquota-bridge-test.sh` ("the private daemon"), also `ci/test/build-siblings-runquota-test.sh` if it starts its daemon the same way |

## Expected

The test's header: "a private `runquotad` (3 CPU slots, its socket in a
scratch directory, RUNQUOTA_SOCKET + RUNQUOTA_ENDPOINT_SCOPE=private, so no
other daemon is touched or asked)", and every bound it asserts is that
budget of 3.

## Observed

`5 of 24 checks failed` (`peak concurrent work 6 exceeds budget 3`,
`tests-ran w=6 ...`, `go build's GOFLAGS: ['-p=6']`, ...). The private
daemon is started without `--host-config`, so it loads the host's
`/etc/runquota/runquotad.toml`, which on this host carries
`[admission] oversubscription = "1"`. `runquota status --json` on the
private daemon then reports `"admission_oversubscription":"1"` and
`"cpu_grant_limit_milli":6000`, and a bare `runquota run` is granted 6000
milli. A second failure, `with no daemon answering, the command still runs`,
comes from an inherited `RUNQUOTA_STRICT=1`, which the test's `unset` list
does not clear.

With `runquotad` wrapped to pass `--host-config` naming a file holding only
`schema = "runquota.host-config.v1"`, and `RUNQUOTA_STRICT`,
`RUNQUOTA_SESSION` and `RUNQUOTA_AGENT_SESSION_SCOPE` unset, all 24 checks
pass at the same commit.

## Proposed

Start the private daemon with `--host-config` naming an empty host file in
the scratch directory, and add `RUNQUOTA_STRICT` (and the session variables)
to the `unset` list, as the test already does for the caller's lease
variables.
