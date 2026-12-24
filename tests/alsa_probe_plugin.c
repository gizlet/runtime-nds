#define _GNU_SOURCE

#include <alsa/asoundlib.h>
#include <alsa/pcm_external.h>
#include <stdio.h>
#include <stdlib.h>

SND_PCM_PLUGIN_DEFINE_FUNC(gizlet_probe) {
    (void)root;
    (void)conf;
    const char *marker = getenv("GIZLET_ALSA_PROBE_MARKER");
    if (!marker || !marker[0]) {
        marker = "/save/alsa_plugin_opened.txt";
    }
    FILE *f = fopen(marker, "w");
    if (f) {
        fprintf(f, "opened=%s\n", name ? name : "");
        fclose(f);
    }
    return snd_pcm_open(pcmp, "null", stream, mode);
}

SND_PCM_PLUGIN_SYMBOL(gizlet_probe);
