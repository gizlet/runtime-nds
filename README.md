# Gizlet Nintendo DS Runtime (`io.gizlet.runtime-nds`)

Shared Schema 3 `kind = "runtime"` Nintendo DS runtime (`io.gizlet.runtime-nds`) for Gizlet OS (`Runtime 1`, Debian `forky` arm64 ABI), pairing RetroArch `1.22.2` with open-source `libretro/melonDS` (ARM64 JIT, threaded software renderer, dual-screen layout switching, right-stick stylus simulation, and built-in FreeBIOS). Built reproducibly with Bazel and `@gizlet_os` (`libkrun` on Apple Silicon macOS, Linux namespaces on ARM64 Linux).

Invariants for contributors: [AGENTS.md](AGENTS.md). Cross-repo runtime contract: [gizlet/skill `runtimes.md`](https://github.com/gizlet/skill/blob/main/skills/gizlet-dev/references/runtimes.md).

## Using it from an app

An emulator app or homebrew package declares this runtime as its `runner` and points `entry` at the `.nds`, `.dsi`, `.ids`, or `.zip` ROM:

```toml
[[packages]]
target = "aarch64-unknown-linux-gnu"
tier = "lite"
runner = "github.com/gizlet/runtime-nds"
entry = "rom/game.nds"
```

`--core` is optional: `melonds_libretro.so` is selected automatically for `.nds`, `.dsi`, `.ids`, and `.zip` entries (case-insensitive), and `--core melonds` / `melonds_libretro` / `nds` are accepted explicitly.

## Runner Contract

```sh
bin/launch run --dir=<rom_dir> --entry=<rom_relpath> --save=<save_dir> [-- [--core melonds] [retroarch args...]]
bin/launch --version | --help
```

- `--entry` is a canonical relative POSIX path inside `--dir`.
- `--dir` and `--save` fall back to `GIZLET_PAYLOAD_ROOT`/`GIZLET_APP_DIR` and `GIZLET_SAVE_DIR`.
- Inside the container, content is read-only at `/run/content` and `--save` is writable at `/save`. All RetroArch config, core options (`/save/config/melonDS/melonDS.opt`), SRAM saves, savestates, BIOS/firmware files (`/save/system`), screenshots, logs, and `HOME`/XDG directories live under `/save`.
- On first launch, `/save/retroarch.cfg` and `/save/config/melonDS/melonDS.opt` are seeded only if absent so user changes persist across runtime updates.
- **BIOS / FreeBIOS isolation**: No copyrighted Nintendo DS BIOS or firmware files are bundled. By default `melonds_boot_directly = "enabled"` boots homebrew and compatible DS ROMs directly using melonDS's built-in FreeBIOS. Users may optionally place their own `bios7.bin`, `bios9.bin`, and `firmware.bin` (or DSi equivalents) in `/save/system` (or in a local asset slot at `/run/content/bios`, which is safely copied into `/save/system` only when absent without following symlinks).
- `SIGTERM`/`SIGINT` are forwarded and the entire PID namespace is torn down without orphan processes.
- `/run/pipewire` is bound read-only when present, and `PIPEWIRE_*`/`SPA_PLUGIN_DIR` point into Runtime 1.

## Handheld Controls & Dual-Screen Defaults

Controller mappings come from `gizlet input resolve --sh` (with built-in R36S defaults when no host CLI is present):

- **D-Pad / A / B / X / Y / L1 / R1 / Select / Start**: Nintendo DS buttons (`GIZLET_SWAP_AB_RESOLVED` flips menu OK/Cancel without double-swapping DS face buttons).
- **R2** (keyboard default `C`): one-press **Swap screens** (`melonds_swapscreen_mode = "Toggle"`, default layout `melonds_screen_layout = "Top/Bottom"`).
- **L2** (keyboard default `Z`): opens RetroArch's pause & settings menu (not forwarded to the core).
- **Fn** (Guide): reserved strictly for the Gizlet OS system menu and never bound by RetroArch.
- **Right Stick + R3**: stylus cursor movement (`melonds_touch_mode = "Joystick"`) and touch-screen press (`R3`), adapted for non-touch handhelds such as the R36S.
- **L3**: DS lid close/open.

## What `runtime.sqfs` Contains

- **RetroArch `1.22.2+dfsg-3`**: built from pinned Debian `forky` source (`20261208T000000Z`) with KMSDRM, EGL, GLES3, udev, ALSA, FreeType, zlib, and LAN-only Netplay / local UDP command interface (`READ_CORE_RAM`), without X11/Wayland/Qt/SDL/FFmpeg/Vulkan/PulseAudio/TLS.
- **`melonds_libretro.so`**: built from pinned upstream `libretro/melonDS` commit `4081e8358e66f1ea11879560be6b813dfeaab75a` with ARM64 JIT (`JIT_ARCH=aarch64`), threaded software renderer (`HAVE_THREADS=1`, `HAVE_OPENGL=0` for low overhead and high stability on Mali-G31), and FreeBIOS support.
- **Gizlet defaults**: `/usr/share/gizlet-nds/defaults.cfg`, `/usr/share/gizlet-nds/gizlet.cfg`, `/usr/share/gizlet-nds/melonDS.opt`, plus `melonds_libretro.info` from `libretro-core-info`.
- **No duplicate system libraries**: glibc, `ld-linux-aarch64.so.1`, `libstdc++`, `libgcc_s`, Mesa/EGL/GLES/GBM/DRM/LLVM, ALSA, PipeWire, SDL2, `libudev`, zlib, zstd, FLAC, FreeType, `libpng16`, and `gconv` are reused from Runtime 1 and enforced absent at build and test time.

## Build, Test, and Package

```sh
./scripts/dev.sh test      # Shell syntax checks + bazel test //... (unit tests + Runtime 1 dlopen + QEMU Cortex-A35 + UID 20001 E2E)
./scripts/dev.sh build     # Build //runtime:retroarch, //runtime:melonds, //runtime:launcher, //runtime:runtime
./scripts/dev.sh package   # Build dist/*.gzl, dist/sources/*-NOTICE.md and *-source.tar
./scripts/dev.sh smoke     # ARM64 Linux host root + non-root + UID 20001 .gzl smoke test
./scripts/ci.sh            # test, then package, then smoke
```

Lockfiles under `runtime/` are refreshed with `python3 -I runtime/update_lock.py`.

## Licensing and Corresponding Source

- `bin/launch` and packaging scripts in this repository are licensed under the MIT License (`LICENSE`).
- RetroArch (`GPL-3.0-or-later`), `libretro/melonDS` (`GPL-3.0-or-later`), and non-Runtime-1 Debian libraries keep their upstream licenses under `/usr/share/doc/<package>/copyright` inside `runtime.sqfs`.
- Complete notices (`*-NOTICE.md`) and SHA-256 verified corresponding source archives (`*-source.tar`, including upstream `libretro/melonDS` and Debian `forky` source packages) are attached to each release.
