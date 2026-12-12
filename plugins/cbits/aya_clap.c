#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include "aya_clap.h"
#include <stdlib.h>
#include <string.h>

struct aya_clap_host {
    HMODULE module;
    const clap_plugin_entry_t *entry;
    const clap_plugin_factory_t *factory;
    const clap_plugin_t *plugin;
    const clap_plugin_audio_ports_t *ports;
    const clap_plugin_params_t *params;
    const clap_plugin_state_t *state;
    const clap_plugin_render_t *render;
    const clap_plugin_latency_t *latency;
    const clap_plugin_tail_t *tail;

    clap_host_t host;
    DWORD main_thread;
    volatile LONG audio_thread;
    volatile LONG callback_requested;
    volatile LONG restart_requested;
    volatile LONG flush_requested;
    bool initialized;
    bool active;
    bool running;

    float input[2][AYA_CLAP_BLOCK];
    float output[2][AYA_CLAP_BLOCK];
};

typedef struct {
    const clap_event_param_value_t *values;
    uint32_t count;
} aya_clap_events_t;

static uint32_t CLAP_ABI event_count(const clap_input_events_t *input) {
    const aya_clap_events_t *events = input->ctx;
    return events->count;
}

static const clap_event_header_t *CLAP_ABI get_event(const clap_input_events_t *input,
                                                    uint32_t index) {
    const aya_clap_events_t *events = input->ctx;
    return index < events->count ? &events->values[index].header : NULL;
}

/* This host has no destination for plugin-emitted note or parameter events. */
static bool CLAP_ABI discard_event(const clap_output_events_t *output,
                                   const clap_event_header_t *event) {
    (void)output;
    (void)event;
    return false;
}

static aya_clap_events_t empty_events = {0};
static const clap_input_events_t no_input_events = {&empty_events, event_count, get_event};
static const clap_output_events_t no_output_events = {NULL, discard_event};

static bool CLAP_ABI is_main_thread(const clap_host_t *host) {
    const aya_clap_host_t *session = host->host_data;
    return GetCurrentThreadId() == session->main_thread;
}

static bool CLAP_ABI is_audio_thread(const clap_host_t *host) {
    aya_clap_host_t *session = host->host_data;
    return (DWORD)InterlockedCompareExchange(&session->audio_thread, 0, 0) ==
           GetCurrentThreadId();
}

static void CLAP_ABI request_restart(const clap_host_t *host) {
    aya_clap_host_t *session = host->host_data;
    InterlockedExchange(&session->restart_requested, 1);
}

static void CLAP_ABI request_process(const clap_host_t *host) {
    /* Processing is driven by the WAV, including the user's explicit tail. */
    (void)host;
}

static void CLAP_ABI request_callback(const clap_host_t *host) {
    aya_clap_host_t *session = host->host_data;
    InterlockedExchange(&session->callback_requested, 1);
}

static void CLAP_ABI request_flush(const clap_host_t *host) {
    aya_clap_host_t *session = host->host_data;
    InterlockedExchange(&session->flush_requested, 1);
}

static void CLAP_ABI rescan_params(const clap_host_t *host, clap_param_rescan_flags flags) {
    const aya_clap_host_t *session = host->host_data;
    /* There is no cached metadata to invalidate. Layout is fixed while active. */
    if (session->active && (flags & CLAP_PARAM_RESCAN_ALL)) request_restart(host);
}

static void CLAP_ABI clear_parameter(const clap_host_t *host, clap_id id,
                                     clap_param_clear_flags flags) {
    (void)host;
    (void)id;
    (void)flags;
}

static void CLAP_ABI latency_changed(const clap_host_t *host) {
    const aya_clap_host_t *session = host->host_data;
    /* The initial latency is read after activate, before starting processing. */
    if (session->active) request_restart(host);
}

static void CLAP_ABI state_dirty(const clap_host_t *host) {
    (void)host;
}

static const clap_host_thread_check_t thread_check = {is_main_thread, is_audio_thread};
static const clap_host_params_t host_params = {rescan_params, clear_parameter, request_flush};
static const clap_host_latency_t host_latency = {latency_changed};
static const clap_host_state_t host_state = {state_dirty};

static const void *CLAP_ABI get_extension(const clap_host_t *host, const char *id) {
    (void)host;
    if (!id) return NULL;
    if (!strcmp(id, CLAP_EXT_THREAD_CHECK)) return &thread_check;
    if (!strcmp(id, CLAP_EXT_PARAMS)) return &host_params;
    if (!strcmp(id, CLAP_EXT_LATENCY)) return &host_latency;
    if (!strcmp(id, CLAP_EXT_STATE)) return &host_state;
    return NULL;
}

static bool compatible(clap_version_t version) {
    return version.major == CLAP_VERSION_MAJOR;
}

int aya_clap_open(const wchar_t *path, const char *utf8_path, aya_clap_host_t **out,
                  uint32_t *system_error) {
    *out = NULL;
    *system_error = 0;
    aya_clap_host_t *session = calloc(1, sizeof *session);
    if (!session) return AYA_CLAP_ALLOC;

    /* This code only runs in the worker. Avoid crash dialogs holding it open. */
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX | SEM_NOOPENFILEERRORBOX);
    session->module = LoadLibraryExW(path, NULL,
        LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!session->module) {
        *system_error = GetLastError();
        aya_clap_close(session);
        return AYA_CLAP_LOAD;
    }

    session->entry = (const clap_plugin_entry_t *)(uintptr_t)
        GetProcAddress(session->module, "clap_entry");
    int result;
    if (!session->entry) {
        result = AYA_CLAP_ENTRY;
    } else if (!compatible(session->entry->clap_version)) {
        result = AYA_CLAP_ABI;
    } else if (!session->entry->init || !session->entry->deinit || !session->entry->get_factory) {
        result = AYA_CLAP_ENTRY;
    } else if (!session->entry->init(utf8_path)) {
        result = AYA_CLAP_ENTRY_INIT;
    } else {
        session->initialized = true;
        session->factory = session->entry->get_factory(CLAP_PLUGIN_FACTORY_ID);
        result = session->factory && session->factory->get_plugin_count &&
                 session->factory->get_plugin_descriptor && session->factory->create_plugin
                     ? AYA_CLAP_OK : AYA_CLAP_FACTORY;
    }
    if (result != AYA_CLAP_OK) {
        aya_clap_close(session);
        return result;
    }
    session->main_thread = GetCurrentThreadId();
    session->host = (clap_host_t) {
        CLAP_VERSION, session, "Aya Offline", "Aya contributors",
        "https://github.com/M-simplifier/aya-daw", "1.0",
        get_extension, request_restart, request_process, request_callback
    };
    *out = session;
    return AYA_CLAP_OK;
}

void aya_clap_close(aya_clap_host_t *session) {
    (void)aya_clap_finish(session);
    if (session->plugin && session->plugin->destroy) session->plugin->destroy(session->plugin);
    if (session->initialized) session->entry->deinit();
    if (session->module) FreeLibrary(session->module);
    free(session);
}

uint32_t aya_clap_count(aya_clap_host_t *session) {
    return session->factory->get_plugin_count(session->factory);
}

const clap_plugin_descriptor_t *aya_clap_descriptor(aya_clap_host_t *session, uint32_t index) {
    return session->factory->get_plugin_descriptor(session->factory, index);
}

const clap_plugin_descriptor_t *aya_clap_selected(aya_clap_host_t *session) {
    return session->plugin->desc;
}

int aya_clap_select(aya_clap_host_t *session, const char *id) {
    const uint32_t count = aya_clap_count(session);
    if (count > AYA_CLAP_MAX_ITEMS) return AYA_CLAP_COUNT;
    const clap_plugin_descriptor_t *match = NULL;
    for (uint32_t i = 0; i < count; ++i) {
        const clap_plugin_descriptor_t *descriptor = aya_clap_descriptor(session, i);
        if (descriptor && descriptor->id && !strcmp(id, descriptor->id)) {
            if (match) return AYA_CLAP_ID;
            match = descriptor;
        }
    }
    if (!match) return AYA_CLAP_ID;
    if (!compatible(match->clap_version)) return AYA_CLAP_ABI;
    session->plugin = session->factory->create_plugin(session->factory, &session->host, id);
    const clap_plugin_t *plugin = session->plugin;
    if (!plugin || !plugin->desc || !plugin->desc->id || strcmp(id, plugin->desc->id) ||
        !plugin->init || !plugin->destroy || !plugin->activate || !plugin->deactivate ||
        !plugin->start_processing || !plugin->stop_processing || !plugin->process ||
        !plugin->get_extension || !plugin->on_main_thread) return AYA_CLAP_INSTANCE;
    if (!plugin->init(plugin)) return AYA_CLAP_INIT;

    session->ports = plugin->get_extension(plugin, CLAP_EXT_AUDIO_PORTS);
    session->params = plugin->get_extension(plugin, CLAP_EXT_PARAMS);
    session->state = plugin->get_extension(plugin, CLAP_EXT_STATE);
    session->render = plugin->get_extension(plugin, CLAP_EXT_RENDER);
    session->latency = plugin->get_extension(plugin, CLAP_EXT_LATENCY);
    session->tail = plugin->get_extension(plugin, CLAP_EXT_TAIL);
    if (session->ports && (!session->ports->count || !session->ports->get)) return AYA_CLAP_PORTS;
    if (session->params && (!session->params->count || !session->params->get_info ||
        !session->params->get_value || !session->params->flush)) return AYA_CLAP_PARAMS;
    if (session->render && (!session->render->has_hard_realtime_requirement ||
        !session->render->set)) return AYA_CLAP_RENDER_MODE;
    return aya_clap_callbacks(session);
}

int aya_clap_callbacks(aya_clap_host_t *session) {
    /* Dispatch on the worker's main thread between API calls or audio blocks. */
    for (unsigned i = 0; i < 32; ++i) {
        const bool main_pending = InterlockedExchange(&session->callback_requested, 0) != 0;
        const bool flush_pending = !session->active &&
            InterlockedExchange(&session->flush_requested, 0) != 0;
        if (!main_pending && !flush_pending) {
            return session->active && InterlockedCompareExchange(&session->restart_requested, 0, 0)
                ? AYA_CLAP_RESTART : AYA_CLAP_OK;
        }
        if (main_pending) session->plugin->on_main_thread(session->plugin);
        if (flush_pending && session->params)
            session->params->flush(session->plugin, &no_input_events, &no_output_events);
    }
    return AYA_CLAP_CALLBACKS;
}

uint32_t aya_clap_port_count(aya_clap_host_t *session, int input) {
    return session->ports ? session->ports->count(session->plugin, input != 0) : 0;
}

int aya_clap_port(aya_clap_host_t *session, int input, uint32_t index, clap_audio_port_info_t *out) {
    memset(out, 0, sizeof *out);
    return session->ports && session->ports->get(session->plugin, index, input != 0, out)
        ? AYA_CLAP_OK : AYA_CLAP_PORTS;
}

uint32_t aya_clap_param_count(aya_clap_host_t *session) {
    return session->params ? session->params->count(session->plugin) : 0;
}

int aya_clap_param(aya_clap_host_t *session, uint32_t index, clap_param_info_t *out) {
    memset(out, 0, sizeof *out);
    return session->params && session->params->get_info(session->plugin, index, out)
        ? AYA_CLAP_OK : AYA_CLAP_PARAMS;
}

int aya_clap_param_value(aya_clap_host_t *session, clap_id id, double *out) {
    return session->params && session->params->get_value(session->plugin, id, out);
}

int aya_clap_param_text(aya_clap_host_t *session, clap_id id, double value, char *out,
                       uint32_t capacity) {
    memset(out, 0, capacity);
    return session->params && session->params->value_to_text &&
        session->params->value_to_text(session->plugin, id, value, out, capacity);
}

int aya_clap_set_params(aya_clap_host_t *session, uint32_t count, const clap_id *ids,
                       const double *values) {
    if (!count) return AYA_CLAP_OK;
    if (!session->params) return AYA_CLAP_PARAMS;
    clap_event_param_value_t *events = calloc(count, sizeof *events);
    if (!events) return AYA_CLAP_ALLOC;
    for (uint32_t i = 0; i < count; ++i) {
        events[i] = (clap_event_param_value_t) {
            .header = {sizeof *events, 0, CLAP_CORE_EVENT_SPACE_ID, CLAP_EVENT_PARAM_VALUE,
                       CLAP_EVENT_DONT_RECORD},
            .param_id = ids[i], .note_id = -1, .port_index = -1, .channel = -1, .key = -1,
            .value = values[i]
        };
    }
    aya_clap_events_t context = {events, count};
    const clap_input_events_t input = {&context, event_count, get_event};
    session->params->flush(session->plugin, &input, &no_output_events);
    free(events);
    return aya_clap_callbacks(session);
}

int aya_clap_has_state(aya_clap_host_t *session) {
    return session->state && session->state->load && session->state->save;
}

int aya_clap_has_render(aya_clap_host_t *session) {
    return session->render != NULL;
}

int aya_clap_needs_realtime(aya_clap_host_t *session) {
    return session->render && session->render->has_hard_realtime_requirement(session->plugin);
}

typedef struct {
    const uint8_t *bytes;
    size_t remaining;
} aya_clap_reader_t;

static int64_t CLAP_ABI read_state(const clap_istream_t *stream, void *buffer, uint64_t size) {
    aya_clap_reader_t *reader = stream->ctx;
    size_t count = size > reader->remaining ? reader->remaining : (size_t)size;
    if (count) {
        memcpy(buffer, reader->bytes, count);
        reader->bytes += count;
        reader->remaining -= count;
    }
    return (int64_t)count;
}

int aya_clap_load_state(aya_clap_host_t *session, const uint8_t *bytes, size_t size) {
    if (!aya_clap_has_state(session)) return AYA_CLAP_STATE_UNSUPPORTED;
    aya_clap_reader_t reader = {bytes, size};
    const clap_istream_t stream = {&reader, read_state};
    if (!session->state->load(session->plugin, &stream)) return AYA_CLAP_STATE_LOAD;
    return aya_clap_callbacks(session);
}

typedef struct {
    uint8_t *bytes;
    size_t capacity;
    size_t written;
    bool overflow;
} aya_clap_writer_t;

static int64_t CLAP_ABI write_state(const clap_ostream_t *stream, const void *buffer, uint64_t size) {
    aya_clap_writer_t *writer = stream->ctx;
    if (writer->overflow || size > writer->capacity - writer->written) {
        writer->overflow = true;
        return -1;
    }
    if (size) memcpy(writer->bytes + writer->written, buffer, (size_t)size);
    writer->written += (size_t)size;
    return (int64_t)size;
}

int aya_clap_save_state(aya_clap_host_t *session, uint8_t *bytes, size_t capacity, size_t *out) {
    if (!aya_clap_has_state(session)) return AYA_CLAP_STATE_UNSUPPORTED;
    aya_clap_writer_t writer = {bytes, capacity, 0, false};
    const clap_ostream_t stream = {&writer, write_state};
    const bool saved = session->state->save(session->plugin, &stream);
    if (writer.overflow) return AYA_CLAP_STATE_CAPACITY;
    if (!saved) return AYA_CLAP_STATE_SAVE;
    *out = writer.written;
    return aya_clap_callbacks(session);
}

int aya_clap_begin(aya_clap_host_t *session, double rate, uint32_t *latency) {
    const clap_plugin_t *plugin = session->plugin;
    if (aya_clap_needs_realtime(session)) return AYA_CLAP_REALTIME;
    if (session->render && !session->render->set(plugin, CLAP_RENDER_OFFLINE))
        return AYA_CLAP_RENDER_MODE;
    int callbacks = aya_clap_callbacks(session);
    if (callbacks != AYA_CLAP_OK) return callbacks;
    InterlockedExchange(&session->restart_requested, 0);
    if (!plugin->activate(plugin, rate, 1, AYA_CLAP_BLOCK)) return AYA_CLAP_ACTIVATE;
    session->active = true;
    *latency = session->latency && session->latency->get ? session->latency->get(plugin) : 0;
    callbacks = aya_clap_callbacks(session);
    if (callbacks != AYA_CLAP_OK) return callbacks;
    InterlockedExchange(&session->audio_thread, (LONG)GetCurrentThreadId());
    session->running = plugin->start_processing(plugin);
    InterlockedExchange(&session->audio_thread, 0);
    if (!session->running) return AYA_CLAP_START;
    return aya_clap_callbacks(session);
}

int aya_clap_process_block(aya_clap_host_t *session, int64_t position, uint32_t frames,
                           uint32_t input_frames, const float *source, float *destination) {
    if (!session->running || frames > AYA_CLAP_BLOCK || input_frames > frames)
        return AYA_CLAP_PROCESS;
    for (uint32_t i = 0; i < input_frames; ++i) {
        session->input[0][i] = source[2*i];
        session->input[1][i] = source[2*i+1];
    }
    for (unsigned channel = 0; channel < 2; ++channel) {
        memset(session->input[channel] + input_frames, 0, (frames - input_frames) * sizeof(float));
        memset(session->output[channel], 0, frames * sizeof(float));
    }
    float *in_channels[2] = {session->input[0], session->input[1]};
    float *out_channels[2] = {session->output[0], session->output[1]};
    clap_audio_buffer_t in = {.data32 = in_channels, .channel_count = 2};
    clap_audio_buffer_t out = {.data32 = out_channels, .channel_count = 2};
    const clap_process_t process = {
        .steady_time = position, .frames_count = frames,
        .audio_inputs = &in, .audio_outputs = &out,
        .audio_inputs_count = 1, .audio_outputs_count = 1,
        .in_events = &no_input_events, .out_events = &no_output_events
    };
    InterlockedExchange(&session->flush_requested, 0);
    InterlockedExchange(&session->audio_thread, (LONG)GetCurrentThreadId());
    clap_process_status status = session->plugin->process(session->plugin, &process);
    InterlockedExchange(&session->audio_thread, 0);
    if (status < CLAP_PROCESS_CONTINUE || status > CLAP_PROCESS_SLEEP) return AYA_CLAP_PROCESS;
    for (uint32_t i = 0; i < frames; ++i) {
        destination[2*i] = session->output[0][i];
        destination[2*i+1] = session->output[1][i];
    }
    return aya_clap_callbacks(session);
}

int aya_clap_finish(aya_clap_host_t *session) {
    const bool active = session->active;
    if (session->running) {
        InterlockedExchange(&session->audio_thread, (LONG)GetCurrentThreadId());
        session->plugin->stop_processing(session->plugin);
        InterlockedExchange(&session->audio_thread, 0);
        session->running = false;
    }
    if (active) {
        session->plugin->deactivate(session->plugin);
        session->active = false;
        return aya_clap_callbacks(session);
    }
    return AYA_CLAP_OK;
}

int aya_clap_reported_tail(aya_clap_host_t *session, uint32_t *out) {
    if (!session->tail || !session->tail->get) return 0;
    *out = session->tail->get(session->plugin);
    return 1;
}

uint32_t aya_clap_publish(const wchar_t *source, const wchar_t *destination) {
    /* The staged file is on the same volume. No replacement or copy fallback. */
    if (MoveFileExW(source, destination, MOVEFILE_WRITE_THROUGH)) return 0;
    return GetLastError();
}
