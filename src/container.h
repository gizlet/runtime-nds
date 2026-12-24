#ifndef GIZLET_NDS_CONTAINER_H
#define GIZLET_NDS_CONTAINER_H

#include "cli.h"

/* Executes RetroArch + melonDS inside private mount + PID namespaces. Returns child exit code. */
int run_retroarch_container(const RunConfig *cfg);

#endif
