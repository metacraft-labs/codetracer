---
title: Ruby
description: Record Ruby scripts and Rails, Sinatra, or Rack servers on Linux and replay them with time-travel debugging in CodeTracer.
order: 7
kind: tutorial
persona: P1
---
# Ruby

Record Ruby scripts and Rack web applications on Linux using `codetracer-ruby-recorder`, then replay traces locally on Linux, macOS, or Windows.

## Platform scope

- **Linux:** Supported for recording scripts and live Rack/Rails servers.
- **macOS & Windows:** Record inside a Linux container or remote Linux host and replay the trace locally (or attach over SSH with `ct replay --ui=tui`). See [Recording Programs & Containers](/core_debugging/recording_programs).

## 1. Record a Ruby script

```sh
ct record main.rb
ct replay
```

Or record and open the Desktop GUI in one command:

```sh
ct run main.rb --verbose
```

## 2. Record a Rails, Sinatra, or Rack server

Record a running Ruby server script with `--server --lang ruby` and open the live trace in a second terminal to inspect incoming HTTP requests in the Request Panel:

```sh
# Terminal 1
ct record --server --lang ruby -o ./rb-trace server.rb

# Terminal 2
ct replay --trace-folder=./rb-trace
```

See [Live HTTP Request Tracking — Ruby](/live_replay/live_http_requests#ruby) for details on live server spans.
