#ifndef AYA_CLAP_H
#define AYA_CLAP_H

#include <stddef.h>
#include <clap/entry.h>
#include <clap/factory/plugin-factory.h>
#include <clap/ext/audio-ports.h>
#include <clap/ext/latency.h>
#include <clap/ext/params.h>
#include <clap/ext/render.h>
#include <clap/ext/state.h>
#include <clap/ext/tail.h>
#include <clap/ext/thread-check.h>

typedef struct aya_clap_host aya_clap_host_t;

enum aya_clap_result {
    AYA_CLAP_OK = 0,
    AYA_CLAP_ALLOC,
    AYA_CLAP_LOAD,
    AYA_CLAP_ENTRY,
    AYA_CLAP_ABI,
    AYA_CLAP_ENTRY_INIT,
    AYA_CLAP_FACTORY,
    AYA_CLAP_COUNT,
    AYA_CLAP_ID,
    AYA_CLAP_INSTANCE,
    AYA_CLAP_INIT,
    AYA_CLAP_CALLBACKS,
    AYA_CLAP_PORTS,
    AYA_CLAP_PARAMS,
    AYA_CLAP_STATE_UNSUPPORTED,
    AYA_CLAP_STATE_LOAD,
    AYA_CLAP_STATE_SAVE,
    AYA_CLAP_STATE_CAPACITY,
    AYA_CLAP_REALTIME,
    AYA_CLAP_RENDER_MODE,
    AYA_CLAP_ACTIVATE,
    AYA_CLAP_START,
    AYA_CLAP_PROCESS,
    AYA_CLAP_RESTART
};

enum {
    AYA_CLAP_BLOCK = 1024,
    AYA_CLAP_MAX_ITEMS = 4096
};

int aya_clap_open(const wchar_t *, const char *, aya_clap_host_t **, uint32_t *);
void aya_clap_close(aya_clap_host_t *);
uint32_t aya_clap_count(aya_clap_host_t *);
const clap_plugin_descriptor_t *aya_clap_descriptor(aya_clap_host_t *, uint32_t);
const clap_plugin_descriptor_t *aya_clap_selected(aya_clap_host_t *);
int aya_clap_select(aya_clap_host_t *, const char *);
int aya_clap_callbacks(aya_clap_host_t *);

uint32_t aya_clap_port_count(aya_clap_host_t *, int);
int aya_clap_port(aya_clap_host_t *, int, uint32_t, clap_audio_port_info_t *);
uint32_t aya_clap_param_count(aya_clap_host_t *);
int aya_clap_param(aya_clap_host_t *, uint32_t, clap_param_info_t *);
int aya_clap_param_value(aya_clap_host_t *, clap_id, double *);
int aya_clap_param_text(aya_clap_host_t *, clap_id, double, char *, uint32_t);
int aya_clap_set_params(aya_clap_host_t *, uint32_t, const clap_id *, const double *);

int aya_clap_has_state(aya_clap_host_t *);
int aya_clap_has_render(aya_clap_host_t *);
int aya_clap_needs_realtime(aya_clap_host_t *);
int aya_clap_load_state(aya_clap_host_t *, const uint8_t *, size_t);
int aya_clap_save_state(aya_clap_host_t *, uint8_t *, size_t, size_t *);

int aya_clap_begin(aya_clap_host_t *, double, uint32_t *);
int aya_clap_process_block(aya_clap_host_t *, int64_t, uint32_t, uint32_t, const float *, float *);
int aya_clap_finish(aya_clap_host_t *);
int aya_clap_reported_tail(aya_clap_host_t *, uint32_t *);

uint32_t aya_clap_publish(const wchar_t *, const wchar_t *);

#endif
