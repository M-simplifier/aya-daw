/* Original Aya test plugin. Its output is a three-frame delay and an eight-frame echo. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <clap/entry.h>
#include <clap/factory/plugin-factory.h>
#include <clap/ext/audio-ports.h>
#include <clap/ext/latency.h>
#include <clap/ext/params.h>
#include <clap/ext/render.h>
#include <clap/ext/state.h>
#include <clap/ext/tail.h>
#include <clap/ext/thread-check.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef enum { Effect, Mono, Realtime, ProcessError, Nonfinite, Slow, ExitEarly, Restart } Kind;

static const char *const features[] = {CLAP_PLUGIN_FEATURE_AUDIO_EFFECT, NULL};
#define FIXTURE(suffix, name) {CLAP_VERSION_INIT, "org.aya.fixture." suffix, name, "Aya tests", \
                               NULL, NULL, NULL, "1.0.0", "Original fixture", features}
static const clap_plugin_descriptor_t variants[] = {
    FIXTURE("effect", "Gain and echo"),
    FIXTURE("mono", "Mono control"),
    FIXTURE("realtime", "Realtime control"),
    FIXTURE("error", "Process error control"),
    FIXTURE("nonfinite", "Nonfinite control"),
    FIXTURE("slow", "Timeout control"),
    FIXTURE("exit", "Worker exit control"),
    FIXTURE("restart", "Restart control")
};

enum { Feedback = 8, Latency = 3, GainId = 17, MeterId = 19, StepId = 21 };

typedef struct {
    clap_plugin_t plugin;
    const clap_host_t *host;
    const clap_host_thread_check_t *thread;
    Kind kind;
    bool callback_seen;
    bool offline;
    uint32_t max_frames;
    int64_t next_frame;
    unsigned cursor;
    float history[Feedback][2];
    double gain;
    double stepped;
} Fixture;

static Fixture *fixture(const clap_plugin_t *plugin) {
    return plugin->plugin_data;
}

static bool CLAP_ABI initialize(const clap_plugin_t *plugin) {
    Fixture *fx = fixture(plugin);
    fx->thread = fx->host->get_extension(fx->host, CLAP_EXT_THREAD_CHECK);
    fx->host->request_callback(fx->host);
    return fx->thread && fx->thread->is_main_thread(fx->host);
}

static void CLAP_ABI destroy(const clap_plugin_t *plugin) { free(fixture(plugin)); }
static void CLAP_ABI noop(const clap_plugin_t *plugin) { (void)plugin; }

static void CLAP_ABI callback(const clap_plugin_t *plugin) {
    Fixture *fx = fixture(plugin);
    fx->callback_seen = fx->thread->is_main_thread(fx->host) &&
        !fx->thread->is_audio_thread(fx->host);
}

static bool CLAP_ABI activate(const clap_plugin_t *plugin, double rate, uint32_t min_frames,
                              uint32_t max_frames) {
    Fixture *fx = fixture(plugin);
    fx->max_frames = max_frames;
    return fx->offline && fx->callback_seen && min_frames == 1 &&
        (rate == 48000 || rate == 44100) && fx->thread->is_main_thread(fx->host);
}

static bool CLAP_ABI start(const clap_plugin_t *plugin) {
    Fixture *fx = fixture(plugin);
    return fx->thread->is_audio_thread(fx->host);
}

static clap_process_status CLAP_ABI process(const clap_plugin_t *plugin, const clap_process_t *p) {
    Fixture *fx = fixture(plugin);
    if (!fx->thread->is_audio_thread(fx->host) || p->steady_time != fx->next_frame ||
        p->frames_count > fx->max_frames || !p->frames_count || p->transport ||
        p->audio_inputs_count != 1 || p->audio_outputs_count != 1 ||
        p->audio_inputs[0].channel_count != 2 || p->audio_outputs[0].channel_count != 2)
        return CLAP_PROCESS_ERROR;
    if (fx->kind == ProcessError) return CLAP_PROCESS_ERROR;
    if (fx->kind == Nonfinite) {
        p->audio_outputs[0].data32[0][0] = NAN;
        return CLAP_PROCESS_CONTINUE;
    }
    if (fx->kind == Slow) Sleep(10000);
    if (fx->kind == ExitEarly) ExitProcess(23);
    if (fx->kind == Restart) fx->host->request_restart(fx->host);

    for (uint32_t frame = 0; frame < p->frames_count; ++frame) {
        const unsigned delayed = (fx->cursor + Feedback - Latency) % Feedback;
        for (unsigned channel = 0; channel < 2; ++channel) {
            const float sample = p->audio_inputs[0].data32[channel][frame];
            p->audio_outputs[0].data32[channel][frame] =
                (float)fx->gain * fx->history[delayed][channel] +
                0.25f * fx->history[fx->cursor][channel];
            fx->history[fx->cursor][channel] = sample;
        }
        fx->cursor = (fx->cursor + 1) % Feedback;
    }
    fx->next_frame += p->frames_count;
    return CLAP_PROCESS_TAIL;
}

static uint32_t CLAP_ABI port_count(const clap_plugin_t *plugin, bool input) {
    (void)plugin;
    (void)input;
    return 1;
}

static bool CLAP_ABI port(const clap_plugin_t *plugin, uint32_t index, bool input,
                         clap_audio_port_info_t *out) {
    if (index != 0) return false;
    const bool mono = fixture(plugin)->kind == Mono;
    *out = (clap_audio_port_info_t) {
        .id = 0, .flags = CLAP_AUDIO_PORT_IS_MAIN, .channel_count = mono ? 1 : 2,
        .port_type = mono ? CLAP_PORT_MONO : CLAP_PORT_STEREO, .in_place_pair = CLAP_INVALID_ID
    };
    strcpy(out->name, input ? "Input" : "Output");
    return true;
}

static uint32_t CLAP_ABI param_count(const clap_plugin_t *plugin) { (void)plugin; return 3; }

static bool CLAP_ABI param(const clap_plugin_t *plugin, uint32_t index, clap_param_info_t *out) {
    (void)plugin;
    if (index > 2) return false;
    *out = (clap_param_info_t) {
        .id = index == 0 ? GainId : index == 1 ? MeterId : StepId,
        .flags = index == 0 ? CLAP_PARAM_IS_AUTOMATABLE :
                 index == 1 ? CLAP_PARAM_IS_READONLY : CLAP_PARAM_IS_STEPPED,
        .min_value = 0, .max_value = index == 0 ? 4 : 1, .default_value = index == 2 ? 0 : 1
    };
    strcpy(out->name, index == 0 ? "Gain" : index == 1 ? "Meter" : "Step");
    strcpy(out->module, "Fixture");
    return true;
}

static bool CLAP_ABI value(const clap_plugin_t *plugin, clap_id id, double *out) {
    if (id == GainId) *out = fixture(plugin)->gain;
    else if (id == MeterId) *out = 1;
    else if (id == StepId) *out = fixture(plugin)->stepped;
    else return false;
    return true;
}

static bool CLAP_ABI value_text(const clap_plugin_t *plugin, clap_id id, double value,
                                char *out, uint32_t capacity) {
    (void)plugin;
    (void)id;
    const int length = snprintf(out, capacity, "%.1f", value);
    return length >= 0 && (uint32_t)length < capacity;
}

static bool CLAP_ABI text_value(const clap_plugin_t *plugin, clap_id id, const char *text,
                                double *out) {
    (void)plugin;
    (void)id;
    const char *end;
    char *rest;
    *out = strtod(text, &rest);
    end = rest;
    return end != text && *end == '\0';
}

static void CLAP_ABI flush(const clap_plugin_t *plugin, const clap_input_events_t *in,
                           const clap_output_events_t *out) {
    (void)out;
    for (uint32_t i = 0; i < in->size(in); ++i) {
        const clap_event_header_t *header = in->get(in, i);
        if (!header || header->space_id != CLAP_CORE_EVENT_SPACE_ID ||
            header->type != CLAP_EVENT_PARAM_VALUE || header->time != 0) continue;
        const clap_event_param_value_t *event = (const clap_event_param_value_t *)header;
        if (event->note_id != -1 || event->port_index != -1 ||
            event->channel != -1 || event->key != -1) continue;
        if (event->param_id == GainId) fixture(plugin)->gain = event->value;
        if (event->param_id == StepId) fixture(plugin)->stepped = event->value;
    }
}

static bool CLAP_ABI save(const clap_plugin_t *plugin, const clap_ostream_t *stream) {
    const double state[] = {fixture(plugin)->gain, fixture(plugin)->stepped};
    for (unsigned index = 0; index < sizeof state; ++index) {
        if (stream->write(stream, (const uint8_t *)state + index, 1) != 1) return false;
    }
    return true;
}

static bool CLAP_ABI load(const clap_plugin_t *plugin, const clap_istream_t *stream) {
    double state[2];
    for (unsigned index = 0; index < sizeof state; ++index) {
        if (stream->read(stream, (uint8_t *)state + index, 1) != 1) return false;
    }
    if (stream->read(stream, state, 1) != 0 || !isfinite(state[0]) ||
        state[0] < 0 || state[0] > 4 || (state[1] != 0 && state[1] != 1)) return false;
    fixture(plugin)->gain = state[0];
    fixture(plugin)->stepped = state[1];
    return true;
}

static bool CLAP_ABI realtime(const clap_plugin_t *plugin) { return fixture(plugin)->kind == Realtime; }

static bool CLAP_ABI set_mode(const clap_plugin_t *plugin, clap_plugin_render_mode mode) {
    fixture(plugin)->offline = mode == CLAP_RENDER_OFFLINE;
    return true;
}

static uint32_t CLAP_ABI latency(const clap_plugin_t *plugin) { (void)plugin; return Latency; }
static uint32_t CLAP_ABI tail(const clap_plugin_t *plugin) { (void)plugin; return Feedback - Latency; }

static const void *CLAP_ABI extension(const clap_plugin_t *plugin, const char *name) {
    (void)plugin;
    static const clap_plugin_audio_ports_t ports = {port_count, port};
    static const clap_plugin_params_t params = {param_count, param, value, value_text, text_value, flush};
    static const clap_plugin_state_t state = {save, load};
    static const clap_plugin_render_t mode = {realtime, set_mode};
    static const clap_plugin_latency_t latency_ext = {latency};
    static const clap_plugin_tail_t tail_ext = {tail};
    if (!strcmp(name, CLAP_EXT_AUDIO_PORTS)) return &ports;
    if (!strcmp(name, CLAP_EXT_PARAMS)) return &params;
    if (!strcmp(name, CLAP_EXT_STATE)) return &state;
    if (!strcmp(name, CLAP_EXT_RENDER)) return &mode;
    if (!strcmp(name, CLAP_EXT_LATENCY)) return &latency_ext;
    if (!strcmp(name, CLAP_EXT_TAIL)) return &tail_ext;
    return NULL;
}

static uint32_t CLAP_ABI count(const clap_plugin_factory_t *factory) {
    (void)factory;
    return sizeof variants / sizeof *variants;
}

static const clap_plugin_descriptor_t *CLAP_ABI descriptor(const clap_plugin_factory_t *factory,
                                                            uint32_t index) {
    return index < count(factory) ? &variants[index] : NULL;
}

static const clap_plugin_t *CLAP_ABI create(const clap_plugin_factory_t *factory,
                                           const clap_host_t *host, const char *id) {
    for (uint32_t index = 0; index < count(factory); ++index) {
        if (strcmp(id, variants[index].id)) continue;
        Fixture *fx = calloc(1, sizeof *fx);
        if (!fx) return NULL;
        fx->kind = (Kind)index;
        fx->host = host;
        fx->gain = 1;
        fx->plugin = (clap_plugin_t) {
            &variants[index], fx, initialize, destroy, activate, noop, start, noop, noop,
            process, extension, callback
        };
        return &fx->plugin;
    }
    return NULL;
}

static bool CLAP_ABI entry_init(const char *path) {
    /* Check the UTF-8 .clap path passed by the host, independently of Win32 loading. */
    const size_t length = strlen(path);
    return length > 5 && !_stricmp(path + length - 5, ".clap");
}
static void CLAP_ABI entry_deinit(void) {}

static const void *CLAP_ABI get_factory(const char *id) {
    static const clap_plugin_factory_t factory = {count, descriptor, create};
    return !strcmp(id, CLAP_PLUGIN_FACTORY_ID) ? &factory : NULL;
}

CLAP_EXPORT const clap_plugin_entry_t clap_entry = {
    CLAP_VERSION_INIT, entry_init, entry_deinit, get_factory
};
