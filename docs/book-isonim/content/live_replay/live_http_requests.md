---
title: Live HTTP Request Tracking
description: Record running Python, Ruby, PHP, Elixir, JavaScript, and native HTTP servers and jump directly into incoming requests in the Request Panel.
order: 5
kind: how-to
persona: P2
---
# Live HTTP Request Tracking

Record a running web server with `ct record --server`, inspect incoming HTTP requests as rows in the **Request Panel**, and double-click any request to jump straight into its handler with full time-travel debugging.

## Recording a live server

Start your server under `ct record --server` in one terminal and attach CodeTracer in a second terminal while the server is still running:

```sh
# Terminal 1: record the running server script or binary
ct record --server --lang <lang> -o ./trace <server-script-or-binary> [-- <server-args>]

# Terminal 2: open the live recording
ct replay --trace-folder=./trace
```

- `--server` marks the process as long-running so stopping it with `Ctrl+C` finishes cleanly instead of being treated as a crash.
- `--` separates `ct record` options from flags passed to your server.
- `--lang` overrides language detection when needed (native binaries do not need `--lang`).

All incoming requests are recorded as intervals inside one trace, so you can step from a handler back into shared initialisation or middleware code.

## Language setups

### Python

Works with Flask, Django, FastAPI, and WSGI/ASGI applications on Linux after installing `codetracer_python_recorder` in the active environment. Pass your Python server entry-point script (for example a `server.py` calling `app.run(port=5000)` or `uvicorn.run(app, port=8000)`):

```sh
ct record --server --lang python -o ./py-server server.py
```

### Ruby

Works with Rails, Sinatra, and Rack server entry scripts on Linux:

```sh
ct record --server --lang ruby -o ./rb-server server.rb
```

### PHP

Works with PHP server scripts via `ct record --server`, as well as the built-in PHP `-S` server and `php-fpm` worker pools on Linux. Point `-o` (or `CODETRACER_OUTPUT_DIR`) at a parent directory when recording multi-worker pools so each worker writes its own container under that directory:

```sh
# Recording a PHP server entry script:
ct record --server --lang php -o ./php-server server.php

# Recording PHP's built-in -S development server directly with the Zend extension:
CODETRACER_ENABLED=1 CODETRACER_OUTPUT_DIR=./php-server \
  php -d extension=/path/to/codetracer.so -S localhost:8000 -t public/
```

### Elixir

Works with Elixir Plug/Cowboy server scripts via `ct record --server`, or Mix-launched Phoenix servers via `codetracer-beam-recorder` on Linux:

```sh
ct record --server --lang elixir -o ./ex-server server.exs
# Or for a Mix/Phoenix project:
codetracer-beam-recorder record --out-dir ./ex-server --source-dir ./lib -- mix phx.server
```

### JavaScript

Works with Express and Node.js HTTP servers on Linux:

```sh
ct record --server --lang javascript -o ./js-server server.js
```

### Native

Compiled native server binaries (built from C, C++, Rust, Go, or Nim — compile `.nim` files to a native executable first rather than passing `.nim` source directly) have no language middleware hook; CodeTracer's supervisor attaches request boundaries around native HTTP handlers:

```sh
ct record --server -o ./native-server -- ./target/debug/http_server --port 8080
```

For a native server, `-o` must name a folder that holds no recording yet.

## Opening a finished server recording

After stopping the server with `Ctrl+C`, open the trace at any time with `ct replay --trace-folder=./trace`. The Request Panel displays every captured request span identically to a live session.
