---
title: Installation
description: Install CodeTracer on Linux, macOS, or Windows using the official installer script, native package managers, or release archives, and verify OS prerequisites.
order: 3
kind: how-to
persona: P1
---
# Installation

Install the CodeTracer Desktop GUI, Terminal UI, and `ct` CLI on Linux, macOS, or Windows. CodeTracer runs entirely in user space and requires no custom kernel module or kernel extension.

## Quick install (Linux and macOS)

Run the official installer script in your terminal:

```sh
curl -fsSL https://get.codetracer.com/sh | sh
```

The installer detects your operating system and package manager:

- **Debian and Ubuntu:** Registers `deb.metacraft-labs.com` and installs the `codetracer` package so future updates arrive with `apt upgrade`.
- **Fedora and RHEL:** Registers `rpm.metacraft-labs.com` and installs `codetracer` so updates arrive with `dnf upgrade`.
- **Arch Linux:** Installs via your AUR helper (`codetracer`).
- **Gentoo:** Installs via `metacraft-overlay`.
- **macOS:** Installs the macOS application bundle and CLI.

Verify your installation:

```sh
ct version
```

If the `ct` command is not on your `PATH` after installing the desktop bundle, run `ct install` (or accept the first-launch CLI prompt in the Desktop GUI).

## Native package managers and release archives

### Linux

- **Ubuntu / Debian (`apt`)** and **Fedora / RHEL (`dnf` / `rpm`):** run the installer from [get.codetracer.com](https://get.codetracer.com/). It adds the `deb.metacraft-labs.com` or `rpm.metacraft-labs.com` package repository.
- **Arch Linux (AUR):** [aur.archlinux.org/packages/codetracer](https://aur.archlinux.org/packages/codetracer)
- **Gentoo:** [github.com/metacraft-labs/metacraft-overlay](https://github.com/metacraft-labs/metacraft-overlay)
- **Portable AppImage (`x86_64`):** [CodeTracer-latest-amd64.AppImage](https://downloads.codetracer.com/CodeTracer-latest-amd64.AppImage) (mark executable with `chmod +x` and place in `~/.local/bin`).

To check that the AppImage is ours, download its signature and our release key beside it:

```sh
curl -fsSLO https://downloads.codetracer.com/CodeTracer-latest-amd64.AppImage.asc
curl -fsSL https://downloads.codetracer.com/CodeTracer.pub.asc | gpg --import
gpg --verify CodeTracer-latest-amd64.AppImage.asc CodeTracer-latest-amd64.AppImage
```

`gpg` must say "Good signature" and print the key fingerprint `0389 4920 AC59 5EDF 9B79  5B0D A941 7A0B 6297 F790`. It also warns that the key is not certified; that is normal for a key you have just imported.

The AppImage brings its own runtime, but the desktop window uses the system's GTK, NSS, ALSA and
GBM libraries, which a desktop system normally has. If the window does not start, CodeTracer lists
the missing libraries; these packages provide them:

| System | Command |
| --- | --- |
| Ubuntu 24.04, Debian 13 and later | `sudo apt install libgtk-3-0t64 libnss3 libasound2t64 libgbm1` |
| Ubuntu 22.04, Debian 12 | `sudo apt install libgtk-3-0 libnss3 libasound2 libgbm1` |
| Fedora, RHEL | `sudo dnf install gtk3 nss alsa-lib mesa-libgbm` |

The `.deb` and `.rpm` packages install them on their own.

**Nix / NixOS:** Install directly from the `metacraft-labs/nixpkgs` flake:

```sh
nix profile install github:metacraft-labs/nixpkgs#codetracer
```

### macOS

**Homebrew:** Install from the `metacraft-labs/metacraft` tap:

```sh
brew tap metacraft-labs/metacraft
brew install codetracer
```

**Apple Silicon (`arm64` `.dmg`):** Download [CodeTracer-latest-arm64.dmg](https://downloads.codetracer.com/CodeTracer-latest-arm64.dmg), move `CodeTracer.app` to `/Applications`, and launch it once to register the `ct` CLI on your `PATH`.

:::note
If macOS Gatekeeper blocks a pre-release unsigned build on first launch, inspect the archive checksum first and clear the quarantine attribute with `xattr -c /Applications/CodeTracer.app`.
:::

### Windows

**Scoop:** Add the `metacraft-desktop-packages` bucket and install `codetracer`:

```powershell
scoop bucket add metacraft-desktop-packages https://github.com/metacraft-labs/metacraft-desktop-packages
scoop install codetracer
```

**GitHub Releases:** Download the Windows release archive from [CodeTracer Releases](https://github.com/metacraft-labs/codetracer/releases) and verify its SHA-256 checksum against the release manifest before extracting.

:::note
On Windows, `ct record` defaults to the Multi-Core Recorder (`--backend mcr`) for native C, C++, Rust, and Nim executables. Opt-in Windows Time Travel Debugging (`--backend ttd`) requires an elevated Administrator shell and MSVC builds with `.pdb` debug symbols. Replaying portable `.ct` traces requires no elevation.
:::

## Platform prerequisites for recording

Replaying a portable `.ct` trace container works locally on Linux, macOS, and Windows with no special privileges. **Recording** has platform-specific prerequisites depending on the language backend:

### Linux native recording (`rr` and MCR)

- **Performance counter access (`perf_event_paranoid`):** Native `rr` recording requires `kernel.perf_event_paranoid <= 1` and access to hardware PMU counters (`sudo sysctl kernel.perf_event_paranoid=1`).
- **Ptrace scope (`yama.ptrace_scope`):** Ensure `kernel.yama.ptrace_scope` permits tracing child processes (`0` or `1`).
- **Docker and containers:** Pass `--cap-add=SYS_PTRACE` (and an unconfined seccomp profile when running `rr`) to `docker run`.
- **Virtualised Linux VMs:** Standard cloud VMs (EC2, GCP, Azure, GitHub Codespaces) and desktop hypervisors without vPMU pass-through do not expose hardware PMU counters for `rr`. Use a bare-metal or vPMU-enabled Linux host for `rr`, or use runtime recorders (Python, Ruby, JavaScript/TypeScript, PHP, Elixir, WASM) and MCR where supported.

### Language runtime recorders

- **Python:** `codetracer_python_recorder` belongs inside the virtual environment you run your code from; `ct doctor python` says whether `ct record` can use it. The recorder that is on PyPI today is too old for this version of CodeTracer. Python recording needs a newer one, which comes with the next release.
- **Ruby:** Install `codetracer-ruby-recorder` in your Linux Ruby environment.
- **JavaScript / TypeScript:** Browser apps use `@codetracer/vite-plugin` or the browser instrumentation CLI; see [Browser JS/TS Apps](/live_replay/browser_js_apps) and [JavaScript & TypeScript](/languages/javascript).
- **C, C++, Rust, Go, Nim:** Compile with debug symbols (`-g` / `cargo build` / `nim c --debugger:native` / `go build -gcflags="all=-N -l"`).

`ct record` from the Linux package cannot record JavaScript/TypeScript or native programs (C, C++, Rust, Go, Nim) yet.

## Airgapped and offline installation

For airgapped machines, download the release binary archive (`.AppImage`, `.dmg`, `.deb`, `.rpm`, or Windows `.zip`) and its `SHA256SUMS` file from [GitHub Releases](https://github.com/metacraft-labs/codetracer/releases), verify the checksum offline (`sha256sum -c SHA256SUMS`), and install locally. CodeTracer requires no internet access or account to record or replay traces.

## Next steps

- Follow the [2-Minute Quickstart](/get_started/quickstart) to record and step through your first trace.
- Check the [Supported Languages & Platform Matrix](/get_started/supported_languages) for full OS and feature coverage.
- Hit an environment issue? See [Troubleshooting](/get_started/troubleshooting).
