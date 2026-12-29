#ifndef GIZLET_NDS_INPUT_CFG_H
#define GIZLET_NDS_INPUT_CFG_H

#include <stdbool.h>
#include <stddef.h>

/* Default Gizlet v1 input payload matching gizlet/os/launcher/src/input_resolve.rs. */
extern const char GIZLET_DEFAULT_INPUT_SH[];

/*
 * Resolves `gizlet input resolve --sh` from the host CLI (checking GIZLET_CLI,
 * /usr/bin/gizlet, then PATH). If no gizlet CLI is installed (and GIZLET_CLI is
 * unset), falls back to GIZLET_DEFAULT_INPUT_SH. If a CLI exists and fails,
 * returns -1 with an error message.
 *
 * Caller frees *out_buf.
 */
int resolve_gizlet_input_sh(char **out_buf, char *err, size_t err_cap);

/*
 * Parses `gizlet input resolve --sh` text and writes:
 *   <out_dir>/launch.cfg
 *   <out_dir>/autoconfig/Microsoft X-Box 360 pad.cfg
 *
 * NDS handheld control convention:
 *   - R2: passed through to melonDS for one-press screen swap (Toggle)
 *   - L2: opens RetroArch's pause menu (not leaked to core)
 *   - Fn (guide): never bound by RetroArch; reserved strictly for Gizlet OS
 *   - Right stick + R3: stylus cursor movement and touch click
 *
 * Returns 0 on success, -1 on validation or I/O error.
 */
int write_retroarch_input_cfg(const char *sh_text, const char *out_dir,
                              const char *browse_dir, char *err, size_t err_cap);

#endif
