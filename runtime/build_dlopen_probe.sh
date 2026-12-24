#!/bin/sh
set -eu

out=$1
plugin_out=$2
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
        gcc -std=c11 -O2 -s -Wall -Wextra -Werror \
            -ffile-prefix-map=/in/= \
            /in/dlopen_probe.c -ldl -o /tmp/dlopen_probe
        readelf -h /tmp/dlopen_probe | grep -q "Machine:.*AArch64"

        gcc -std=c11 -O2 -fPIC -DPIC -shared -s -Wall -Wextra -Werror \
            -ffile-prefix-map=/in/= \
            /in/alsa_probe_plugin.c -lasound -o /tmp/libasound_module_pcm_gizlet_probe.so
        readelf -h /tmp/libasound_module_pcm_gizlet_probe.so | grep -q "Machine:.*AArch64"
    '

mkdir -p "$(dirname "/out/$out")" "$(dirname "/out/$plugin_out")"
install -m 0755 "$sysroot/tmp/dlopen_probe" "/out/$out"
install -m 0644 "$sysroot/tmp/libasound_module_pcm_gizlet_probe.so" "/out/$plugin_out"
