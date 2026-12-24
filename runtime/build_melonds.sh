#!/bin/sh
set -eu

out=$1
sysroot=/tmp/forky
. /in/build_sysroot.sh
trap 'teardown_forky_sysroot "$sysroot"' EXIT
setup_forky_sysroot "$sysroot" /in/debs

chroot "$sysroot" /usr/bin/env -i \
    PATH=/usr/sbin:/usr/bin:/sbin:/bin \
    HOME=/tmp \
    LC_ALL=C \
    TZ=UTC \
    SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH" \
    /bin/sh -eu -c '
        mkdir -p /tmp/src
        tar -xzf /in/melonds.tar.gz -C /tmp/src --strip-components=1
        cd /tmp/src

        jobs=$(nproc 2>/dev/null || echo 4)
        make -j"$jobs" \
            platform=unix \
            JIT_ARCH=aarch64 \
            HAVE_OPENGL=0 \
            HAVE_OPENGLES3=0 \
            HAVE_THREADS=1 \
            HAVE_WIFI=1 \
            GIT_VERSION="+4081e835" \
            LDFLAGS="-Wl,--as-needed" \
            > /tmp/make.log 2>&1 || {
                tail -80 /tmp/make.log >&2
                exit 1
            }

        [ -f melonds_libretro.so ] || { echo "missing melonds_libretro.so" >&2; exit 1; }
        strip --strip-unneeded melonds_libretro.so

        readelf -h melonds_libretro.so | grep -q "Machine:.*AArch64"
        nm -D --defined-only melonds_libretro.so | grep -Eq " T retro_get_system_info$" || {
            echo "melonds_libretro.so does not export retro_get_system_info" >&2
            exit 1
        }
        nm -D --defined-only melonds_libretro.so | grep -Eq " T retro_run$" || {
            echo "melonds_libretro.so does not export retro_run" >&2
            exit 1
        }
        strings melonds_libretro.so | grep -Fq "melonds_jit_enable" || {
            echo "melonds_libretro.so built without ARM64 JIT (melonds_jit_enable missing)" >&2
            exit 1
        }

        needed=$(readelf -dW melonds_libretro.so | sed -n "s/.*(NEEDED).*\[\(.*\)\]/\1/p" | tr "\n" " ")
        echo "melonds_libretro.so DT_NEEDED: $needed"
        for bad in libGL libGLES libEGL libX11 libwayland libQt libavcodec libpulse libvulkan libSDL; do
            case "$needed" in
                *"$bad"*) echo "unexpected DT_NEEDED $bad in melonds_libretro.so" >&2; exit 1 ;;
            esac
        done

        mkdir -p /tmp/stage/usr/lib/aarch64-linux-gnu/libretro /tmp/stage/usr/share/doc/libretro-melonds
        install -m 0644 melonds_libretro.so /tmp/stage/usr/lib/aarch64-linux-gnu/libretro/melonds_libretro.so
        install -m 0644 LICENSE /tmp/stage/usr/share/doc/libretro-melonds/copyright
        install -m 0644 LICENSE /tmp/stage/usr/share/doc/libretro-melonds/COPYING
    '

mkdir -p "$(dirname "/out/$out")"
tar --sort=name --owner=0 --group=0 --numeric-owner \
    --mtime="@$SOURCE_DATE_EPOCH" -I 'gzip -n' -cf "/out/$out" -C "$sysroot/tmp/stage" usr
