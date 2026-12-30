---
title: LiveDiff REST API Reference
description: Preview HTTP and MessagePack API contract for the hosted LiveDiff Cloud Service powering future CodeTracer Browser Extension and CI integrations.
order: 5
kind: reference
persona: P3
---
# LiveDiff REST API Reference

Reference for the **preview** HTTP + MessagePack API designed to serve LiveDiff execution overlays to the upcoming **CodeTracer Browser Extension** (GitHub, GitLab, Bitbucket) and hosted CI review integrations.

:::note
**Local vs. Cloud status:** Local LiveDiff reviews (`ct review collect` and `ct review <PATH>`) work offline today against a self-contained local `review.json` directory with no network service or API key. Online trace and review-dataset uploads in `ct` currently use `https://api.codetracer.com/api/v1/`. The MessagePack annotation and trace-query endpoints below describe the **preview / planned** LiveDiff Cloud Service contract for the upcoming CodeTracer Browser Extension and may evolve before general availability.
:::

## Base URL and wire contract

| Property | Value |
| --- | --- |
| **Canonical Base URL** | `https://api.codetracer.com/v1` |
| **Protocol** | HTTPS only |
| **Authentication** | `Authorization: Bearer <api_key_or_token>` |
| **Response Content-Type** | `application/msgpack` (named-map `snake_case` MessagePack) |
| **Compression** | `Accept-Encoding: gzip` |
| **Client header** | `X-CodeTracer-Client: browser-extension/<version>` |
| **Tracing header** | `X-Request-ID: <uuid>` |

### HTTP status codes and error payload

| Status | Meaning |
| --- | --- |
| `200` | Success (`application/msgpack`) |
| `304` | Not Modified (matched `ETag`) |
| `400` | Bad Request (invalid query parameters or pagination) |
| `401` | Unauthorized (missing or invalid bearer token) |
| `403` | Forbidden (insufficient repository or tenant scope) |
| `404` | Not Found (no collected LiveDiff data for commit or file) |
| `429` | Rate Limited (check `X-RateLimit-Remaining` and `X-RateLimit-Reset`) |
| `500` / `503` | Server Error / Temporary Unavailability |

Error responses use a MessagePack map with keys `code`, `message`, optional `details`, and `request_id`.

## Service health endpoints

| Method & Path | Purpose |
| --- | --- |
| `GET /healthz` | Liveness probe returning service health. |
| `GET /readyz` | Readiness probe confirming backing storage and identity checks are ready. |

## Core overlay and trace-query endpoints

All paths below are relative to the canonical base URL `https://api.codetracer.com/v1`:

| Method & Path | Purpose | Key query parameters |
| --- | --- | --- |
| `GET /annotations` | Fetch pre-materialised LiveDiff inline value, coverage, and branch annotations for a reviewed commit/file. | `owner`, `repo`, `commit_sha`, `file_path`, optional `trace_context_id` |
| `POST /trace-query` | Execute a bounded server-side query against stored trace artefacts (e.g. invocation or loop iteration expansion). | Request body specifying commit, file/function key, and bounds |

## Resource endpoints (browser extension schema)

The extension data model exposes structured commit resources with `ETag` and `Cache-Control` caching:

### Commit manifest

```http
GET /manifest/{owner}/{repo}/{commit_sha}?base_commit=<sha>
```

Returns `commit_sha`, `base_commit_sha`, `collected_at`, `trace_available`, `files[]` (`path`, `content_hash`, `dom_checksum`, `has_symbols`, `has_coverage`, `has_flow`, `functions[]`), `trace_contexts[]`, and aggregate `stats`.

### File symbol navigation

```http
GET /symbols/{owner}/{repo}/{commit_sha}/{file_path}?dom_checksum=<sha256>
```

Returns `checksum_match`, `symbols[]` (1-based `line`, 0-based `start_col`/`end_col`, `symbol_id`, `kind`, and `definition` location), and optional `fallback_data` when DOM checksums differ.

### File coverage

```http
GET /coverage/{owner}/{repo}/{commit_sha}/{file_path}?trace_context_id=<id>
```

Returns `lines[]` (`line`, `executed`, `execution_count`, `sample_count`, `touched_by[]`), `functions[]`, `loops[]`, and `unreachable_lines[]`.

### Function flow and file flow summary

```http
GET /flow-summary/{owner}/{repo}/{commit_sha}/{file_path}?trace_context_id=<id>&execution_indices=<fn:idx,...>
GET /flow/{owner}/{repo}/{commit_sha}/{file_path}?function_key=<key>&execution_index=<u32>&loop_id=<u32>&iteration=<u32>&offset=<u64>&limit=<u32>
```

- `/flow-summary/` populates all visible lines in a file in one round trip.
- `/flow/` paginates detailed step-level `line_values[]`, `loops[]`, and `branches[]` (`limit` default `100`, max `500`) when a reviewer steps through invocations or loop iterations.

### Call trace tree

```http
GET /calltrace/{owner}/{repo}/{commit_sha}?trace_context_id=<id>&depth=<u32>&tests_only=<bool>
```

Returns the recorded call tree (`depth` default `3`, max `10`, optional `tests_only` flag).

## Local LiveDiff workflow

For offline or local git-branch code review without the cloud service, see [Collecting a review](/live_diff/collecting) and [Reading a review](/live_diff/reading).
