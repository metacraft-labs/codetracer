## Command-line interface

This page details some of the options, available to you through the `ct` CLI command.

### Usage

When you launch the CodeTracer GUI, it will offer you the option to also install the CodeTracer CLI. It provides convenient ways to create and load trace files from the command-line or to integrate CodeTracer with CI processes.

Run `ct --help` to see the full list of supported subcommands, but the most commonly used ones are the following:

`<application>` can be a source file or a project folder (depending on the language):

1. `ct run <application>` - Creates a recording and load it in CodeTracer with a single command.
1. `ct record <application>` - Creates a trace file that can be loaded later or shared. On Windows, `ct record` transparently routes through TTD; the underlying launcher requires an elevated shell.
1. `ct replay` - Launches the CodeTracer GUI with a previously recorded trace file. Common usages are:
   - `ct replay` - Opens a simple console-based dialog to choose what recording you want to replay.
   - `ct replay <program-name>` - Opens the last trace of an application.
   - `ct replay --id=<trace-id>` - Opens a trace by its trace id.
   - `ct replay --trace-folder=<trace-folder>` - Opens a trace by its trace folder.
1. `ct` - Launches the startup screen of the CodeTracer GUI.
1. `ct help`/`ct --help` - Gives you a help message.
1. `ct version`/`ct --version` - Returns the current version of CodeTracer.

Unlike other debuggers, where the debugger is attached to your application process, here you have to launch your application
through the CodeTracer CLI with commands like `ct run` or `ct record`(or through the user interface, which is documented in the next chapter).

Think of debugging your application with CodeTracer as recording a video and then replaying it in order to find
the information you need. This is why we use commands like `record` and `replay`.

For native graphics programs, visual recordings are produced by the MCR recorder and opened in the GUI as `.ct` files. See [Visual recordings](./visual_recordings.md) for the `ct record --use-interpose` workflow and the Frame Viewer, Pixel History, and Shader Debugger panels.

### Diagnostic reports

`ct report` puts together a local report about CodeTracer and your system, for you to look at and, if you choose, give to someone who helps you. Nothing is sent anywhere.

1. `ct report create` - Creates a report and lists its parts. By default it holds CodeTracer's version and your platform (operating system, its version, CPU and display server, with no host name or user name).
   - `ct report create --recording <folder>` - Also lists the recording in `<folder>`.
   - `ct report create --environment` - Also lists your environment variables.
   - `ct report create --component <name> --exit <how it stopped> [--log <file>]` - Also describes a component that failed, with the last lines of its log.
1. `ct report save <id> <file>` - Saves the report's parts that are ticked into the zip file `<file>`. It refuses a `<file>` that already exists.
   - `--include recording,environment` - Also saves those parts. They are never saved unless you name them.
   - `--exclude <part>,...` - Leaves those parts out.
1. `ct report list` - Lists the reports you have, by id.
1. `ct report delete <id>` - Deletes a report.

The parts are `versions`, `platform`, `failure`, `recording` and `environment`. Each `ct report` command first removes the reports that are older than 30 days.

A recording holds your program's data, and environment variables can hold secrets such as tokens and passwords. If you save a report with `--include recording` or `--include environment`, open the zip file and look at what is in it before you give it to anybody.

### Log records

`ct` can also write records about its own work, such as what it found out
about the program it is about to record. They are off by default and go to
standard error, so a command's standard output is the same with or without
them.

```bash
ct --debug record hello.py
ct --log-level info record hello.py
CODETRACER_LOG_LEVEL=debug ct record hello.py
```

- `--log-level <level>` (or `--log-level=<level>`) writes the records at that
  level and above. The levels are `trace`, `debug`, `info`, `notice`, `warn`,
  `error`, `fatal` and `none`.
- `--debug` is the same as `--log-level debug`.
- The flags go before the command: `ct --debug record hello.py`. In
  `ct record --debug hello.py` the flag belongs to `record`, which doesn't
  accept it.
- `CODETRACER_LOG_LEVEL=<level>` sets the level when no flag does. A level you
  give by flag is passed on to the programs `ct` starts.
- An unknown level given by flag is an error and `ct` exits with status 2. An
  unknown level in `CODETRACER_LOG_LEVEL` is ignored.

Each record is one line:

```text
DBG 2026-12-30 2:48:41.98+02:00 target assessed    kind= family=single-file isa=interpreted ...
```
