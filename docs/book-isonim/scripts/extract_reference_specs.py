#!/usr/bin/env python3
"""Extract structured non-Markdown reference specifications from the CodeTracer codebase.

Generates three deterministic reference artifacts under docs/book-isonim/content/reference/:
  1. ct_cli.cli.json        (cli-ref/1)   <- src/ct/cli/ct_cli_description.nim
  2. mcp_tools.mcp.json     (MCP 2025-06) <- src/backend-manager/src/{mcp_server,agent_digest_tools,boundary_tools}.rs
  3. python_sdk.griffe.json (griffe JSON) <- python-api/codetracer/*.py
"""

from __future__ import annotations

import ast
import json
import re
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[3]
OUT_DIR = REPO_ROOT / "docs" / "book-isonim" / "content" / "reference"


# ---------------------------------------------------------------------------
# 1. CLI Reference Extractor (src/ct/cli/ct_cli_description.nim -> cli-ref/1)
# ---------------------------------------------------------------------------

def _unquote_nim_concat(expr: str) -> str:
    """Evaluates Nim string literal concatenations (`"a" & "b"`)."""
    parts = re.findall(r'"((?:\\.|[^"\\])*)"', expr)
    if not parts:
        return expr.strip().strip('"')
    out = "".join(parts)
    return out.replace('\\"', '"').replace("\\n", "\n")


# The string constants that the description names in place of a literal.
_CLI_TEXTS: dict[str, str] = {
    name: _unquote_nim_concat(value)
    for name, value in re.findall(
        r'^  (\w+)\* = ("(?:[^"\\]|\\.)*"(?:\s*&\s*"(?:[^"\\]|\\.)*")*)',
        (REPO_ROOT / "src" / "ct" / "cli" / "ct_cli_texts.nim").read_text(encoding="utf-8"),
        re.MULTILINE,
    )
}


def _extract_attr(line: str, name: str) -> str:
    """Extracts `<name> = ...` from a Nim clispec declaration line."""
    m = re.search(rf'\b{name}\s*=\s*', line)
    if not m:
        return ""
    rest = line[m.end():]
    if rest.startswith('"'):
        # Collect concatenated quoted strings separated by `&`
        pos = 0
        chunks: list[str] = []
        while pos < len(rest):
            while pos < len(rest) and rest[pos] in " \t":
                pos += 1
            if pos >= len(rest) or rest[pos] != '"':
                break
            pos += 1
            buf: list[str] = []
            while pos < len(rest):
                ch = rest[pos]
                if ch == '\\' and pos + 1 < len(rest):
                    buf.append(rest[pos + 1])
                    pos += 2
                elif ch == '"':
                    pos += 1
                    break
                else:
                    buf.append(ch)
                    pos += 1
            chunks.append("".join(buf))
            while pos < len(rest) and rest[pos] in " \t":
                pos += 1
            if pos < len(rest) and rest[pos] == '&':
                pos += 1
                continue
            break
        return "".join(chunks)
    if rest.startswith("'"):
        m2 = re.match(r"'([^']*)'", rest)
        return m2.group(1) if m2 else ""
    if rest.startswith("["):
        end = rest.find("]")
        return rest[1:end] if end > 0 else ""
    # bare scalar up to comma
    m3 = re.match(r"([^,]+)", rest)
    scalar = m3.group(1).strip() if m3 else ""
    return _CLI_TEXTS.get(scalar, scalar)


def _parse_ct_cli_nim(src_path: Path) -> dict[str, Any]:
    lines = src_path.read_text(encoding="utf-8").splitlines()

    # Hand-curated production descriptions & examples for core commands (sourced from ct_cli.md)
    cmd_meta: dict[str, dict[str, Any]] = {
        "record": {
            "group": "Recording & Replay",
            "help": "Record a program execution into a CodeTracer trace container.",
            "examples": [
                {
                    "title": "Record a native binary into a trace folder",
                    "commandSh": "ct record -o ./my-trace -- ./target/debug/my_app --flag",
                    "help": "Place ct record options before `--` and target program arguments after `--`.",
                },
                {
                    "title": "Record a portable MCR trace for cross-machine replay",
                    "commandSh": "ct record --portable -o ./portable-trace -- ./build/server --port 8080",
                    "help": "Embeds mapped binaries, shared libraries, and DWARF symbols into the `.ct` container.",
                },
                {
                    "title": "Record a long-lived HTTP server for live request inspection",
                    "commandSh": "ct record --server --lang python -o ./py-server server.py",
                    "help": "Keeps the container readable while running so `ct replay -t ./py-server` streams incoming requests.",
                },
            ],
        },
        "replay": {
            "group": "Recording & Replay",
            "help": "Open and replay a recorded trace in the Desktop GUI, Terminal UI, or Web UI.",
            "examples": [
                {
                    "title": "Replay a trace folder in the Desktop GUI",
                    "commandSh": "ct replay --trace-folder=./my-trace",
                },
                {
                    "title": "Replay a recording by short UUIDv7 prefix",
                    "commandSh": "ct replay --id=0196f8a2",
                },
                {
                    "title": "Follow live HTTP request spans in a growing server recording",
                    "commandSh": "ct replay --trace-folder=./py-server --follow-request-spans=1",
                },
            ],
        },
        "run": {
            "group": "Recording & Replay",
            "help": "Record a program (or open an existing trace path/ID) and immediately launch the replay UI.",
            "examples": [
                {
                    "title": "Record and immediately open a Python script",
                    "commandSh": "ct run ./app.py --input sample.csv",
                },
            ],
        },
        "host": {
            "group": "Recording & Replay",
            "help": "Serve a recorded trace over HTTP to a local or remote browser tab.",
            "examples": [
                {
                    "title": "Host a `.ct` container on a fixed local port",
                    "commandSh": "ct host --trace-path=./my-trace --port 8090 --bind 127.0.0.1",
                },
            ],
        },
        "print": {
            "group": "Inspection & Diagnostics",
            "help": "Stream or verify recorded trace events directly on the command line.",
            "examples": [
                {
                    "title": "Print HTTP events from a server trace as JSON",
                    "commandSh": "ct print ./py-server --filter http --format json --limit 50",
                },
                {
                    "title": "Check in CI that a recording is readable (exit 0 if the checks pass, 1 if not)",
                    "commandSh": "ct print ./my-trace --verify",
                },
            ],
        },
        "review": {
            "group": "LiveDiff & Code Review",
            "help": "Open a LiveDiff review dataset (`review.json` directory) in the Desktop GUI.",
            "examples": [
                {
                    "title": "Open a collected LiveDiff review dataset",
                    "commandSh": "ct review ./review-out",
                },
            ],
        },
        "trace": {
            "group": "Trace Processing",
            "help": "Post-process `.ct` trace containers (extract graphics streams, export portable bundles, prepare OmniscientDB).",
            "examples": [
                {
                    "title": "Export a portable `.ct` bundle with embedded symbols",
                    "commandSh": "ct trace export --portable -o ./bug-portable.ct ./my-trace",
                },
                {
                    "title": "Extract recorded graphics API frames for Visual Replay",
                    "commandSh": "ct trace extract-gfx -o ./gfx-out ./my-trace",
                },
            ],
        },
        "gfx-replay": {
            "group": "Trace Processing",
            "help": "Launch the Visual Replay graphics player on an extracted graphics stream directory.",
            "examples": [
                {
                    "title": "Start the Visual Replay HTTP player",
                    "commandSh": "ct gfx-replay --gfx-stream ./gfx-out --http --port 8120",
                },
            ],
        },
        "upload": {
            "group": "Sharing & CI",
            "help": "Upload a recorded trace or LiveDiff review dataset to CodeTracer Cloud (supports client-side encryption).",
            "examples": [
                {
                    "title": "Upload a recording with client-side encryption",
                    "commandSh": "ct upload -t ./my-trace --encrypt --password-stdin < secret.txt",
                },
                {
                    "title": "Share a LiveDiff review dataset within your organization",
                    "commandSh": "ct upload --artifact ./review-out --kind review-dataset --visibility tenant",
                },
            ],
        },
        "download": {
            "group": "Sharing & CI",
            "help": "Download a shared trace or review dataset by URL.",
            "examples": [
                {
                    "title": "Download a shared recording",
                    "commandSh": "ct download https://api.codetracer.com/t/0196f8a2",
                },
            ],
        },
        "ci": {
            "group": "Sharing & CI",
            "help": "Manage CodeTracer CI runs, BPF process monitoring, and recorded CI jobs.",
            "examples": [
                {
                    "title": "Run a CI test command with recording and automatic upload",
                    "commandSh": "ct ci run --record --label 'checkout-tests' -- pytest tests/test_checkout.py",
                },
            ],
        },
        "doctor": {
            "group": "Setup & Maintenance",
            "help": "Probe installed language recorders or check terminal graphics/Unicode capabilities.",
            "examples": [
                {
                    "title": "Verify Python recorder installation",
                    "commandSh": "ct doctor python",
                },
                {
                    "title": "Inspect terminal capabilities for the TUI",
                    "commandSh": "ct doctor terminal",
                },
            ],
        },
        "list": {
            "group": "Inspection & Diagnostics",
            "help": "List local or remote recordings in text or JSON format.",
            "examples": [
                {
                    "title": "List local recordings as JSON",
                    "commandSh": "ct list --format json local",
                },
            ],
        },
        "login": {
            "group": "Sharing & CI",
            "help": "Authenticate `ct` with a CodeTracer Cloud or self-hosted server and optionally set a default organization.",
            "examples": [
                {
                    "title": "Sign in and pin a default organization",
                    "commandSh": "ct login --default-org acme-eng",
                },
            ],
        },
        "install": {
            "group": "Setup & Maintenance",
            "help": "Install `ct` onto PATH, register desktop entries, and configure optional BPF/Agent Harbor components.",
            "examples": [
                {
                    "title": "Install `ct` without modifying Linux `.desktop` entries",
                    "commandSh": "ct install --no-desktop",
                },
            ],
        },
        "plugins": {
            "group": "Setup & Maintenance",
            "help": "Inspect installed CodeTracer plugins, permissions, load status, and recent faults.",
            "examples": [
                {
                    "title": "Show plugin status and permissions",
                    "commandSh": "ct plugins status",
                },
            ],
        },
        "completion": {
            "group": "Setup & Maintenance",
            "help": "Print a dynamic shell completion script for bash, zsh, fish, or PowerShell.",
            "examples": [
                {
                    "title": "Enable bash completions",
                    "commandSh": "eval \"$(ct completion bash)\"",
                },
            ],
        },
    }

    # Commands that are internal plumbing / hidden in user-facing docs
    skip_cmds = {
        "noCommand",
        "electron",
        "start_backend",
        "trace-metadata",
        "ct-describe-commands",
        "ct-help",
        "help",
        "arb",
        "remote",
        "console",
        "build",
        "index-diff",
        "edit",
        "import",
        "record-test",
        "set-default-org",
        "get-default-org",
        "activate",
        "check-license",
    }

    root_params: list[dict[str, Any]] = []
    commands: list[dict[str, Any]] = []
    stack: list[tuple[int, dict[str, Any]]] = []

    def parse_param_line(stripped: str) -> dict[str, Any] | None:
        m = re.match(r"^(boolFlag|flag|pos)\s+([A-Za-z0-9_]+)\s+is\s+([^,]+)(.*)$", stripped)
        if not m:
            return None
        decl_kind, field_name, nim_type, tail = m.group(1), m.group(2), m.group(3).strip(), m.group(4)

        # Skip Playwright/internal test flags from root
        if field_name in {"inspect", "remoteDebuggingPort", "remoteDebuggingPipe", "storeTraceFolderForPid", "recordStoreTraceFolderForPid"}:
            return None

        cli_name_match = re.search(r'perSource\s*=\s*\[[^\]]*cli\s*=\s*"([^"]+)"', tail)
        cli_name = cli_name_match.group(1) if cli_name_match else re.sub(r"([A-Z])", r"-\1", field_name).lower().lstrip("-")
        short_ch = _extract_attr(tail, "short")
        help_text = _extract_attr(tail, "help")
        long_help = _extract_attr(tail, "longHelp")
        default_val = _extract_attr(tail, "default")
        required = _extract_attr(tail, "required") == "true"
        rest = _extract_attr(tail, "rest") == "true"
        repeated = _extract_attr(tail, "repeated") == "true"
        env_raw = _extract_attr(tail, "env")
        env_vars = [f"CODETRACER_{e.strip().strip('\"')}" for e in env_raw.split(",") if e.strip()] if env_raw else []
        vals_raw = _extract_attr(tail, "values")
        choices = [v.strip().strip('"') for v in vals_raw.split(",") if v.strip()] if vals_raw else []

        clean_type = nim_type.replace("Option[", "").replace("seq[", "").rstrip("]")
        if clean_type == "OmniscientDbMode":
            choices = ["off", "on", "lazy", "pre-prepared"]
            clean_type = "enum"

        if decl_kind == "pos":
            param: dict[str, Any] = {
                "name": cli_name,
                "kind": "positional",
                "valueMode": "required",
                "valueName": clean_type,
                "metavar": f"<{cli_name}>",
                "required": _extract_attr(tail, "required") != "false",
                "rest": rest or repeated,
                "help": help_text,
            }
            if long_help:
                param["longHelp"] = long_help
            if default_val:
                param["default"] = default_val
            if choices:
                param["choices"] = choices
            if env_vars:
                param["envVars"] = env_vars
            return param

        spellings = [f"--{cli_name}"]
        if short_ch and len(short_ch) == 1:
            spellings.append(f"-{short_ch}")

        is_bool = decl_kind == "boolFlag"
        param = {
            "name": cli_name,
            "kind": "flag",
            "spellings": spellings,
            "valueMode": "none" if is_bool else "required",
            "valueName": "bool" if is_bool else clean_type,
            "metavar": "" if is_bool else f"<{cli_name}>",
            "required": required,
            "help": help_text,
        }
        if is_bool and default_val == "true":
            param["negation"] = f"--no-{cli_name}"
        if long_help:
            param["longHelp"] = long_help
        if default_val:
            param["default"] = default_val
        if choices:
            param["choices"] = choices
        if env_vars:
            param["envVars"] = env_vars
        if "Mutually exclusive with --password-file" in help_text:
            param["conflictsWith"] = ["password-file"]
        return param

    for raw in lines:
        if not raw.strip() or raw.strip().startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        stripped = raw.strip()

        if stripped.startswith("subcmd "):
            m = re.match(r'^subcmd\s+"([^"]+)"(.*)$', stripped)
            if not m:
                continue
            cname = m.group(1)
            ctail = m.group(2)
            while stack and stack[-1][0] >= indent:
                stack.pop()
            if cname in skip_cmds or "visibility = hidden" in ctail:
                stack.append((indent, {"_skip": True}))
                continue
            meta = cmd_meta.get(cname, {})
            cmd_obj: dict[str, Any] = {
                "name": cname,
                "help": _extract_attr(ctail, "help") or meta.get("help", f"Run `ct {cname}`."),
                "group": meta.get("group", "Commands"),
                "parameters": [],
                "commands": [],
            }
            if "examples" in meta:
                cmd_obj["examples"] = meta["examples"]
            if stack:
                parent = stack[-1][1]
                if not parent.get("_skip"):
                    parent["commands"].append(cmd_obj)
            else:
                commands.append(cmd_obj)
            stack.append((indent, cmd_obj))
            continue

        while stack and indent <= stack[-1][0]:
            stack.pop()

        p = parse_param_line(stripped)
        if p is None:
            continue
        if not stack:
            root_params.append(p)
        else:
            cur = stack[-1][1]
            if not cur.get("_skip"):
                cur["parameters"].append(p)

    # Enrich `review` with its real subcommands (`collect`, `inspect`) from review_cli.nim / ct_cli.md
    for c in commands:
        if c["name"] == "review":
            c["commands"] = [
                {
                    "name": "collect",
                    "help": "Build a self-contained LiveDiff review dataset (`review.json`) from a git diff and recorded traces.",
                    "parameters": [
                        {"name": "repo", "kind": "flag", "spellings": ["--repo"], "valueMode": "required", "valueName": "dir", "metavar": "<dir>", "help": "Path to the git repository root."},
                        {"name": "diff", "kind": "flag", "spellings": ["--diff"], "valueMode": "required", "valueName": "revrange", "metavar": "<base..head>", "help": "Git revision range to diff (e.g. `main..HEAD`). Mutually exclusive with `--diff-file`.", "conflictsWith": ["diff-file"]},
                        {"name": "diff-file", "kind": "flag", "spellings": ["--diff-file"], "valueMode": "required", "valueName": "file", "metavar": "<path>", "help": "Path to a unified diff file. Mutually exclusive with `--diff`.", "conflictsWith": ["diff"]},
                        {"name": "recordings", "kind": "flag", "spellings": ["--recordings"], "valueMode": "required", "valueName": "dir", "metavar": "<dir>", "required": True, "help": "Directory containing recorded traces to index into the review dataset."},
                        {"name": "output", "kind": "flag", "spellings": ["--output", "-o"], "valueMode": "required", "valueName": "dir", "metavar": "<dir>", "required": True, "help": "Output directory where `review.json` and `manifest.dr` are written."},
                    ],
                    "examples": [
                        {
                            "title": "Collect a LiveDiff review dataset from git diff",
                            "commandSh": "ct review collect --repo . --diff main..HEAD --recordings ./traces -o ./review-out",
                        },
                    ],
                },
                {
                    "name": "inspect",
                    "help": "Inspect a native `rr` LiveDiff review dataset from the terminal.",
                    "parameters": [
                        {"name": "dataset", "kind": "positional", "valueMode": "required", "valueName": "path", "metavar": "<path>", "required": True, "help": "Path to a native `rr` LiveDiff review dataset directory."},
                    ],
                },
            ]

    # Add real `ct test` command family from ct_test / ct_cli.md
    commands.append(
        {
            "name": "test",
            "group": "Testing & Certificates",
            "help": "Discover workspace tests, run tests with content-bound test certificates, verify coverage, or run trace-based incremental test selection.",
            "parameters": [
                {"name": "incremental", "kind": "flag", "spellings": ["--incremental"], "valueMode": "none", "valueName": "bool", "help": "Run only tests whose recorded traces touch modified source lines."},
                {"name": "language", "kind": "flag", "spellings": ["--language"], "valueMode": "required", "valueName": "enum", "metavar": "<lang>", "choices": ["python", "ruby", "native"], "help": "Recorder language for `--incremental` test selection."},
                {"name": "program", "kind": "flag", "spellings": ["--program"], "valueMode": "required", "valueName": "path", "metavar": "<path>", "help": "Target test suite entry point for `--incremental` runs."},
            ],
            "commands": [
                {
                    "name": "discover",
                    "help": "List test suites discovered from `.codetracer/test.toml` in a workspace.",
                    "parameters": [
                        {"name": "workspace", "kind": "flag", "spellings": ["--workspace"], "valueMode": "required", "valueName": "dir", "metavar": "<dir>", "default": ".", "help": "Workspace root directory."},
                    ],
                },
                {
                    "name": "run",
                    "help": "Run discovered workspace tests via `ct-test` and issue a content-bound test certificate on pass.",
                    "parameters": [
                        {"name": "workspace", "kind": "flag", "spellings": ["--workspace"], "valueMode": "required", "valueName": "dir", "metavar": "<dir>", "default": ".", "help": "Workspace root directory."},
                        {"name": "no-certificate", "kind": "flag", "spellings": ["--no-certificate"], "valueMode": "none", "valueName": "bool", "help": "Run tests without writing a certificate to the local certificate store."},
                    ],
                },
                {
                    "name": "verify",
                    "help": "Verify that a valid passing test certificate covers the staged tree, worktree, or a specific commit.",
                    "parameters": [
                        {"name": "staged", "kind": "flag", "spellings": ["--staged"], "valueMode": "none", "valueName": "bool", "help": "Verify certificates against the git index (staged tree).", "conflictsWith": ["worktree", "commit"]},
                        {"name": "worktree", "kind": "flag", "spellings": ["--worktree"], "valueMode": "none", "valueName": "bool", "help": "Verify certificates against the current working tree.", "conflictsWith": ["staged", "commit"]},
                        {"name": "commit", "kind": "flag", "spellings": ["--commit"], "valueMode": "required", "valueName": "rev", "metavar": "<rev>", "help": "Verify certificates against a specific git commit SHA or ref.", "conflictsWith": ["staged", "worktree"]},
                    ],
                },
            ],
            "examples": [
                {
                    "title": "Run workspace tests and verify staged tree coverage",
                    "commandSh": "ct test run --workspace . && ct test verify --staged",
                },
                {
                    "title": "Run incremental Python test selection",
                    "commandSh": "ct test --incremental --language python --program tests/",
                },
            ],
        }
    )

    # Order commands logically: core recording/replay first, then review, test, trace, upload/ci, doctor/completion
    order = [
        "record", "replay", "run", "host", "print",
        "review", "test", "trace", "gfx-replay",
        "upload", "download", "ci", "list",
        "doctor", "login", "install", "plugins", "completion",
    ]
    rank = {name: i for i, name in enumerate(order)}
    commands.sort(key=lambda c: (rank.get(c["name"], 999), c["name"]))

    # Remove empty subcommands arrays
    def _clean(cmd: dict[str, Any]) -> None:
        if not cmd.get("commands"):
            cmd.pop("commands", None)
        else:
            for s in cmd["commands"]:
                _clean(s)

    for c in commands:
        _clean(c)

    return {
        "schema": "cli-ref/1",
        "program": "ct",
        "version": "0.3",
        "summary": "CodeTracer command-line interface for recording executions, time-travel replay, LiveDiff code review, workspace test certificates, and CI automation.",
        "parsing": {
            "flagMatching": "ignoreStyle",
            "commandMatching": "ignoreStyle",
            "rules": [
                "Place `ct` options before `--` and target program flags after `--`.",
                "One-letter flags are case-sensitive (`-T` is distinct from `-t`).",
                "Both `--flag value` and `--flag=value` (or `--flag:value`) forms are accepted.",
            ],
        },
        "exitCodes": [
            {"code": 0, "name": "OK", "severity": "success", "meaning": "Command completed successfully (or the checks passed).", "recovery": "No action required."},
            {"code": 1, "name": "RUNTIME_ERROR", "severity": "error", "meaning": "Recording, replay, upload, or quality verification failed.", "recovery": "Inspect stderr diagnostics or run `ct doctor` to verify recorder and runtime readiness."},
            {"code": 2, "name": "USAGE_ERROR", "severity": "warning", "meaning": "Invalid command-line flags, missing required argument, or mutually exclusive options.", "recovery": "Run `ct <subcommand> --help` and place program arguments after `--`."},
        ],
        "command": {
            "name": "ct",
            "help": "Time-travel debugger CLI — record once, replay anywhere.",
            "parameters": root_params,
            "commands": commands,
            "examples": [
                {
                    "title": "Record and replay a native program",
                    "commandSh": "ct record -o ./trace -- ./app && ct replay --trace-folder=./trace",
                },
            ],
        },
    }


# ---------------------------------------------------------------------------
# 2. MCP & JSON-RPC Extractor (src/backend-manager/src/*.rs -> MCP JSON)
# ---------------------------------------------------------------------------

def _extract_rust_json_macro(rs_text: str, fn_name: str) -> dict[str, Any]:
    """Extracts the `json!({ ... })` body of a Rust schema function."""
    m = re.search(rf"fn\s+{re.escape(fn_name)}\s*\(\)\s*->\s*Value\s*\{{", rs_text)
    if not m:
        raise ValueError(f"Could not find Rust function {fn_name}")
    jstart = rs_text.find("json!(", m.end())
    if jstart < 0:
        raise ValueError(f"Could not find json!( in {fn_name}")
    brace_start = rs_text.find("{", jstart)
    depth = 0
    in_str = False
    esc = False
    i = brace_start
    while i < len(rs_text):
        ch = rs_text[i]
        if in_str:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                in_str = False
        else:
            if ch == '"':
                in_str = True
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    raw = rs_text[brace_start : i + 1]
                    break
        i += 1
    else:
        raise ValueError(f"Unclosed json! block in {fn_name}")

    # Substitute Rust constants & syntax quirks into strict JSON
    subs = {
        "TRACE_PATH_DESCRIPTION": json.dumps(
            "Path to a `.ct` trace folder, or an observability dive-in URL (as for `exec_script`)."
        ),
        "BUDGET_DESCRIPTION": json.dumps(
            "Most tokens the answer may use (estimated as characters / 4), 200 to 8000, default 1500. The answer never exceeds it; a value outside the range is refused."
        ),
        "MIN_BUDGET": "200",
        "DEFAULT_BUDGET": "1500",
        "MAX_BUDGET": "8000",
        "DEFAULT_MAX_HOPS": "12",
        "MAX_MAX_HOPS": "40",
    }
    for k, v in subs.items():
        raw = re.sub(rf"\b{k}\b", lambda _m, val=v: val, raw)
    # Rust unicode escapes `\u{2039}` -> JSON `\u2039`
    raw = re.sub(r"\\u\{([0-9a-fA-F]{4})\}", r"\\u\1", raw)
    # Remove Rust trailing commas before `}` or `]`
    raw = re.sub(r",\s*([}\]])", r"\1", raw)
    return json.loads(raw)


def _extract_mcp_manifest() -> dict[str, Any]:
    bm = REPO_ROOT / "src" / "backend-manager" / "src"
    mcp_rs = (bm / "mcp_server.rs").read_text(encoding="utf-8")
    digest_rs = (bm / "agent_digest_tools.rs").read_text(encoding="utf-8")
    boundary_rs = (bm / "boundary_tools.rs").read_text(encoding="utf-8")

    specs = [
        (digest_rs, "get_recording_digest_tool", "Digest & Failure Analysis", "Token-budgeted recording overview", {"readOnlyHint": True, "idempotentHint": True}),
        (digest_rs, "get_failure_path_tool", "Digest & Failure Analysis", "Backward causal failure chain", {"readOnlyHint": True, "idempotentHint": True}),
        (mcp_rs, "get_value_origin_tool", "Value Origin", "Full backward OriginChain for a variable", {"readOnlyHint": True, "idempotentHint": True}),
        (mcp_rs, "resolve_variable_step_tool", "Value Origin", "First backward assignment hop for a variable", {"readOnlyHint": True, "idempotentHint": True}),
        (mcp_rs, "exec_script_tool", "Scripted & Direct Queries", "Run a confined Python replay script", {"readOnlyHint": True, "idempotentHint": False}),
        (mcp_rs, "trace_info_tool", "Scripted & Direct Queries", "Get recording metadata and counts", {"readOnlyHint": True, "idempotentHint": True}),
        (mcp_rs, "list_source_files_tool", "Scripted & Direct Queries", "List recorded source file paths", {"readOnlyHint": True, "idempotentHint": True}),
        (mcp_rs, "read_source_file_tool", "Scripted & Direct Queries", "Read a recorded source file", {"readOnlyHint": True, "idempotentHint": True}),
        (mcp_rs, "find_recordings_by_window_tool", "Scripted & Direct Queries", "Discover recordings in a time window via Jaeger/Tempo", {"readOnlyHint": True, "openWorldHint": True}),
        (mcp_rs, "find_recording_by_id_tool", "Scripted & Direct Queries", "Look up a recording by UUIDv7 recording_id", {"readOnlyHint": True, "openWorldHint": True}),
        (boundary_rs, "list_boundary_sessions_tool", "Browser Boundary Sessions", "List recorded browser sessions for a site", {"readOnlyHint": True, "openWorldHint": True}),
        (boundary_rs, "get_session_narrative_tool", "Browser Boundary Sessions", "Step-by-step visitor session narrative", {"readOnlyHint": True, "idempotentHint": True}),
        (boundary_rs, "get_boundary_events_tool", "Browser Boundary Sessions", "Decoded browser boundary records by seq range", {"readOnlyHint": True, "idempotentHint": True}),
        (boundary_rs, "materialize_session_tool", "Browser Boundary Sessions", "Replay a browser session into a JavaScript trace", {"readOnlyHint": False, "idempotentHint": True}),
        (boundary_rs, "get_divergence_report_tool", "Browser Boundary Sessions", "Report replay fidelity or first divergence", {"readOnlyHint": True, "idempotentHint": True}),
    ]

    tools: list[dict[str, Any]] = []
    for src_text, fn_name, ns, title, annotations in specs:
        t = _extract_rust_json_macro(src_text, fn_name)
        if isinstance(t.get("description"), str):
            t["description"] = t["description"].replace("trace.goto_ticks()", "`trace.goto_ticks()`")
        t["namespace"] = ns
        t["title"] = title
        t["annotations"] = annotations
        tools.append(t)

    return {
        "mcpVersion": "2025-06-18",
        "title": "CodeTracer MCP & JSON-RPC Reference",
        "version": "2025-06-18",
        "description": "Stdio JSON-RPC 2.0 Model Context Protocol (MCP) server built into `session-manager trace mcp`. Exposes 15 trace-analysis and browser boundary-session tools, 3 resource templates, and the `trace_query_api` prompt.",
        "transports": ["stdio"],
        "auth": {
            "summary": "Local traces require no credentials. Remote dive-in URLs and Browser Boundary Session tools authenticate to `CODETRACER_CI_BASE_URL` using `CODETRACER_GATEWAY_TOKEN` (`traces:read` scope from `ct login`).",
        },
        "tools": tools,
        "resourceTemplates": [
            {
                "name": "Trace Info",
                "uriTemplate": "trace://{trace_path}/info",
                "mimeType": "application/json",
                "title": "Loaded trace metadata JSON",
                "description": "Returns language, source file list, and event counts for a trace loaded in the current MCP server session.",
            },
            {
                "name": "Source File",
                "uriTemplate": "trace://{trace_path}/source/{file_path}",
                "mimeType": "text/plain",
                "title": "Recorded source file contents",
                "description": "Reads an embedded source file (or host file when `--allow-host-source-reads` is enabled) listed in a loaded trace.",
            },
            {
                "name": "Boundary Session Narrative",
                "uriTemplate": "boundary://{recording_id}/narrative",
                "mimeType": "application/json",
                "title": "Steps-granularity browser session narrative",
                "description": "Exposes the `steps` granularity narrative for a recorded browser boundary session wrapped in the untrusted-content envelope.",
            },
        ],
        "prompts": [
            {
                "name": "trace_query_api",
                "title": "CodeTracer Trace Query API Reference",
                "description": "Injects a concise reference for the Python `trace` SDK (navigation, watchpoints, tracepoints, value origin, and digest helpers) into an agent context window.",
                "arguments": [],
            },
        ],
        "errors": [
            {"code": -32700, "name": "ParseError", "summary": "Malformed JSON-RPC 2.0 frame", "description": "Input line could not be parsed as valid JSON.", "retryable": False},
            {"code": -32600, "name": "InvalidRequest", "summary": "Invalid JSON-RPC request object", "description": "Missing `jsonrpc: \"2.0\"` or `method` field.", "retryable": False},
            {"code": -32601, "name": "MethodNotFound", "summary": "Unknown MCP method or tool", "description": "Requested method or tool is not registered or was excluded via `--tools`.", "retryable": False},
            {"code": -32602, "name": "InvalidParams", "summary": "Invalid tool arguments", "description": "Required argument missing, `budget_tokens` outside 200..8000, `timeout_seconds` > 600, or disallowed URL origin.", "retryable": False},
            {"code": -32603, "name": "InternalError", "summary": "Backend or script execution failure", "description": "Replay daemon error, confined script timeout, or trace container read error.", "retryable": True},
        ],
    }


# ---------------------------------------------------------------------------
# 3. Python SDK Extractor (python-api/codetracer/*.py -> griffe JSON)
# ---------------------------------------------------------------------------

def _unparse(node: ast.AST | None) -> str:
    if node is None:
        return ""
    return ast.unparse(node)


def _unparse_type(node: ast.AST | None) -> str:
    raw = _unparse(node)
    if not raw:
        return ""
    # Unquote Python PEP-484 forward-reference string literals (e.g. 'Trace' -> Trace)
    return re.sub(r"'([A-Za-z_][A-Za-z0-9_.\[\], |]*)'", r"\1", raw)



def _clean_rst(text: str) -> str:
    """Normalizes Sphinx/RST inline markup into clean Markdown inline code & prose."""
    if not text:
        return ""
    # Replace :role:`target` or :role:`label <target>` with `target`
    text = re.sub(r":[a-zA-Z0-9_]+:`([^`<>]+?)(?:\s*<[^>]+>)?`", r"`\1`", text)
    # Replace double backticks ``code`` with single backticks `code`
    text = re.sub(r"``([^`]+)``", r"`\1`", text)
    # Replace Sphinx italic parameter refs *name* (not inside backticks) with `name`
    parts = text.split("`")
    for idx in range(0, len(parts), 2):
        # Single-identifier RST parameter/symbol refs *name* -> `name`
        parts[idx] = re.sub(r"(?<!\w)\*([A-Za-z_][A-Za-z0-9_.]*)\*(?!\w)", r"`\1`", parts[idx])
        # Multi-word RST/Markdown italic emphasis *current position* -> plain prose
        parts[idx] = re.sub(r"(?<!\*)\*([^*\n]+?)\*(?!\*)", r"\1", parts[idx])
    text = "`".join(parts)
    # Collapse whitespace cleanly
    text = re.sub(r"\s+", " ", text).strip()
    return text


def _parse_python_docstring(raw_doc: str) -> tuple[str, dict[str, str], str, list[str]]:
    """Splits a Python docstring into (clean_summary_md, {param_name: desc}, return_doc, raises_items)."""
    if not raw_doc:
        return "", {}, "", []
    lines = raw_doc.splitlines()
    summary_lines: list[str] = []
    returns_lines: list[str] = []
    raises_lines: list[str] = []
    param_descs: dict[str, str] = {}

    section = "summary"
    cur_param = ""
    cur_buf: list[str] = []

    def flush_param() -> None:
        nonlocal cur_param, cur_buf
        if cur_param and cur_buf:
            param_descs[cur_param] = _clean_rst(" ".join(cur_buf))
        cur_param = ""
        cur_buf = []

    for line in lines:
        s = line.strip()
        if s in {"Parameters:", "Args:", "Arguments:"}:
            flush_param()
            section = "params"
            continue
        if s in {"Returns:", "Return:"}:
            flush_param()
            section = "returns"
            continue
        if s in {"Raises:", "Raise:"}:
            flush_param()
            section = "raises"
            continue
        if s in {"Notes:", "Note:", "Examples:", "Example:", "Attributes:"}:
            flush_param()
            section = "other"
            continue
        if s.startswith("---") or s.startswith("==="):
            continue

        if section == "summary":
            summary_lines.append(s)
        elif section == "params":
            if not s:
                continue
            m = re.match(r"^([*]{0,2}[A-Za-z_][A-Za-z0-9_]*)(?:\s*\([^)]*\))?\s*:\s*(.*)$", s)
            if m and (len(line) - len(line.lstrip()) <= 4):
                flush_param()
                cur_param = m.group(1)
                rest = m.group(2).strip()
                if rest:
                    cur_buf.append(rest)
            elif cur_param:
                cur_buf.append(s)
        elif section == "returns":
            if s:
                returns_lines.append(s)
        elif section == "raises":
            if s:
                raises_lines.append(line)

    flush_param()

    summary = _clean_rst(" ".join(x for x in summary_lines if x))
    return_doc = _clean_rst(" ".join(returns_lines)) if returns_lines else ""

    raises_items: list[str] = []
    cur_exc: str | None = None
    cur_exc_buf: list[str] = []

    def flush_exc() -> None:
        nonlocal cur_exc, cur_exc_buf
        if cur_exc is not None:
            desc = _clean_rst(" ".join(cur_exc_buf)).strip()
            raises_items.append(f"{cur_exc}: {desc}" if desc else cur_exc)
        cur_exc = None
        cur_exc_buf = []

    for rline in raises_lines:
        rs = rline.strip()
        m_exc = re.match(r"^([A-Za-z_][A-Za-z0-9_.]*)\s*:\s*(.*)$", rs)
        if m_exc and (len(rline) - len(rline.lstrip()) <= 4):
            flush_exc()
            cur_exc = m_exc.group(1)
            rest = m_exc.group(2).strip()
            if rest:
                cur_exc_buf.append(rest)
        elif cur_exc is not None:
            cur_exc_buf.append(rs)
        elif rs:
            raises_items.append(_clean_rst(rs))
    flush_exc()

    return summary, param_descs, return_doc, raises_items


def _extract_fn(node: ast.FunctionDef | ast.AsyncFunctionDef) -> dict[str, Any]:
    labels: list[str] = []
    if isinstance(node, ast.AsyncFunctionDef):
        labels.append("async")
    for dec in node.decorator_list:
        d = _unparse(dec)
        if d in {"property", "staticmethod", "classmethod"}:
            labels.append(d)

    params: list[dict[str, Any]] = []
    args = node.args
    pos_args = list(args.posonlyargs) + list(args.args)
    num_pos_defaults = len(args.defaults)
    pos_default_offset = len(pos_args) - num_pos_defaults

    for idx, arg in enumerate(pos_args):
        if idx == 0 and arg.arg in {"self", "cls"}:
            continue
        p: dict[str, Any] = {"name": arg.arg}
        if arg.annotation is not None:
            p["annotation"] = _unparse_type(arg.annotation)
        if idx >= pos_default_offset:
            p["default"] = _unparse(args.defaults[idx - pos_default_offset])
        params.append(p)

    if args.vararg is not None:
        p = {"name": f"*{args.vararg.arg}"}
        if args.vararg.annotation is not None:
            p["annotation"] = _unparse_type(args.vararg.annotation)
        params.append(p)

    for kw_arg, kw_def in zip(args.kwonlyargs, args.kw_defaults):
        p = {"name": kw_arg.arg}
        if kw_arg.annotation is not None:
            p["annotation"] = _unparse_type(kw_arg.annotation)
        if kw_def is not None:
            p["default"] = _unparse(kw_def)
        params.append(p)

    if args.kwarg is not None:
        p = {"name": f"**{args.kwarg.arg}"}
        if args.kwarg.annotation is not None:
            p["annotation"] = _unparse_type(args.kwarg.annotation)
        params.append(p)

    raw_doc = ast.get_docstring(node) or ""
    clean_doc, param_descs, return_doc, raises_items = _parse_python_docstring(raw_doc)
    for p in params:
        pn = p["name"].lstrip("*")
        if pn in param_descs:
            p["description"] = param_descs[pn]
    fn_obj: dict[str, Any] = {
        "name": node.name,
        "kind": "function",
        "parameters": params,
        "returns": _unparse_type(node.returns),
        "docstring": {"value": clean_doc},
    }
    if return_doc:
        fn_obj["return_doc"] = return_doc
    if raises_items:
        fn_obj["raises"] = raises_items
    if labels:
        fn_obj["labels"] = labels
    return fn_obj


def _extract_python_sdk() -> dict[str, Any]:
    pkg_dir = REPO_ROOT / "python-api" / "codetracer"
    init_ast = ast.parse((pkg_dir / "__init__.py").read_text(encoding="utf-8"))
    pkg_doc = ast.get_docstring(init_ast) or "CodeTracer Trace Query API."

    # Public symbols exported in __init__.py in logical reading order (Types first to match sidebar)
    source_order = [
        ("trace.py", ["Trace", "open_trace"]),
        ("types.py", ["Location", "Variable", "Frame", "FlowStep", "Flow", "Loop", "Call", "Event", "Process", "ValueTrace", "ValueTraceStep", "MemoryDiffResult", "MemoryPageDiff"]),
        ("origin.py", ["OriginChain", "OriginHop", "OperandSnapshot", "FrameTransition", "Terminator", "OriginMetrics", "OriginKind", "TerminatorKind", "FrameTransitionKind"]),
        ("exceptions.py", ["TraceError", "TraceNotFoundError", "NavigationError", "ExpressionError"]),
    ]

    members: dict[str, Any] = {}
    for filename, wanted in source_order:
        tree = ast.parse((pkg_dir / filename).read_text(encoding="utf-8"))
        defs: dict[str, ast.AST] = {}
        for node in tree.body:
            if isinstance(node, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
                defs[node.name] = node
        for sym_name in wanted:
            node = defs.get(sym_name)
            if node is None:
                continue
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                members[sym_name] = _extract_fn(node)
            elif isinstance(node, ast.ClassDef):
                cls_members: dict[str, Any] = {}
                for child in node.body:
                    if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                        if child.name.startswith("_"):
                            continue
                        cls_members[child.name] = _extract_fn(child)
                members[sym_name] = {
                    "name": sym_name,
                    "kind": "class",
                    "docstring": {"value": _parse_python_docstring(ast.get_docstring(node) or "")[0]},
                    "members": cls_members,
                }

    return {
        "name": "codetracer",
        "kind": "module",
        "docstring": {
            "value": (
                f"{pkg_doc}\n\n"
                "Programmatic Python SDK for opening recorded `.ct` traces, stepping forward and "
                "backward through execution, evaluating expressions, querying Omniscience Flow "
                "values, walking backward `OriginChain` provenance, and generating token-budgeted "
                "recording digests. Pre-bound as `trace` inside `session-manager trace exec` and "
                "the MCP `exec_script` tool."
            )
        },
        "members": members,
    }


def main() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)

    cli_spec = _parse_ct_cli_nim(REPO_ROOT / "src" / "ct" / "cli" / "ct_cli_description.nim")
    (OUT_DIR / "ct_cli.cli.json").write_text(
        json.dumps(cli_spec, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )

    mcp_spec = _extract_mcp_manifest()
    (OUT_DIR / "mcp_tools.mcp.json").write_text(
        json.dumps(mcp_spec, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )

    py_spec = _extract_python_sdk()
    (OUT_DIR / "python_sdk.griffe.json").write_text(
        json.dumps(py_spec, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )

    print(
        f"Extracted: {len(cli_spec['command']['commands'])} CLI commands, "
        f"{len(mcp_spec['tools'])} MCP tools + {len(mcp_spec['resourceTemplates'])} resources, "
        f"{len(py_spec['members'])} Python SDK top-level symbols."
    )


if __name__ == "__main__":
    main()
