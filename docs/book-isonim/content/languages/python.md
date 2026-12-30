---
title: Python
description: Record Python scripts, virtual environments, pytest and unittest suites, and WSGI/ASGI servers on Linux with codetracer_python_recorder.
kind: tutorial
persona: P1
order: 2
---
# Python

Record Python scripts, test suites, and web servers on Linux using `codetracer_python_recorder`, then replay traces locally on Linux, macOS, or Windows.

## Platform scope

- **Linux:** Supported for recording Python scripts, `pytest` / `unittest` suites, and live WSGI/ASGI servers.
- **macOS & Windows:** Record inside a Linux container or remote Linux host and replay the trace locally (or attach over SSH via `ct replay --ui=tui`). See [Recording Programs & Containers](/core_debugging/recording_programs).

## 1. Install the Python recorder in your environment

`codetracer_python_recorder` has to be installed inside the virtual environment that runs your project. The recorder that is on PyPI today is too old for this version of CodeTracer. Python recording needs a newer one, which comes with the next release.

Check what `ct` finds:

```sh
ct doctor python
```

`ct doctor python` prints which interpreter `ct` resolves and whether `ct record` can use its `codetracer_python_recorder`. To target a specific virtual environment without activating it, set `CODETRACER_PYTHON_INTERPRETER`:

```sh
export CODETRACER_PYTHON_INTERPRETER=/path/to/venv/bin/python
```

## 2. Record a script or test suite

Record a standalone script:

```sh
ct record -o ./py-trace app.py -- --input sample.csv
```

Record a `pytest` or `unittest` run using the Python recorder module directly:

```sh
python -m codetracer_python_recorder -o ./pytest-trace --pytest tests/test_checkout.py -k test_refund
python -m codetracer_python_recorder -o ./unittest-trace --unittest tests.test_checkout
```

## 3. Replay in Desktop GUI or Terminal UI

```sh
ct replay --trace-folder=./py-trace
# Or in the terminal:
ct replay --ui=tui --trace-folder=./py-trace
```

## 4. Recording Python web servers

For Flask, Django, FastAPI, or any WSGI/ASGI server, use `--server --lang python` with your Python server entry-point script (for example a `server.py` calling `app.run(...)` or `uvicorn.run(...)`) to stream incoming HTTP requests into the Request Panel:

```sh
ct record --server --lang python -o ./py-server server.py
```

See [Live HTTP Request Tracking — Python](/live_replay/live_http_requests#python) for details.

## Next steps

- Inspect all Python recorder flags (`--activation-path`, `--trace-filter`, `--io-capture`) in the [Recorder CLI Reference](/reference/recorders#python-recorder).
- Query recorded Python traces programmatically with [[sym:open_trace]] and [[sym:Trace]] in the [Python SDK Reference](/reference/sdk).
- Trace any variable backward with [Value Origin Tracking](/core_debugging/value_origin_tracking).
