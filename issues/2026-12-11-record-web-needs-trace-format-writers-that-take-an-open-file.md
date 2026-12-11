# record-web needs trace-format writers that take an open file

| field       | value |
| ----------- | ----- |
| Status      | open until codetracer-trace-format carries the patch beside this file and codetracer pins a revision with it |
| Recorded    | 2026-12-11 |
| Kind        | LANDING DEPENDENCY (cross-repository) |
| Observed in | codetracer `agents` @ `dd3821689f`, with the record-web stream-output change (#636) merged; codetracer-trace-format `agents` @ `5a8efc8187` |
| Area        | `src/backend-manager/src/browser_stream_host.rs`, `src/backend-manager/src/partial_output.rs`; codetracer-trace-format `codetracer_ctfs/src/writer.rs`, `codetracer_trace_writer/src/ctfs_writer.rs`; the `codetracer-trace-format` pins in `flake.lock`, `repro.lock`, `locks/arm64-macosx.lock` and `ci/test/siblings/repro.lock` |

## What codetracer now calls

`record-web` (`browser_stream_host.rs`) writes each browser recording to a
partial file it creates without following links (`partial_output.rs`), and
from then on writes the recording through that file's handle, never its
name: the trace through
`CtfsTraceWriter::begin_writing_trace_events_to_file`, the boundary log
through `codetracer_ctfs::CtfsWriter::open_append_file`. Neither function
exists in the codetracer-trace-format revision codetracer pins today
(`977a7be0331f7c91f3bd98eb8df7e36847df7e42`), nor at the tip of its `agents`
branch (`5a8efc81875cf101ac8abb5c9eb50060e4ba81c0`), so `src/backend-manager`
does not build against either until the change below lands there.

## The change, and how to land the pair

`2026-12-11-record-web-needs-trace-format-writers-that-take-an-open-file.codetracer-trace-format.patch`
is one codetracer-trace-format commit, made with `git format-patch --base`
on that repository's `agents` @ `5a8efc8187`. It adds
`CtfsWriter::create_in_file`, `CtfsWriter::open_append_file` and
`CtfsTraceWriter::begin_writing_trace_events_to_file`, keeps the path-taking
functions' behaviour and bytes, and carries its tests
(`codetracer_ctfs/tests/container_in_an_open_file.rs`,
`codetracer_trace_writer/tests/trace_in_an_open_file.rs`).

1. In codetracer-trace-format: `git am` the patch on `agents`, run its gates,
   land it.
2. In codetracer: move every `codetracer-trace-format` pin listed under Area
   to the landed revision (or a later one), in the same change that lands
   the backend-manager commit that calls the new functions, or before it.
3. Delete this file and the patch in that change.

## Checking it

With the patched codetracer-trace-format checked out beside codetracer:

```sh
cd src/backend-manager
CODETRACER_HOME="$(mktemp -d)" cargo test --bin session-manager -- partial
```

runs the stream-output tests of `partial_output.rs` and
`browser_stream_host.rs`; in codetracer-trace-format,
`cargo test -p codetracer_ctfs --test container_in_an_open_file` and
`cargo test -p codetracer_trace_writer --test trace_in_an_open_file` run the
library's.
