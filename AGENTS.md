# runtime-nds

`io.gizlet.runtime-nds`: RetroArch 1.22.2 plus open-source `libretro/melonDS` (ARM64 JIT, threaded software renderer, dual-screen layout switching, right-stick stylus simulation, FreeBIOS) as a Schema 3 `kind = "runtime"` package (`runtime = 1`, `rootfs = "runtime.sqfs"`, `entry = "bin/launch"`). See `README.md` for user-facing usage.

## Runner contract

`bin/launch run --dir=<dir> --entry=<relpath> --save=<save_dir> [-- [--core melonds] [retroarch args...]]`, plus `launch --version | --help` (`src/cli.c`).
- `--entry` must be a relative POSIX path with no empty, `.` or `..` segments. Default core is `/usr/lib/aarch64-linux-gnu/libretro/melonds_libretro.so`, auto-inferred for `.nds`, `.dsi`, `.ids`, and `.zip` (case-insensitive) or selected explicitly via `--core` (`melonds`, `melonds_libretro`, `melonds_libretro.so`, `nds`). Unknown `--core` or unsupported extensions without `--core` exit with code 2.
- Reads `GIZLET_APP_ID`, `GIZLET_PAYLOAD_ROOT`/`GIZLET_APP_DIR` (fallback for `--dir`), `GIZLET_SAVE_DIR` (fallback for `--save`), `GIZLET_RUNTIME_1`, `GIZLET_RUNNER_ROOT` (or `GIZLET_ROOTFS`), `GIZLET_LANG`, and `GIZLET_CLI` (used to run `gizlet input resolve --sh`, falling back to `/usr/bin/gizlet`, `PATH`, then `GIZLET_DEFAULT_INPUT_SH` in `src/input_cfg.c`).
- A non-root launch requires `GIZLET_RUNNER_ROOT`. A root launch without it loop-mounts the `runtime.sqfs` next to `bin/launch` or one directory above it.
- In the container, content is read-only at `/run/content` and `--save` is writable at `/save`. All RetroArch and melonDS state lives under `/save`: `retroarch.cfg`, `config/melonDS/melonDS.opt`, `saves/`, `states/`, `system/`, `screenshots/`, `logs/`, and `HOME`/XDG dirs.
- First-launch seeding (`prepare_save_dir` in `src/container.c`): `/save/retroarch.cfg` and `/save/config/melonDS/melonDS.opt` are copied from `/usr/share/gizlet-nds/` with `O_CREAT | O_EXCL` only when missing, never overwriting user edits. Optional regular files in `/run/content/bios/{bios7,bios9,firmware,dsi_bios7,dsi_bios9,dsi_firmware}.bin` (opened with `O_NOFOLLOW`, max 2 MiB) are copied to `/save/system/` only when missing.
- Input mapping (`src/input_cfg.c`): R2 passes directly to melonDS (`input_r2_btn`) for one-press screen swap (`Toggle`), L2 opens RetroArch's pause menu (`input_menu_toggle_btn`, not forwarded to core), Fn (`guide`, button 10) is excluded from `POS_BTNS` so it stays strictly with Gizlet OS, and right stick (`+2/-2/+3/-3`) + R3 drive melonDS joystick stylus mode.
- RetroArch always receives `--appendconfig /usr/share/gizlet-nds/gizlet.cfg|/run/retroarch/launch.cfg` (with `global_core_options = "false"` so `/save/config/melonDS/melonDS.opt` is loaded). Host files passed via `--config`/`--appendconfig` are staged into `/run/retroarch`.

## Invariants

- **Runtime 1**: taken from `$GIZLET_RUNTIME_1`; otherwise `launch` tries `/run/gizlet-ota-runtime`, `/data/device/runtime/1-current`, and `/data/device/runtime/1`. A candidate must contain `lib/ld-linux-aarch64.so.1`. Runtime 1 is bind-mounted read-only at `/data/device/runtime/1`, and its loader is bind-mounted onto `/lib/ld-linux-aarch64.so.1` over a tmpfs `/lib`. `build_runtime.sh` makes `/lib` a real empty directory, never a symlink.
- **No duplicate system libraries**: `runtime/build_runtime.sh` and `tests/smoke.sh` fail if `runtime.sqfs` contains any of:
  - glibc and the loader, `libstdc++`, `libgcc_s`
  - Mesa/GLVND/GBM/DRM/LLVM, including `dri/`
  - ALSA (`libasound*`, `alsa-lib/`, `share/alsa`), PipeWire (`libpipewire*`, `libspa*`, `pipewire-0.3/`, `spa-0.2/`), SDL, `libudev`
  - zlib, zstd, FLAC, freetype, `libpng16`, `gconv`
  - any absolute symlink or copyrighted BIOS/firmware files
- **Execution model**: `bin/launch` is a static C binary (`src/`, compiled with `-static`). As non-root it runs `unshare(CLONE_NEWUSER|CLONE_NEWPID)` and maps only its own UID and GID (`setgroups` deny). As root it unshares `CLONE_NEWPID`. PID 1 unshares `CLONE_NEWNS`, mounts tmpfs at `/tmp`, `/run`, `/lib`, `/dev`, `/dev/shm` (needed by melonDS fastmem `shm_open`), mounts `/proc` and optional `/sys`, binds `/dev/{null,zero,random,urandom,full,tty}`, runs `pivot_root`, and execs `/usr/bin/retroarch` with `PR_SET_NO_NEW_PRIVS` and all capabilities dropped in userns mode.
- **Optional host binds & PipeWire**: `/dev/dri`, `/dev/input`, `/dev/snd`, `/run/udev`, `/run/pipewire` (`ro,nosuid,nodev,noexec`), and `/etc/asound.conf` are bound read-only when present on the host. RetroArch always receives `PIPEWIRE_RUNTIME_DIR=/run/pipewire`, `PIPEWIRE_CONFIG_DIR=/data/device/runtime/1/share/pipewire`, `PIPEWIRE_MODULE_DIR=/data/device/runtime/1/lib/pipewire-0.3`, and `SPA_PLUGIN_DIR=/data/device/runtime/1/lib/spa-0.2`.
- **Unprivileged and clean exit**: must run as UID 20001+ with `NoNewPrivs=1`, no `/dev/uinput`, and unwritable `HOME`/`TMPDIR`. `SIGTERM`/`SIGINT` are forwarded; PID 1 signals the namespace tree with `SIGTERM`, then `SIGKILL` after 3 s, and exits `128 + sig` with zero orphan processes.
- **Build**: Bazel only via `MODULE.bazel` pinning `gizlet_os` (`d5a50933b374918d328e13f5604b514b26dc565f`), Debian `forky` snapshot `20261208T000000Z`, and upstream `libretro/melonDS` commit `4081e8358e66f1ea11879560be6b813dfeaab75a` (`sha256` verified via `http_file`). Validate with `./scripts/dev.sh test`, `./scripts/dev.sh package`, and on ARM64 Linux `./scripts/ci.sh`.
- **Compliance**: never commit copyrighted ROMs, BIOS/firmware dumps, or credentials. `./scripts/dev.sh package` embeds `NOTICE.md` in the `.gzl` and writes `dist/sources/io.gizlet.runtime-nds-<version>-NOTICE.md` and `-source.tar` containing both Debian `forky` sources and the pinned `libretro/melonDS` source archive.
