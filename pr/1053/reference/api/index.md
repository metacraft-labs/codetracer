# LiveDiff Cloud REST API

Canonical HTTP API for the hosted LiveDiff Cloud Service (`https://api.codetracer.com/v1`),
serving pre-computed inline value overlays, symbol navigation, line coverage, Omniscience
Flow step data, call trees, and bounded trace queries to the CodeTracer Browser Extension
and hosted CI pipelines.

Local LiveDiff reviews (`ct review collect` and `ct review <PATH>`) operate fully offline
against self-contained `review.json` directories with no API key or cloud dependency.

## `GET /healthz`

Liveness probe

## `GET /readyz`

Readiness probe

## `GET /annotations`

Fetch LiveDiff inline annotations

### Parameters
- `owner` (query): Repository owner or organization slug.
- `repo` (query): Repository name.
- `commit_sha` (query): Full 40-character Git commit SHA.
- `file_path` (query): Repository-relative source file path.
- `trace_context_id` (query): Optional execution context filter (unit test, process, or thread ID).

## `POST /trace-query`

Execute a bounded server-side trace query

## `GET /manifest/{owner}/{repo}/{commit_sha}`

Get commit LiveDiff manifest

### Parameters
- `` (): 
- `` (): 
- `` (): 
- `base_commit` (query): Optional base commit SHA when collecting diff-scoped manifests.

## `GET /symbols/{owner}/{repo}/{commit_sha}/{file_path}`

Get file symbol spans and definitions

### Parameters
- `` (): 
- `` (): 
- `` (): 
- `` (): 
- `dom_checksum` (query): SHA-256 checksum of the rendered diff DOM for span verification.

## `GET /coverage/{owner}/{repo}/{commit_sha}/{file_path}`

Get line and branch coverage

### Parameters
- `` (): 
- `` (): 
- `` (): 
- `` (): 
- `trace_context_id` (query): Optional trace context ID to filter coverage to a single test or process.

## `GET /flow-summary/{owner}/{repo}/{commit_sha}/{file_path}`

Get single-round-trip file flow summary

### Parameters
- `` (): 
- `` (): 
- `` (): 
- `` (): 
- `trace_context_id` (query): Execution context selector.
- `execution_indices` (query): Comma-separated `function_key:index` pairs selecting active invocations.

## `GET /flow/{owner}/{repo}/{commit_sha}/{file_path}`

Get paginated function flow steps

### Parameters
- `` (): 
- `` (): 
- `` (): 
- `` (): 
- `function_key` (query): Unique function key from the commit manifest.
- `execution_index` (query): Zero-based invocation index of the function.
- `loop_id` (query): Loop identifier when expanding loop iterations.
- `iteration` (query): Zero-based loop iteration index.
- `offset` (query): Step pagination offset.
- `limit` (query): Maximum flow steps returned (1..500, default 100).

## `GET /calltrace/{owner}/{repo}/{commit_sha}`

Get recorded call tree

### Parameters
- `` (): 
- `` (): 
- `` (): 
- `trace_context_id` (query): Optional trace context filter.
- `depth` (query): Maximum call-tree expansion depth (1..10, default 3).
- `tests_only` (query): When true, return only test-case entry roots and test frames.

## `GET /definition/{owner}/{repo}/{commit_sha}`

Resolve symbol definition location

### Parameters
- `` (): 
- `` (): 
- `` (): 
- `symbol_id` (query): Stable symbol identifier returned by `/symbols`.

## `POST /prefetch/{owner}/{repo}/{commit_sha}`

Warm edge cache for diff files

### Parameters
- `` (): 
- `` (): 
- `` (): 
