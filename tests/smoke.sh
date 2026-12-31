#!/bin/sh
# Runs inside the Bazel build VM (libkrun on Apple Silicon macOS, Linux
# namespaces on ARM64 Linux):
#   1. Unpacks runtime.sqfs and asserts zero duplicate system libraries & no absolute symlinks
#   2. Assembles a Runtime 1 fixture from pinned forky (20261208T000000Z) .debs
#   3. Verifies dynamic linking of RetroArch & melonds_libretro.so against Runtime 1
#   4. Verifies Runtime 1 ld.so dlopen(melonds_libretro.so) + retro_get_system_info export
#   5. Runs QEMU Cortex-A35 120-frame smoke tests on synthetic .nds and .zip ROMs
#   6. Runs bin/launch run --dir --entry --save end-to-end (melonDS.opt seeding &
#      preserve-on-relaunch, optional /run/content/bios safe copy, gizlet input
#      resolve --sh, SIGTERM child cleanup, PipeWire env/mount, UID 20001 + NoNewPrivs=1)
set -eu

sqfs=$1
launch_bin=$2
dlopen_probe=$3
alsa_probe_plugin=$4
make_nds_rom=$5

work=$(mktemp -d "${TEST_TMPDIR:-/tmp}/nds-smoke.XXXXXX")
noatime_mnt=""
created_pw_dir=0
created_asound_conf=0
created_run_cfg_dir=0
cleanup() {
    if [ "$created_pw_dir" -eq 1 ]; then
        rm -rf /run/pipewire 2>/dev/null || true
    fi
    if [ "$created_asound_conf" -eq 1 ]; then
        rm -f /etc/asound.conf 2>/dev/null || true
    fi
    if [ "$created_run_cfg_dir" -eq 1 ]; then
        rm -rf /run/nds-host-cfg-test 2>/dev/null || true
    fi
    if [ -n "$noatime_mnt" ]; then
        umount "$noatime_mnt" 2>/dev/null || true
    fi
    rm -rf "$work"
}
trap cleanup EXIT

step() { printf '==> %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

step "Unpack runtime.sqfs and assert zero duplicate system libraries"
rootfs=$work/rootfs
unsquashfs -q -no-xattrs -d "$rootfs" "$sqfs"

[ -d "$rootfs/lib" ] && [ ! -L "$rootfs/lib" ] || fail "/lib must be a real directory"
[ -x "$rootfs/bin/launch" ] || fail "missing bin/launch in runtime.sqfs"
readelf -h "$rootfs/bin/launch" | grep -q 'Machine:.*AArch64' || fail "bin/launch not AArch64"
if readelf -l "$rootfs/bin/launch" | grep -q 'INTERP'; then
    fail "bin/launch must be static"
fi

forbidden=$(find "$rootfs" \( \( -type f -o -type l \) \( \
    -name 'libfreetype.so*' -o -name 'libpng16.so*' -o \
    -name 'libc.so*' -o -name 'ld-linux-aarch64.so*' -o \
    -name 'libm.so*' -o -name 'libmvec.so*' -o -name 'libpthread.so*' -o \
    -name 'libdl.so*' -o -name 'librt.so*' -o -name 'libresolv.so*' -o \
    -name 'libutil.so*' -o -name 'libanl.so*' -o -name 'libBrokenLocale.so*' -o \
    -name 'libnss_*.so*' -o -name 'libnsl*.so*' -o -name 'libthread_db*.so*' -o \
    -name 'libstdc++*' -o -name 'libgcc_s*' -o \
    -name 'libEGL*' -o -name 'libGLES*' -o -name 'libGLX*' -o \
    -name 'libOpenGL*' -o -name 'libGLdispatch*' -o -name 'libglvnd*' -o \
    -name 'libgbm*' -o -name 'libdrm*' -o -name 'libgallium*' -o \
    -name 'libglapi*' -o -name 'libLLVM*' -o \
    -name 'libasound*' -o -name 'libpipewire*' -o -name 'libspa*' -o \
    -name 'libSDL2*' -o -name 'libSDL3*' -o -name 'libSDL*' -o \
    -name 'libudev*' -o -name 'libz.so*' -o -name 'libzstd*' -o -name 'libFLAC*' \
\) \) -o -type d -name 'dri' -o -type d -name 'gconv' -o -type d -name 'alsa-lib' \
    -o -type d -name 'pipewire-0.3' -o -type d -name 'spa-0.2' -o -path '*/share/alsa')
[ -z "$forbidden" ] || fail "forbidden duplicate system libraries in runtime.sqfs: $forbidden"

absolute=$(find "$rootfs" -type l -lname '/*')
[ -z "$absolute" ] || fail "absolute symlinks in runtime.sqfs: $absolute"

# Assert zero copyrighted BIOS/firmware files were bundled inside runtime.sqfs.
bios_found=$(find "$rootfs" -type f \( -name 'bios7.bin' -o -name 'bios9.bin' -o -name 'firmware.bin' -o -name 'dsi_bios*.bin' -o -name 'dsi_nand.bin' \))
[ -z "$bios_found" ] || fail "unexpected BIOS/firmware files in runtime.sqfs: $bios_found"

[ -s "$rootfs/usr/share/doc/retroarch-assets/copyright" ] || fail "missing retroarch-assets copyright"
for font_bin in \
    bitmap10x10_eng.bin bitmap10x10_chn.bin bitmap10x10_jpn.bin \
    bitmap10x10_kor.bin bitmap10x10_rus.bin bitmap6x10_eng.bin bitmap6x10_lse.bin; do
    f="$rootfs/usr/share/libretro/assets/rgui/font/$font_bin"
    [ -s "$f" ] || fail "missing RGUI bitmap font $font_bin"
    magic=$(head -c 6 "$f")
    [ "$magic" = "#RZIPv" ] || fail "unexpected RGUI font header in $font_bin: $magic"
done
for font_txt in bitmap10x10_chn.txt bitmap10x10_jpn.txt bitmap10x10_kor.txt; do
    [ -s "$rootfs/usr/share/libretro/assets/rgui/font/$font_txt" ] || fail "missing RGUI font notice $font_txt"
done
grep -Fxq 'assets_directory = "/usr/share/libretro/assets"' "$rootfs/usr/share/gizlet-nds/gizlet.cfg" || \
    fail "gizlet.cfg missing assets_directory"
for cfg_line in \
    'netplay_public_announce = "false"' \
    'netplay_nat_traversal = "false"' \
    'netplay_use_mitm_server = "false"' \
    'cheevos_enable = "false"'; do
    grep -Fxq "$cfg_line" "$rootfs/usr/share/gizlet-nds/gizlet.cfg" || \
        fail "gizlet.cfg missing $cfg_line"
done
grep -Fxq 'menu_show_advanced_settings = "true"' "$rootfs/usr/share/gizlet-nds/defaults.cfg" || \
    fail "defaults.cfg missing menu_show_advanced_settings = true"

step "Assemble Runtime 1 fixture and extract qemu-aarch64 from forky debs"
rt1_unpack=$work/rt1_unpack
rt1=$work/rt1
qemu_unpack=$work/qemu
mkdir -p "$rt1_unpack" "$rt1/lib" "$rt1/share" "$qemu_unpack"

for deb in $(find /in -name '*.deb' | sort); do
    case "${deb##*/}" in
        qemu-user.deb|qemu-user_*.deb)
            dpkg-deb -x "$deb" "$qemu_unpack"
            ;;
        *)
            dpkg-deb -x "$deb" "$rt1_unpack"
            ;;
    esac
done

for d in "$rt1_unpack/usr/lib/aarch64-linux-gnu" "$rt1_unpack/lib/aarch64-linux-gnu"; do
    [ -d "$d" ] && cp -a "$d/." "$rt1/lib/"
done
if [ ! -e "$rt1/lib/ld-linux-aarch64.so.1" ]; then
    for cand in "$rt1_unpack/lib/ld-linux-aarch64.so.1" "$rt1_unpack/usr/lib/ld-linux-aarch64.so.1" "$rt1/lib/ld-linux-aarch64.so.1"; do
        [ -e "$cand" ] && cp -a "$cand" "$rt1/lib/ld-linux-aarch64.so.1" && break
    done
fi
[ -f "$rt1/lib/ld-linux-aarch64.so.1" ] || fail "Runtime 1 fixture lacks ld-linux-aarch64.so.1"
[ -d "$rt1_unpack/usr/share/alsa" ] && cp -a "$rt1_unpack/usr/share/alsa" "$rt1/share/alsa"

qemu_bin="$qemu_unpack/usr/bin/qemu-aarch64"
[ -x "$qemu_bin" ] || fail "missing qemu-aarch64 from qemu-user deb"
cpu="$qemu_bin -cpu cortex-a35"

step "Verify dynamic linking & Runtime 1 ld.so dlopen(melonds_libretro.so)"
lib_path="$rt1/lib:$rootfs/usr/lib/aarch64-linux-gnu"
ld_so="$rt1/lib/ld-linux-aarch64.so.1"
core_so="$rootfs/usr/lib/aarch64-linux-gnu/libretro/melonds_libretro.so"

for elf in "$rootfs/usr/bin/retroarch" "$core_so"; do
    [ -e "$elf" ] || fail "missing ELF $elf"
    out=$("$ld_so" --library-path "$lib_path" --list "$elf" 2>&1) || {
        echo "$out" >&2
        fail "ld.so --list failed for $elf"
    }
    if printf '%s\n' "$out" | grep -q 'not found'; then
        echo "$out" >&2
        fail "unresolved library in $elf"
    fi
done

ra_ldd=$("$ld_so" --library-path "$lib_path" --list "$rootfs/usr/bin/retroarch")
for shared_rt1 in libc.so.6 libm.so.6 libasound.so.2 libdrm.so.2 libgbm.so.1 libEGL.so.1 libGLESv2.so.2 libudev.so.1 libfreetype.so.6 libpng16.so.16; do
    printf '%s\n' "$ra_ldd" | grep -Fq "$shared_rt1 => $rt1/lib/" || {
        echo "$ra_ldd" >&2
        fail "RetroArch did not resolve $shared_rt1 from Runtime 1 ($rt1/lib)"
    }
done

core_ldd=$("$ld_so" --library-path "$lib_path" --list "$core_so")
for shared_rt1 in libc.so.6 libstdc++.so.6 libgcc_s.so.1 libm.so.6; do
    printf '%s\n' "$core_ldd" | grep -Fq "$shared_rt1 => $rt1/lib/" || {
        echo "$core_ldd" >&2
        fail "melonds_libretro.so did not resolve $shared_rt1 from Runtime 1 ($rt1/lib)"
    }
done

[ -f "$rootfs/usr/share/libretro/info/melonds_libretro.info" ] || fail "missing melonds_libretro.info"
strings "$core_so" | grep -Fq 'melonds_jit_enable' || fail "melonds_libretro.so missing ARM64 JIT option string"

probe_out=$("$ld_so" --library-path "$lib_path" "$dlopen_probe" "$core_so" 2>&1) || {
    echo "$probe_out" >&2
    fail "Runtime 1 ld.so dlopen probe failed for melonds_libretro.so"
}
echo "dlopen probe (native): $probe_out"
printf '%s\n' "$probe_out" | grep -Fq 'library_name=melonDS' || fail "unexpected library_name: $probe_out"
printf '%s\n' "$probe_out" | grep -Fq 'library_version=0.9.3+4081e835' || fail "unexpected library_version: $probe_out"

probe_qemu=$($cpu "$ld_so" --library-path "$lib_path" "$dlopen_probe" "$core_so" 2>&1) || {
    echo "$probe_qemu" >&2
    fail "QEMU Cortex-A35 dlopen probe failed for melonds_libretro.so"
}
echo "dlopen probe (QEMU Cortex-A35): $probe_qemu"

step "QEMU Cortex-A35 smoke tests: bin/launch + RetroArch + melonDS (.nds and .zip)"
$cpu "$launch_bin" --version | grep -q 'io\.gizlet\.runtime-nds' || fail "launch --version failed under QEMU"
$cpu "$launch_bin" --help 2>&1 | grep -q 'usage: launch run' || fail "launch --help failed under QEMU"

ra_run="$cpu $ld_so --library-path $lib_path $rootfs/usr/bin/retroarch"
$ra_run --version 2>&1 | grep -q '1\.22\.2' || { $ra_run --version; fail "unexpected retroarch version"; }
$ra_run --features > "$work/features.txt" 2>&1
for feature in KMS EGL OpenGLES UDEV ALSA FreeType Netplay; do
    grep -Eq "^[[:space:]]*$feature[[:space:]]+-.*: yes$" "$work/features.txt" || {
        cat "$work/features.txt" >&2
        fail "RetroArch lacks $feature"
    }
done
grep -Eq '^[[:space:]]*Network Command[[:space:]]+-.*: yes$' "$work/features.txt" || {
    cat "$work/features.txt" >&2
    fail "RetroArch lacks Network Command"
}
if grep -Eq '^[[:space:]]*SSL[[:space:]]+-.*: yes$' "$work/features.txt"; then
    cat "$work/features.txt" >&2
    fail "RetroArch unexpectedly enabled SSL"
fi
grep -aFq 'READ_CORE_RAM' "$rootfs/usr/bin/retroarch" || \
    fail "RetroArch lacks READ_CORE_RAM"

roms=$work/roms
python3 -I "$make_nds_rom" "$roms"

mkdir -p "$work/qemu-save/config/melonDS" "$work/qemu-home"
cp "$rootfs/usr/share/gizlet-nds/melonDS.opt" "$work/qemu-save/config/melonDS/melonDS.opt"
cat > "$work/smoke.cfg" <<EOF
video_driver = "null"
audio_driver = "null"
input_driver = "null"
input_joypad_driver = "null"
libretro_info_path = "$rootfs/usr/share/libretro/info"
rgui_config_directory = "$work/qemu-save/config"
global_core_options = "false"
savefile_directory = "$work/qemu-save"
savestate_directory = "$work/qemu-save"
system_directory = "$work/qemu-save"
config_save_on_exit = "false"
EOF

for rom_name in test.nds test.zip; do
    log_file="$work/qemu-${rom_name}.log"
    if ! HOME="$work/qemu-home" $ra_run --config "$work/smoke.cfg" --max-frames=120 \
        --verbose -L "$core_so" "$roms/$rom_name" > "$log_file" 2>&1; then
        cat "$log_file" >&2
        fail "melonDS failed on $rom_name under QEMU Cortex-A35"
    fi
    grep -q '\[Core\] Geometry:' "$log_file" && grep -q 'Content ran for' "$log_file" || {
        cat "$log_file" >&2
        fail "melonDS did not run 120 frames on $rom_name"
    }
    echo "QEMU Cortex-A35 ok: melonds -> $rom_name (120 frames)"
done

step "End-to-end bin/launch run (.nds auto-detect, .zip + --core, melonDS.opt seeding, BIOS isolation)"
content=$work/content
save=$work/save
mock_bin=$work/mock-bin
mkdir -p "$content/roms" "$content/bios" "$save" "$mock_bin"
cp "$roms/test.nds" "$content/roms/test.nds"
cp "$roms/test.zip" "$content/roms/test.zip"
ln -s /etc/passwd "$content/bios/firmware.bin"
chmod -R a-w "$content"

cat > "$mock_bin/gizlet" <<'EOF'
#!/bin/sh
if [ "$*" = "input resolve --sh" ]; then
    cat <<'SH'
GIZLET_INPUT_VERSION=1
GIZLET_INPUT_FROM_FILE=0
GIZLET_SWAP_AB_RESOLVED=1
GIZLET_GAMEPAD_A=south
GIZLET_GAMEPAD_B=east
GIZLET_GAMEPAD_X=north
GIZLET_GAMEPAD_Y=west
GIZLET_GAMEPAD_L1=left_shoulder
GIZLET_GAMEPAD_R1=right_shoulder
GIZLET_GAMEPAD_L2=left_trigger
GIZLET_GAMEPAD_R2=right_trigger
GIZLET_GAMEPAD_SELECT=back
GIZLET_GAMEPAD_START=start
GIZLET_GAMEPAD_L3=left_stick
GIZLET_GAMEPAD_R3=right_stick
GIZLET_GAMEPAD_UP=dpad_up
GIZLET_GAMEPAD_DOWN=dpad_down
GIZLET_GAMEPAD_LEFT=dpad_left
GIZLET_GAMEPAD_RIGHT=dpad_right
GIZLET_KEYBOARD_UP=ArrowUp
GIZLET_KEYBOARD_DOWN=ArrowDown
GIZLET_KEYBOARD_LEFT=ArrowLeft
GIZLET_KEYBOARD_RIGHT=ArrowRight
GIZLET_KEYBOARD_A=Space
GIZLET_KEYBOARD_B=Backspace
GIZLET_KEYBOARD_X=KeyI
GIZLET_KEYBOARD_Y=KeyU
GIZLET_KEYBOARD_L1=KeyQ
GIZLET_KEYBOARD_R1=KeyE
GIZLET_KEYBOARD_L2=KeyZ
GIZLET_KEYBOARD_R2=KeyC
GIZLET_KEYBOARD_SELECT=KeyO
GIZLET_KEYBOARD_START=KeyP
GIZLET_DEADZONE_LEFT=0.25
GIZLET_DEADZONE_RIGHT=0.18
SH
    exit 0
fi
exit 2
EOF
chmod 0755 "$mock_bin/gizlet"

cat > "$save/headless.cfg" <<'EOF'
video_driver = "null"
audio_driver = "null"
input_driver = "null"
input_joypad_driver = "null"
EOF

PATH="$mock_bin:$PATH" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_RUNNER_ROOT="$rootfs" \
    GIZLET_APP_ID="io.test.nds" \
    GIZLET_LANG="zh-CN" \
    "$launch_bin" run \
        --dir="$content" \
        --entry="roms/test.nds" \
        --save="$save" \
        -- --max-frames=120 --verbose --appendconfig /save/headless.cfg \
        > "$work/e2e.log" 2>&1 || {
    cat "$work/e2e.log" >&2
    [ -f "$save/logs/retroarch.log" ] && cat "$save/logs/retroarch.log" >&2
    fail "bin/launch run (.nds) failed"
}

[ -f "$save/retroarch.cfg" ] || fail "missing /save/retroarch.cfg"
opt_file="$save/config/melonDS/melonDS.opt"
[ -f "$opt_file" ] || fail "missing seeded /save/config/melonDS/melonDS.opt"
for expected_opt in \
    'melonds_jit_enable = "enabled"' \
    'melonds_boot_directly = "enabled"' \
    'melonds_screen_layout = "Top/Bottom"' \
    'melonds_swapscreen_mode = "Toggle"' \
    'melonds_touch_mode = "Joystick"'; do
    grep -Fxq "$expected_opt" "$opt_file" || {
        cat "$opt_file" >&2
        fail "seeded melonDS.opt missing: $expected_opt"
    }
done
[ ! -e "$save/system/firmware.bin" ] || fail "symlink in /run/content/bios/firmware.bin must never be copied"

[ -f "$save/logs/retroarch.log" ] || fail "missing /save/logs/retroarch.log"
grep -q '\[Core\] Geometry:' "$save/logs/retroarch.log" || {
    cat "$save/logs/retroarch.log" >&2
    fail "E2E log missing Core Geometry"
}
grep -q 'Content ran for' "$save/logs/retroarch.log" || {
    cat "$save/logs/retroarch.log" >&2
    fail "E2E log missing Content ran for"
}
grep -Fq 'Appending config: "/usr/share/gizlet-nds/gizlet.cfg"' "$save/logs/retroarch.log" || {
    cat "$save/logs/retroarch.log" >&2
    fail "E2E did not load gizlet.cfg"
}
grep -Fq 'Appending config: "/run/retroarch/launch.cfg"' "$save/logs/retroarch.log" || {
    cat "$save/logs/retroarch.log" >&2
    fail "E2E did not load launch.cfg"
}
! grep -Fq 'Failed to append config' "$save/logs/retroarch.log" || fail "Failed to append config in E2E log"
! grep -Eiq 'missing.*rgui|rgui.*missing|缺少.*rgui' "$save/logs/retroarch.log" || {
    cat "$save/logs/retroarch.log" >&2
    fail "E2E reported missing RGUI fonts"
}
grep -Fxq 'assets_directory = "/usr/share/libretro/assets"' "$save/retroarch.cfg" || {
    grep -E 'assets_directory|user_language' "$save/retroarch.cfg" >&2 || true
    fail "E2E did not persist assets_directory"
}
grep -Fxq 'user_language = "12"' "$save/retroarch.cfg" || {
    grep -E 'assets_directory|user_language' "$save/retroarch.cfg" >&2 || true
    fail "E2E did not persist user_language = 12"
}
[ "$(find "$content" -type f | wc -l)" -eq 2 ] || fail "content dir was mutated!"

# Verify user edits in melonDS.opt are preserved on subsequent launches, test
# .zip + --core melonds, and verify host configs under /run/... are staged.
sed -i 's/melonds_screen_layout = "Top\/Bottom"/melonds_screen_layout = "Hybrid Top"/' "$opt_file"
extra_cfg_arg="/save/headless.cfg"
host_run_cfg=""
if mkdir -p /run/nds-host-cfg-test 2>/dev/null; then
    created_run_cfg_dir=1
    host_run_cfg=/run/nds-host-cfg-test/host_extra.cfg
    printf 'video_smooth = "false"\n' > "$host_run_cfg"
    chmod 0644 "$host_run_cfg"
    extra_cfg_arg="/save/headless.cfg|$host_run_cfg"
fi
PATH="$mock_bin:$PATH" \
    GIZLET_RUNTIME_1="$rt1" \
    GIZLET_RUNNER_ROOT="$rootfs" \
    GIZLET_APP_ID="io.test.nds.zip" \
    "$launch_bin" run \
        --dir="$content" \
        --entry="roms/test.zip" \
        --save="$save" \
        -- --core melonds --max-frames=60 --verbose --appendconfig "$extra_cfg_arg" \
        > "$work/e2e-zip.log" 2>&1 || {
    cat "$work/e2e-zip.log" >&2
    [ -f "$save/logs/retroarch.log" ] && cat "$save/logs/retroarch.log" >&2
    fail "bin/launch run (.zip + --core melonds) failed"
}
grep -Fxq 'melonds_screen_layout = "Hybrid Top"' "$opt_file" || {
    cat "$opt_file" >&2
    fail "relaunch overwrote user edits in melonDS.opt"
}
grep -q 'Content ran for' "$save/logs/retroarch.log" || fail "ZIP E2E did not complete frames"
if [ -n "$host_run_cfg" ]; then
    grep -Fq 'Appending config: "/run/retroarch/extra_0.cfg"' "$save/logs/retroarch.log" || {
        cat "$save/logs/retroarch.log" >&2
        fail "host /run/... config was not staged into /run/retroarch/extra_0.cfg"
    }
    ! grep -Fq 'Failed to append config' "$save/logs/retroarch.log" || fail "Failed to append staged /run config"
    rm -rf /run/nds-host-cfg-test
    created_run_cfg_dir=0
fi

step "Verify SIGTERM forwarding and child cleanup in bin/launch"
probe_root=$work/probe_root
cp -a "$rootfs" "$probe_root"
mkdir -p "$probe_root/bin" "$probe_root/usr/bin"
cp -L /bin/busybox "$probe_root/bin/busybox"
chmod 0755 "$probe_root/bin/busybox"
ln -sf busybox "$probe_root/bin/sh"
ln -sf busybox "$probe_root/bin/cat"
ln -sf busybox "$probe_root/bin/grep"
ln -sf busybox "$probe_root/bin/sleep"
ln -sf busybox "$probe_root/bin/touch"
cat > "$probe_root/usr/bin/retroarch" <<'EOF'
#!/bin/sh
/bin/sleep 67 &
/bin/touch /save/probe_ready
wait
EOF
chmod 0755 "$probe_root/usr/bin/retroarch"

probe_save=$work/probe_save
mkdir -p "$probe_save"
GIZLET_RUNTIME_1="$rt1" \
    GIZLET_RUNNER_ROOT="$probe_root" \
    "$launch_bin" run --dir="$content" --entry="roms/test.nds" --save="$probe_save" -- --core melonds \
    > "$work/sig.log" 2>&1 &
lpid=$!

tries=0
while [ ! -f "$probe_save/probe_ready" ]; do
    kill -0 "$lpid" 2>/dev/null || { cat "$work/sig.log" >&2; fail "launch exited before probe_ready"; }
    [ "$tries" -lt 100 ] || fail "timed out waiting for probe_ready"
    sleep 0.1
    tries=$((tries + 1))
done

kill -TERM "$lpid"
status=0
wait "$lpid" || status=$?
[ "$status" -eq 143 ] || fail "expected exit 143 on SIGTERM, got $status"

sleep 0.1
for cmd in /proc/[0-9]*/cmdline; do
    [ -r "$cmd" ] || continue
    if tr '\0' ' ' < "$cmd" 2>/dev/null | grep -Fq '/bin/sleep 67'; then
        fail "orphan child /bin/sleep 67 survived SIGTERM cleanup"
    fi
done

step "Verify optional /run/content/bios safe copy without overwriting /save/system"
bios_content=$work/bios_content
bios_save=$work/bios_save
mkdir -p "$bios_content/roms" "$bios_content/bios" "$bios_save/system"
cp "$roms/test.nds" "$bios_content/roms/test.nds"
printf 'from-content-bios9' > "$bios_content/bios/bios9.bin"
printf 'from-content-bios7' > "$bios_content/bios/bios7.bin"
ln -s /etc/passwd "$bios_content/bios/firmware.bin"
mkfifo "$bios_content/bios/dsi_bios7.bin"
printf 'existing-user-bios7' > "$bios_save/system/bios7.bin"
chmod -R a-w "$bios_content"

cat > "$probe_root/usr/bin/retroarch" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 0755 "$probe_root/usr/bin/retroarch"

GIZLET_RUNTIME_1="$rt1" \
    GIZLET_RUNNER_ROOT="$probe_root" \
    "$launch_bin" run --dir="$bios_content" --entry="roms/test.nds" --save="$bios_save"
[ "$(cat "$bios_save/system/bios9.bin")" = "from-content-bios9" ] || fail "regular file in /run/content/bios/bios9.bin was not copied"
[ "$(cat "$bios_save/system/bios7.bin")" = "existing-user-bios7" ] || fail "existing /save/system/bios7.bin was overwritten"
[ ! -e "$bios_save/system/firmware.bin" ] || fail "symlink in /run/content/bios/firmware.bin was copied"
[ ! -e "$bios_save/system/dsi_bios7.bin" ] || fail "FIFO in /run/content/bios/dsi_bios7.bin was copied"

step "Verify root-launch credential & capability drop inside container"
cred_save=$work/cred_save
mkdir -p "$cred_save"
cat > "$probe_root/usr/bin/retroarch" <<'EOF'
#!/bin/sh
set -eu
cat /proc/self/status > /save/cred_probe.txt
EOF
chmod 0755 "$probe_root/usr/bin/retroarch"
GIZLET_RUNTIME_1="$rt1" \
    GIZLET_RUNNER_ROOT="$probe_root" \
    "$launch_bin" run --dir="$content" --entry="roms/test.nds" --save="$cred_save"

python3 - "$cred_save/cred_probe.txt" <<'PY'
import os, pathlib, sys

status = {}
for line in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    if ":" in line:
        k, v = line.split(":", 1)
        status[k.strip()] = v.strip()

assert status.get("NoNewPrivs") == "1", f"expected NoNewPrivs=1, got {status.get('NoNewPrivs')}"
for cap_key in ("CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb"):
    assert status.get(cap_key) == "0000000000000000", f"{cap_key}={status.get(cap_key)}"

uid_map = pathlib.Path("/proc/self/uid_map").read_text(encoding="utf-8").split()
in_initial_userns = (os.geteuid() == 0 and uid_map == ["0", "0", "4294967295"])
if in_initial_userns:
    uids = status.get("Uid", "").split()
    gids = status.get("Gid", "").split()
    assert uids and all(u != "0" for u in uids), f"root launch retained UID 0: {uids}"
    assert gids and all(g != "0" for g in gids), f"root launch retained GID 0: {gids}"
    assert status.get("Groups", "") == "", f"root launch retained supplementary groups: {status.get('Groups')!r}"
    print(f"root-launch privilege drop ok: Uid={uids[0]} Gid={gids[0]} NoNewPrivs=1 CapEff=0 CapBnd=0")
else:
    print("userns-launch capability drop ok: NoNewPrivs=1 CapEff=0 CapBnd=0")
PY

step "Verify ALSA_PLUGIN_DIR and real external ALSA PCM plugin open from Runtime 1"
mkdir -p "$rt1/lib/alsa-lib"
install -m 0644 "$alsa_probe_plugin" "$rt1/lib/alsa-lib/libasound_module_pcm_gizlet_probe.so"
install -m 0755 "$dlopen_probe" "$probe_root/usr/bin/dlopen-probe"
cat > "$probe_root/usr/bin/retroarch" <<'EOF'
#!/bin/sh
set -eu
printf 'ALSA_PLUGIN_DIR=%s\n' "${ALSA_PLUGIN_DIR:-}" > /save/alsa_env.txt
/usr/bin/dlopen-probe --alsa-open gizlet_probe > /save/alsa_open.txt
EOF
chmod 0755 "$probe_root/usr/bin/retroarch"

alsa_save=$work/alsa_save
mkdir -p "$alsa_save"
if [ ! -e /etc/asound.conf ] && ( : > /etc/asound.conf ) 2>/dev/null; then
    created_asound_conf=1
    cat > /etc/asound.conf <<'EOF'
pcm.gizlet_probe {
    type gizlet_probe
}
EOF
    chmod 0644 /etc/asound.conf
    GIZLET_RUNTIME_1="$rt1" \
        GIZLET_RUNNER_ROOT="$probe_root" \
        "$launch_bin" run --dir="$content" --entry="roms/test.nds" --save="$alsa_save"
    grep -Fxq 'ALSA_PLUGIN_DIR=/data/device/runtime/1/lib/alsa-lib' "$alsa_save/alsa_env.txt" || fail "missing ALSA_PLUGIN_DIR"
    grep -Fxq 'alsa_pcm_open_ok=gizlet_probe' "$alsa_save/alsa_open.txt" || {
        cat "$alsa_save/alsa_open.txt" >&2
        fail "snd_pcm_open(gizlet_probe) did not succeed"
    }
    grep -Fxq 'opened=gizlet_probe' "$alsa_save/alsa_plugin_opened.txt" || {
        fail "external ALSA plugin in Runtime 1 was not loaded"
    }
    rm -f /etc/asound.conf
    created_asound_conf=0
else
    # Fallback when /etc/asound.conf cannot be created on host: inject pcm into Runtime 1 alsa.conf fixture.
    cat >> "$rt1/share/alsa/alsa.conf" <<'EOF'
pcm.gizlet_probe {
    type gizlet_probe
}
EOF
    GIZLET_RUNTIME_1="$rt1" \
        GIZLET_RUNNER_ROOT="$probe_root" \
        "$launch_bin" run --dir="$content" --entry="roms/test.nds" --save="$alsa_save"
    grep -Fxq 'ALSA_PLUGIN_DIR=/data/device/runtime/1/lib/alsa-lib' "$alsa_save/alsa_env.txt" || fail "missing ALSA_PLUGIN_DIR"
    grep -Fxq 'alsa_pcm_open_ok=gizlet_probe' "$alsa_save/alsa_open.txt" || fail "snd_pcm_open(gizlet_probe) did not succeed"
    grep -Fxq 'opened=gizlet_probe' "$alsa_save/alsa_plugin_opened.txt" || fail "external ALSA plugin in Runtime 1 was not loaded"
fi
echo "ALSA external plugin open ok (ALSA_PLUGIN_DIR=/data/device/runtime/1/lib/alsa-lib)"

step "Verify PipeWire environment variables and optional /run/pipewire ro bind mount"
cat > "$probe_root/usr/bin/retroarch" <<'EOF'
#!/bin/sh
set -eu
{
    printf 'PIPEWIRE_RUNTIME_DIR=%s\n' "${PIPEWIRE_RUNTIME_DIR:-}"
    printf 'PIPEWIRE_CONFIG_DIR=%s\n' "${PIPEWIRE_CONFIG_DIR:-}"
    printf 'PIPEWIRE_MODULE_DIR=%s\n' "${PIPEWIRE_MODULE_DIR:-}"
    printf 'SPA_PLUGIN_DIR=%s\n' "${SPA_PLUGIN_DIR:-}"
    /bin/grep -E '^(user_language|video_font_path) =' /run/retroarch/launch.cfg || true
    if [ -d /run/pipewire ]; then
        printf 'PW_DIR=1\n'
        [ -f /run/pipewire/probe-marker ] && printf 'PW_MARKER=1\n' || printf 'PW_MARKER=0\n'
        if ( : > /run/pipewire/write-test ) 2>/dev/null; then
            printf 'PW_WRITABLE=1\n'
        else
            printf 'PW_WRITABLE=0\n'
        fi
        while read -r _ _ _ _ mp opts _rest; do
            if [ "$mp" = "/run/pipewire" ]; then
                printf 'PW_OPTS=%s\n' "$opts"
            fi
        done < /proc/self/mountinfo
    else
        printf 'PW_DIR=0\n'
    fi
} > /save/pw_probe.txt
EOF
chmod 0755 "$probe_root/usr/bin/retroarch"

pw_save_absent=$work/pw_save_absent
mkdir -p "$pw_save_absent" "$rt1/share/fonts"
printf 'placeholder-ttf\n' > "$rt1/share/fonts/GizletSans-Regular.ttf"
chmod 0644 "$rt1/share/fonts/GizletSans-Regular.ttf"
GIZLET_RUNTIME_1="$rt1" \
    GIZLET_RUNNER_ROOT="$probe_root" \
    GIZLET_LANG="zh-CN" \
    "$launch_bin" run --dir="$content" --entry="roms/test.nds" --save="$pw_save_absent" -- --core melonds
rm -rf "$rt1/share/fonts"
grep -Fxq 'user_language = "12"' "$pw_save_absent/pw_probe.txt" || fail "missing user_language = 12 in launch.cfg"
grep -Fxq 'video_font_path = "/data/device/runtime/1/share/fonts/GizletSans-Regular.ttf"' "$pw_save_absent/pw_probe.txt" || fail "missing video_font_path in launch.cfg"
grep -Fxq 'PIPEWIRE_RUNTIME_DIR=/run/pipewire' "$pw_save_absent/pw_probe.txt" || fail "missing PIPEWIRE_RUNTIME_DIR"
grep -Fxq 'PIPEWIRE_CONFIG_DIR=/data/device/runtime/1/share/pipewire' "$pw_save_absent/pw_probe.txt" || fail "missing PIPEWIRE_CONFIG_DIR"
grep -Fxq 'PIPEWIRE_MODULE_DIR=/data/device/runtime/1/lib/pipewire-0.3' "$pw_save_absent/pw_probe.txt" || fail "missing PIPEWIRE_MODULE_DIR"
grep -Fxq 'SPA_PLUGIN_DIR=/data/device/runtime/1/lib/spa-0.2' "$pw_save_absent/pw_probe.txt" || fail "missing SPA_PLUGIN_DIR"
if [ ! -e /run/pipewire ]; then
    grep -Fxq 'PW_DIR=0' "$pw_save_absent/pw_probe.txt" || fail "expected /run/pipewire absent when host lacks it"

    if mkdir -p /run/pipewire 2>/dev/null; then
        created_pw_dir=1
        printf 'ok\n' > /run/pipewire/probe-marker
        pw_save_present=$work/pw_save_present
        mkdir -p "$pw_save_present"
        GIZLET_RUNTIME_1="$rt1" \
            GIZLET_RUNNER_ROOT="$probe_root" \
            "$launch_bin" run --dir="$content" --entry="roms/test.nds" --save="$pw_save_present" -- --core melonds
        grep -Fxq 'PW_DIR=1' "$pw_save_present/pw_probe.txt" || fail "expected /run/pipewire mounted when host has it"
        grep -Fxq 'PW_MARKER=1' "$pw_save_present/pw_probe.txt" || fail "host /run/pipewire marker missing in container"
        grep -Fxq 'PW_WRITABLE=0' "$pw_save_present/pw_probe.txt" || fail "/run/pipewire unexpectedly writable in container"
        pw_opts=$(awk -F= '$1 == "PW_OPTS" { print $2 }' "$pw_save_present/pw_probe.txt" | tail -n 1)
        for flag in ro nosuid nodev noexec; do
            case ",$pw_opts," in
                *",$flag,"*) ;;
                *) fail "/run/pipewire mount missing $flag (got: $pw_opts)" ;;
            esac
        done
        rm -rf /run/pipewire
        created_pw_dir=0
    fi
fi

step "Verify unprivileged execution (UID 20001, NoNewPrivs=1, unwritable HOME, noatime mount)"
chmod 0755 "$work"
chmod -R a+rX "$rt1" "$rootfs" "$content" "$mock_bin"
unpriv_launch=$work/launch-unpriv
cp "$launch_bin" "$unpriv_launch"
chmod 0755 "$unpriv_launch"
unpriv_save=$work/unpriv-save
mkdir -p "$unpriv_save"
cat > "$unpriv_save/headless.cfg" <<'EOF'
video_driver = "null"
audio_driver = "null"
input_driver = "null"
input_joypad_driver = "null"
EOF

noatime_dir=$work/noatime-content
mkdir -p "$noatime_dir"
if mount -t tmpfs -o mode=0755,noatime,nodiratime tmpfs "$noatime_dir" 2>/dev/null; then
    noatime_mnt=$noatime_dir
    mkdir -p "$noatime_dir/roms"
    cp "$roms/test.nds" "$noatime_dir/roms/test.nds"
    chmod -R a+rX,a-w "$noatime_dir"
    unpriv_content=$noatime_dir
else
    unpriv_content=$content
fi

python3 - "$mock_bin:$PATH" "$rt1" "$rootfs" "$unpriv_launch" "$unpriv_content" "$unpriv_save" "$work/unpriv.log" <<'PY'
import ctypes, os, pathlib, subprocess, sys

path_env, rt1, rootfs, launch_bin, content_dir, save_dir, log_path = sys.argv[1:]
uid_map = pathlib.Path("/proc/self/uid_map").read_text(encoding="utf-8").split()
in_initial_userns = (os.geteuid() == 0 and uid_map == ["0", "0", "4294967295"])
drop_uid = 20001 if in_initial_userns else None

if drop_uid is not None:
    os.chown(save_dir, drop_uid, drop_uid)
    os.chmod(save_dir, 0o700)
    hcfg = os.path.join(save_dir, "headless.cfg")
    os.chown(hcfg, drop_uid, drop_uid)

libc = ctypes.CDLL("libc.so.6", use_errno=True)
PR_SET_NO_NEW_PRIVS = 38

def preexec():
    if drop_uid is not None:
        os.setgid(drop_uid)
        os.setuid(drop_uid)
    os.umask(0o007)
    if libc.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))

env = {
    "PATH": path_env,
    "HOME": "/nonexistent-host-home",
    "TMPDIR": "/nonexistent-host-tmpdir",
    "GIZLET_RUNTIME_1": rt1,
    "GIZLET_RUNNER_ROOT": rootfs,
    "GIZLET_APP_ID": "io.test.nds.unpriv",
}
with open(log_path, "wb") as lf:
    res = subprocess.run(
        [
            launch_bin, "run",
            f"--dir={content_dir}",
            "--entry=roms/test.nds",
            f"--save={save_dir}",
            "--", "--max-frames=120", "--verbose",
            "--appendconfig", "/save/headless.cfg",
        ],
        env=env,
        stdout=lf,
        stderr=subprocess.STDOUT,
        preexec_fn=preexec,
    )
if res.returncode != 0:
    sys.stderr.write(pathlib.Path(log_path).read_text(errors="replace"))
    raise SystemExit(f"unprivileged bin/launch failed with {res.returncode}")

ra_log = pathlib.Path(save_dir) / "logs" / "retroarch.log"
assert ra_log.is_file(), "missing unprivileged retroarch.log"
text = ra_log.read_text(errors="replace")
assert "Content ran for" in text, f"unprivileged run did not complete 120 frames:\n{text}"

opt = pathlib.Path(save_dir) / "config" / "melonDS" / "melonDS.opt"
assert opt.is_file(), "missing unprivileged melonDS.opt"
opt_text = opt.read_text(encoding="utf-8")
assert 'melonds_touch_mode = "Joystick"' in opt_text
assert 'melonds_swapscreen_mode = "Toggle"' in opt_text

if drop_uid is not None:
    assert os.stat(ra_log).st_uid == drop_uid, f"expected uid {drop_uid}, got {os.stat(ra_log).st_uid}"
    assert os.stat(opt).st_uid == drop_uid, f"expected opt uid {drop_uid}, got {os.stat(opt).st_uid}"
mode = f"UID={drop_uid}" if drop_uid is not None else "userns-mapped"
print(f"unprivileged NDS smoke ok ({mode}, NoNewPrivs=1, unwritable HOME/TMPDIR)")
PY

echo "smoke.sh: all checks passed"
