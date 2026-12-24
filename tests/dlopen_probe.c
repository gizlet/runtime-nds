#define _POSIX_C_SOURCE 200809L

#include <dlfcn.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

struct retro_system_info {
    const char *library_name;
    const char *library_version;
    const char *valid_extensions;
    bool need_fullpath;
    bool block_extract;
};

typedef void (*retro_get_system_info_fn)(struct retro_system_info *info);
typedef unsigned (*retro_api_version_fn)(void);

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: %s <libretro_core.so>\n", argv[0]);
        return 2;
    }

    void *handle = dlopen(argv[1], RTLD_NOW);
    if (!handle) {
        fprintf(stderr, "dlopen(%s) failed: %s\n", argv[1], dlerror());
        return 1;
    }

    retro_api_version_fn api_fn = (retro_api_version_fn)dlsym(handle, "retro_api_version");
    retro_get_system_info_fn info_fn = (retro_get_system_info_fn)dlsym(handle, "retro_get_system_info");
    if (!api_fn || !info_fn) {
        fprintf(stderr, "missing retro_api_version or retro_get_system_info: %s\n", dlerror());
        dlclose(handle);
        return 1;
    }

    unsigned api = api_fn();
    struct retro_system_info info;
    memset(&info, 0, sizeof(info));
    info_fn(&info);

    printf("library_name=%s library_version=%s valid_extensions=%s api=%u need_fullpath=%d\n",
           info.library_name ? info.library_name : "",
           info.library_version ? info.library_version : "",
           info.valid_extensions ? info.valid_extensions : "",
           api,
           info.need_fullpath ? 1 : 0);

    int rc = 0;
    if (api != 1 || !info.library_name || strcmp(info.library_name, "melonDS") != 0 ||
        !info.valid_extensions || !strstr(info.valid_extensions, "nds")) {
        fprintf(stderr, "unexpected retro_get_system_info payload\n");
        rc = 1;
    }

    dlclose(handle);
    return rc;
}
