# Building CodeTracer from Source

This contributor guide covers building CodeTracer and running its internal test suites from a local repository checkout. End users installing released or nightly binaries should use [docs.codetracer.com/get_started/installation](https://docs.codetracer.com/get_started/installation).

## Linux (and other Nix-based systems)

### Prerequisites

On systems that are not NixOS, install [Nix](https://nixos.org/download/) and [direnv](https://direnv.net/docs/hook.html).

### Building from source

1. Clone the repository with submodules:
   ```sh
   git clone https://github.com/metacraft-labs/codetracer.git --recursive
   cd codetracer
   ```
2. Enable flakes in `~/.config/nix/nix.conf` if not already set:
   ```text
   experimental-features = nix-command flakes
   ```
3. Enter the development shell and run the build:
   ```sh
   nix develop
   direnv allow
   just build
   ```
   The resulting binary is placed at `./src/build-debug-repro/bin/ct`.

## macOS

### Prerequisites

macOS source builds require `git`, `bash`, and Homebrew.

### Building from source

```sh
git clone https://github.com/metacraft-labs/codetracer.git --recursive
cd codetracer
./non-nix-build/build.sh
```

The resulting binary is placed at `./non-nix-build/CodeTracer.app/Contents/MacOS/bin/ct`, and a `.dmg` bundle is produced at `./non-nix-build/CodeTracer.dmg`.

## Running contributor test suites

```sh
# db-backend (Rust) tests
cd src/db-backend
cargo test --release --bin db-backend
cargo test --release --bin db-backend -- --ignored

# End-to-end Playwright GUI tests
just test-gui
```
