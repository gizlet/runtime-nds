#define _POSIX_C_SOURCE 200809L
#ifdef __APPLE__
#define _DARWIN_C_SOURCE 1
#endif

#include "cli.h"
#include "input_cfg.h"

#undef NDEBUG
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

typedef struct {
    const char *key;
    const char *val;
} MockEnvItem;

typedef struct {
    const MockEnvItem *items;
    size_t count;
} MockEnv;

static const char *mock_lookup(const char *key, void *ctx) {
    const MockEnv *env = (const MockEnv *)ctx;
    for (size_t i = 0; i < env->count; i++) {
        if (strcmp(env->items[i].key, key) == 0) return env->items[i].val;
    }
    return NULL;
}

static char *read_entire_file(const char *path) {
    FILE *f = fopen(path, "r");
    assert(f != NULL);
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    assert(sz >= 0);
    fseek(f, 0, SEEK_SET);
    char *buf = malloc((size_t)sz + 1);
    assert(buf != NULL);
    size_t n = fread(buf, 1, (size_t)sz, f);
    buf[n] = '\0';
    fclose(f);
    return buf;
}

static void assert_line(const char *path, const char *expected) {
    char *content = read_entire_file(path);
    size_t elen = strlen(expected);
    const char *p = content;
    bool found = false;
    while (*p) {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        if (len == elen && strncmp(p, expected, elen) == 0) {
            found = true;
            break;
        }
        if (!nl) break;
        p = nl + 1;
    }
    if (!found) {
        fprintf(stderr, "Missing expected line in %s: %s\n--- actual ---\n%s\n", path, expected, content);
        abort();
    }
    free(content);
}

static void assert_absent_prefix(const char *path, const char *prefix) {
    char *content = read_entire_file(path);
    size_t plen = strlen(prefix);
    const char *p = content;
    while (*p) {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        if (len >= plen && strncmp(p, prefix, plen) == 0) {
            fprintf(stderr, "Unexpected prefix in %s: %s\n--- actual ---\n%s\n", path, prefix, content);
            abort();
        }
        if (!nl) break;
        p = nl + 1;
    }
    free(content);
}

static void assert_absent_substr(const char *path, const char *needle) {
    char *content = read_entire_file(path);
    if (strstr(content, needle) != NULL) {
        fprintf(stderr, "Unexpected substring in %s: %s\n--- actual ---\n%s\n", path, needle, content);
        abort();
    }
    free(content);
}

static void test_cli_and_core_mapping(void) {
    MockEnvItem items[] = {
        {"GIZLET_RUNTIME_1", "/data/device/runtime/1"},
    };
    MockEnv m = {items, 1};
    EnvConfig env = load_env_config(mock_lookup, &m);
    ParsedCommand cmd;
    char err[256];

    const char *argv1[] = {
        "run", "--dir=/data/apps/nds_game", "--entry=roms/homebrew.nds",
        "--save=/data/saves/nds_game", "--", "--core", "melonds", "--max-frames=120"
    };
    assert(parse_cli_args(8, argv1, &env, &cmd, err, sizeof(err)) == 0);
    assert(cmd.kind == CMD_RUN);
    assert(strcmp(cmd.run.dir, "/data/apps/nds_game") == 0);
    assert(strcmp(cmd.run.entry, "roms/homebrew.nds") == 0);
    assert(strcmp(cmd.run.save, "/data/saves/nds_game") == 0);
    assert(strcmp(cmd.run.core_so, MELONDS_CORE_SO) == 0);
    assert(cmd.run.pass_count == 1);
    assert(strcmp(cmd.run.pass_args[0], "--max-frames=120") == 0);

    const char *aliases[] = {"melonds", "melonDS", "melonds_libretro", "melonds_libretro.so", "nds", "NDS"};
    for (size_t i = 0; i < sizeof(aliases) / sizeof(aliases[0]); i++) {
        const char *so = resolve_core_so(aliases[i], "rom.bin", err, sizeof(err));
        assert(so != NULL && strcmp(so, MELONDS_CORE_SO) == 0);
    }
    assert(resolve_core_so("../../evil.so", "rom.nds", err, sizeof(err)) == NULL);
    assert(resolve_core_so("nestopia", "rom.nds", err, sizeof(err)) == NULL);

    /* Extension auto-detection for .nds, .dsi, .ids, .zip (case-insensitive). */
    const char *exts[] = {"game.nds", "game.NDS", "game.dsi", "game.ids", "archive/game.zip", "GAME.ZIP"};
    for (size_t i = 0; i < sizeof(exts) / sizeof(exts[0]); i++) {
        const char *so = resolve_core_so(NULL, exts[i], err, sizeof(err));
        assert(so != NULL && strcmp(so, MELONDS_CORE_SO) == 0);
    }
    assert(resolve_core_so(NULL, "game.gba", err, sizeof(err)) == NULL);

    /* Env fallbacks for GIZLET_PAYLOAD_ROOT and GIZLET_SAVE_DIR. */
    MockEnvItem fb_items[] = {
        {"GIZLET_PAYLOAD_ROOT", "/run/payload"},
        {"GIZLET_SAVE_DIR", "/data/saves/nds"},
    };
    MockEnv fb = {fb_items, 2};
    EnvConfig fb_env = load_env_config(mock_lookup, &fb);
    const char *argv_fb[] = {"run", "--entry", "game.zip"};
    assert(parse_cli_args(3, argv_fb, &fb_env, &cmd, err, sizeof(err)) == 0);
    assert(strcmp(cmd.run.dir, "/run/payload") == 0);
    assert(strcmp(cmd.run.save, "/data/saves/nds") == 0);
    assert(strcmp(cmd.run.core_so, MELONDS_CORE_SO) == 0);

    /* Reject unsafe entry paths and unknown args. */
    const char *bad_entries[] = {"", "/abs/rom.nds", "../escape.nds", "a/../b.nds", "./rom.nds", "a//b.nds", "a\\b.nds", "C:rom.nds"};
    for (size_t i = 0; i < sizeof(bad_entries) / sizeof(bad_entries[0]); i++) {
        assert(!validate_entry_relpath(bad_entries[i], err, sizeof(err)));
    }
    const char *bad_unknown[] = {"run", "--dir=/x", "--entry=a.nds", "--save=/s", "--bogus"};
    assert(parse_cli_args(5, bad_unknown, &env, &cmd, err, sizeof(err)) != 0);
}

static void fmt_check(char *dst, size_t cap, const char *a, const char *b) {
    int n = snprintf(dst, cap, "%s%s", a, b);
    assert(n >= 0 && (size_t)n < cap);
}

static void test_input_cfg(void) {
    char tmp_tmpl[] = "/tmp/nds-input-test.XXXXXX";
    char *work = mkdtemp(tmp_tmpl);
    assert(work != NULL);

    char out1[256], out2[256], out3[256], err[256];
    fmt_check(out1, sizeof(out1), work, "/default");
    RetroArchLaunchOpts opts1 = {
        .browse_dir = "/run/content",
        .gizlet_lang = "zh-CN",
        .osd_font_path = "/data/device/runtime/1/share/fonts/GizletSans-Regular.ttf",
    };
    assert(write_retroarch_input_cfg(GIZLET_DEFAULT_INPUT_SH, out1, &opts1, err, sizeof(err)) == 0);
    char l1[512], a1[512];
    fmt_check(l1, sizeof(l1), out1, "/launch.cfg");
    fmt_check(a1, sizeof(a1), out1, "/autoconfig/Microsoft X-Box 360 pad.cfg");
    assert_line(l1, "rgui_browser_directory = \"/run/content\"");
    assert_line(l1, "user_language = \"12\"");
    assert_line(l1, "video_font_path = \"/data/device/runtime/1/share/fonts/GizletSans-Regular.ttf\"");
    assert_line(l1, "menu_swap_ok_cancel_buttons = \"false\"");
    assert_line(l1, "input_analog_deadzone = \"0.18\"");
    assert_line(l1, "input_player1_a = \"space\"");
    assert_line(l1, "input_player1_b = \"backspace\"");
    assert_line(l1, "input_player1_start = \"p\"");
    assert_line(l1, "input_player1_select = \"o\"");
    assert_line(l1, "input_player1_r = \"e\"");
    assert_line(l1, "input_player1_r_y_minus = \"r\"");
    assert_line(l1, "input_player1_r_y_plus = \"f\"");
    assert_line(l1, "input_player1_l2 = \"nul\"");
    assert_line(l1, "input_player1_r2 = \"c\"");
    assert_line(l1, "input_enable_hotkey = \"nul\"");
    assert_line(l1, "input_menu_toggle = \"z\"");
    assert_line(l1, "input_pause_toggle = \"nul\"");
    assert_line(l1, "input_reset = \"nul\"");
    assert_line(l1, "input_exit_emulator = \"nul\"");
    assert_line(l1, "input_load_state = \"nul\"");
    assert_line(l1, "input_save_state = \"nul\"");
    assert_line(l1, "input_toggle_fast_forward = \"nul\"");
    assert_line(l1, "input_hold_fast_forward = \"nul\"");
    assert_line(l1, "input_toggle_slowmotion = \"nul\"");
    assert_line(l1, "input_hold_slowmotion = \"nul\"");
    assert_line(l1, "input_rewind = \"nul\"");
    assert_line(l1, "input_frame_advance = \"nul\"");
    assert_line(l1, "input_toggle_fullscreen = \"nul\"");
    assert_line(l1, "input_movie_record_toggle = \"nul\"");
    assert_line(l1, "input_netplay_game_watch = \"nul\"");

    /* Gamepad: R2 = swap screen (+5), L2 = pause menu (+2), R3 = stylus click (btn 10), Fn (guide/8) never bound. */
    assert_line(a1, "input_b_btn = \"0\"");
    assert_line(a1, "input_a_btn = \"1\"");
    assert_line(a1, "input_device = \"Microsoft X-Box 360 pad\"");
    assert_line(a1, "input_y_btn = \"2\"");
    assert_line(a1, "input_x_btn = \"3\"");
    assert_line(a1, "input_r2_axis = \"+5\"");
    assert_line(a1, "input_r3_btn = \"10\"");
    assert_line(a1, "input_r_x_plus_axis = \"+3\"");
    assert_line(a1, "input_r_y_plus_axis = \"+4\"");
    assert_line(a1, "input_menu_toggle_axis = \"+2\"");
    assert_absent_prefix(a1, "input_l2_");
    assert_absent_prefix(a1, "input_enable_hotkey_btn");
    assert_absent_substr(a1, "\"8\"");

    /* Swapped A/B flips menu_swap_ok_cancel_buttons without double-swapping autoconfig, and guide is ignored. */
    const char *swapped_sh =
        "GIZLET_INPUT_VERSION=1\n"
        "GIZLET_SWAP_AB_RESOLVED=1\n"
        "GIZLET_GAMEPAD_A=south\n"
        "GIZLET_GAMEPAD_B=east\n"
        "GIZLET_GAMEPAD_X=north\n"
        "GIZLET_GAMEPAD_Y=west\n"
        "GIZLET_GAMEPAD_SELECT=guide\n"
        "GIZLET_GAMEPAD_L1=left_shoulder\n"
        "GIZLET_GAMEPAD_R1=right_shoulder\n"
        "GIZLET_GAMEPAD_L2=left_trigger\n"
        "GIZLET_GAMEPAD_R2=right_trigger\n"
        "GIZLET_KEYBOARD_A=Space\n"
        "GIZLET_KEYBOARD_B=Backspace\n"
        "GIZLET_KEYBOARD_L2=Escape\n"
        "GIZLET_DEADZONE_LEFT=0.25\n"
        "GIZLET_DEADZONE_RIGHT=0.22\n";
    fmt_check(out2, sizeof(out2), work, "/swapped");
    RetroArchLaunchOpts opts2 = {.browse_dir = "/run/content", .gizlet_lang = "en", .osd_font_path = NULL};
    assert(write_retroarch_input_cfg(swapped_sh, out2, &opts2, err, sizeof(err)) == 0);
    char l2[512], a2[512];
    fmt_check(l2, sizeof(l2), out2, "/launch.cfg");
    fmt_check(a2, sizeof(a2), out2, "/autoconfig/Microsoft X-Box 360 pad.cfg");
    assert_line(l2, "user_language = \"0\"");
    assert_absent_prefix(l2, "video_font_path");
    assert_line(l2, "menu_swap_ok_cancel_buttons = \"true\"");
    assert_line(l2, "input_menu_toggle = \"escape\"");
    assert_line(a2, "input_b_btn = \"0\"");
    assert_line(a2, "input_a_btn = \"1\"");
    assert_line(a2, "input_menu_toggle_axis = \"+2\"");
    assert_absent_prefix(a2, "input_select_btn");
    assert_absent_substr(a2, "\"8\"");

    /* Unbound L2 omits input_menu_toggle_btn cleanly; unset lang omits user_language. */
    const char *no_l2_sh =
        "GIZLET_INPUT_VERSION=1\n"
        "GIZLET_SWAP_AB_RESOLVED=0\n"
        "GIZLET_DEADZONE_LEFT=0.2\n"
        "GIZLET_DEADZONE_RIGHT=0.18\n";
    fmt_check(out3, sizeof(out3), work, "/nol2");
    RetroArchLaunchOpts opts3 = {.browse_dir = "/run/content", .gizlet_lang = NULL, .osd_font_path = NULL};
    assert(write_retroarch_input_cfg(no_l2_sh, out3, &opts3, err, sizeof(err)) == 0);
    char l3[512], a3[512];
    fmt_check(l3, sizeof(l3), out3, "/launch.cfg");
    fmt_check(a3, sizeof(a3), out3, "/autoconfig/Microsoft X-Box 360 pad.cfg");
    assert_absent_prefix(l3, "user_language");
    assert_absent_prefix(l3, "video_font_path");
    assert_line(l3, "input_menu_toggle = \"nul\"");
    assert_absent_prefix(a3, "input_menu_toggle_");

    /* Validation errors must reject cleanly. */
    assert(write_retroarch_input_cfg("GIZLET_INPUT_VERSION=2\n", out3, &opts3, err, sizeof(err)) != 0);
    assert(write_retroarch_input_cfg("GIZLET_INPUT_VERSION=1\nGIZLET_SWAP_AB_RESOLVED=0\nGIZLET_DEADZONE_LEFT=1.5\nGIZLET_DEADZONE_RIGHT=0.2\n", out3, &opts3, err, sizeof(err)) != 0);
    RetroArchLaunchOpts bad_browse = {.browse_dir = "/bad\"dir", .gizlet_lang = NULL, .osd_font_path = NULL};
    assert(write_retroarch_input_cfg(GIZLET_DEFAULT_INPUT_SH, out3, &bad_browse, err, sizeof(err)) != 0);
    RetroArchLaunchOpts bad_font = {.browse_dir = "/run/content", .gizlet_lang = "zh-CN", .osd_font_path = "/bad\nfont.ttf"};
    assert(write_retroarch_input_cfg(GIZLET_DEFAULT_INPUT_SH, out3, &bad_font, err, sizeof(err)) != 0);

    assert(retroarch_lang_from_gizlet_env(NULL) == -1);
    assert(retroarch_lang_from_gizlet_env("") == -1);
    assert(retroarch_lang_from_gizlet_env("zh-CN") == 12);
    assert(retroarch_lang_from_gizlet_env("zh_CN.UTF-8") == 12);
    assert(retroarch_lang_from_gizlet_env("zh-TW") == 11);
    assert(retroarch_lang_from_gizlet_env("zh-HK") == 11);
    assert(retroarch_lang_from_gizlet_env("zh-Hant") == 11);
    assert(retroarch_lang_from_gizlet_env("ja-JP") == 1);
    assert(retroarch_lang_from_gizlet_env("ko-KR") == 10);
    assert(retroarch_lang_from_gizlet_env("ru-RU") == 9);
    assert(retroarch_lang_from_gizlet_env("en") == 0);
    assert(retroarch_lang_from_gizlet_env("january") == 0);

    char rm_cmd[600];
    assert(snprintf(rm_cmd, sizeof(rm_cmd), "rm -rf '%s'", work) < (int)sizeof(rm_cmd));
    int rc = system(rm_cmd);
    assert(rc == 0);
}

int main(void) {
    test_cli_and_core_mapping();
    test_input_cfg();
    puts("test_runner: all unit tests passed");
    return 0;
}
