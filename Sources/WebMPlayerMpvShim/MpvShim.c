#include "WebMPlayerMpvShim.h"

#include <CoreFoundation/CoreFoundation.h>
#include <OpenGL/gl3.h>
#include <mpv/client.h>
#include <mpv/render.h>
#include <mpv/render_gl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define WMPV_RETIRED_LIVE_SEEK_CAPACITY 32

struct WMpvPlayer {
    mpv_handle *handle;
    mpv_render_context *render_context;
    int live_seek_in_flight;
    uint64_t live_seek_request_id;
    uint64_t next_live_seek_sequence;
    int retired_live_seek_count;
    uint64_t retired_live_seek_ids[WMPV_RETIRED_LIVE_SEEK_CAPACITY];
    int has_pending_live_seek;
    double pending_live_seek_target;
    const char *async_seek_flags;
    /// 1 after MPV_EVENT_FILE_LOADED.
    int file_loaded;
    /// mpv error code from an END_FILE error (the file did not open), 0 otherwise.
    int load_error;
};

static const uint64_t WMPV_LIVE_SEEK_REQUEST_BASE = 0x574d505653000000ULL;
static const uint64_t WMPV_LIVE_SEEK_REQUEST_MASK = 0xffffffffff000000ULL;
static const char *WMPV_LIVE_SEEK_FLAGS = "absolute+keyframes";
static const char *WMPV_SCRUB_SEEK_FLAGS = "absolute+exact";

static int wmpv_is_live_seek_request_id(uint64_t request_id) {
    return (request_id & WMPV_LIVE_SEEK_REQUEST_MASK) == WMPV_LIVE_SEEK_REQUEST_BASE;
}

static uint64_t wmpv_next_live_seek_request_id(WMpvPlayer *player) {
    player->next_live_seek_sequence += 1;
    return WMPV_LIVE_SEEK_REQUEST_BASE | (player->next_live_seek_sequence & 0x00ffffffULL);
}

static void wmpv_retire_live_seek_id(WMpvPlayer *player, uint64_t request_id) {
    if (!player || !request_id) {
        return;
    }
    if (player->retired_live_seek_count >= WMPV_RETIRED_LIVE_SEEK_CAPACITY) {
        return;
    }
    player->retired_live_seek_ids[player->retired_live_seek_count] = request_id;
    player->retired_live_seek_count += 1;
}

static int wmpv_forget_retired_live_seek_id(WMpvPlayer *player, uint64_t request_id) {
    if (!player || !request_id) {
        return 0;
    }

    for (int index = 0; index < player->retired_live_seek_count; index += 1) {
        if (player->retired_live_seek_ids[index] == request_id) {
            int last_index = player->retired_live_seek_count - 1;
            player->retired_live_seek_ids[index] = player->retired_live_seek_ids[last_index];
            player->retired_live_seek_ids[last_index] = 0;
            player->retired_live_seek_count -= 1;
            return 1;
        }
    }

    return 0;
}

static int wmpv_queue_live_seek(WMpvPlayer *player, double seconds) {
    char amount[64];
    snprintf(amount, sizeof(amount), "%.6f", seconds);
    const char *flags = player->async_seek_flags ? player->async_seek_flags : WMPV_LIVE_SEEK_FLAGS;
    const char *command[] = { "seek", amount, flags, NULL };
    uint64_t request_id = wmpv_next_live_seek_request_id(player);
    int status = mpv_command_async(player->handle, request_id, command);
    if (status >= 0) {
        player->live_seek_in_flight = 1;
        player->live_seek_request_id = request_id;
    }
    return status;
}

static void wmpv_drain_events(WMpvPlayer *player) {
    if (!player || !player->handle) {
        return;
    }

    while (1) {
        mpv_event *event = mpv_wait_event(player->handle, 0);
        if (!event || event->event_id == MPV_EVENT_NONE) {
            return;
        }
        if (event->event_id == MPV_EVENT_FILE_LOADED) {
            player->file_loaded = 1;
            player->load_error = 0;
        } else if (event->event_id == MPV_EVENT_END_FILE && event->data) {
            const mpv_event_end_file *end = event->data;
            if (end->reason == MPV_END_FILE_REASON_ERROR) {
                player->load_error = end->error < 0 ? end->error : MPV_ERROR_GENERIC;
            }
        }
        if (event->event_id == MPV_EVENT_COMMAND_REPLY &&
            wmpv_is_live_seek_request_id(event->reply_userdata)) {
            if (event->reply_userdata == player->live_seek_request_id) {
                player->live_seek_in_flight = 0;
                player->live_seek_request_id = 0;
            } else {
                wmpv_forget_retired_live_seek_id(player, event->reply_userdata);
            }
        }
    }
}

static void wmpv_abort_current_live_seek_without_waiting(WMpvPlayer *player) {
    if (!player || !player->handle || !player->live_seek_in_flight) {
        return;
    }

    uint64_t request_id = player->live_seek_request_id;
    if (request_id) {
        mpv_abort_async_command(player->handle, request_id);
        wmpv_retire_live_seek_id(player, request_id);
    }
    player->live_seek_in_flight = 0;
    player->live_seek_request_id = 0;
}

static int wmpv_flush_pending_live_seek(WMpvPlayer *player) {
    if (!player || !player->handle || !player->has_pending_live_seek) {
        return 0;
    }

    if (player->live_seek_in_flight) {
        return 0;
    }

    double target = player->pending_live_seek_target;
    player->has_pending_live_seek = 0;
    return wmpv_queue_live_seek(player, target);
}

int wmpv_pump_live_seek(WMpvPlayer *player) {
    wmpv_drain_events(player);
    return wmpv_flush_pending_live_seek(player);
}

int wmpv_has_live_seek_work(WMpvPlayer *player) {
    if (!player || !player->handle) {
        return 0;
    }

    wmpv_drain_events(player);
    return player->live_seek_in_flight || player->has_pending_live_seek;
}

void wmpv_settle_async_commands(WMpvPlayer *player) {
    if (!player || !player->handle) {
        return;
    }

    player->has_pending_live_seek = 0;
    while (player->live_seek_in_flight || player->retired_live_seek_count > 0) {
        mpv_wait_async_requests(player->handle);
        wmpv_drain_events(player);
    }
    wmpv_drain_events(player);
}

void wmpv_abort_live_seek(WMpvPlayer *player) {
    if (!player || !player->handle) {
        return;
    }

    player->has_pending_live_seek = 0;
    if (player->live_seek_in_flight) {
        wmpv_abort_current_live_seek_without_waiting(player);
    }
    while (player->retired_live_seek_count > 0) {
        mpv_wait_async_requests(player->handle);
        wmpv_drain_events(player);
    }
    wmpv_drain_events(player);
}

int wmpv_cancel_live_seek_nowait(WMpvPlayer *player) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }

    player->has_pending_live_seek = 0;
    if (player->live_seek_in_flight) {
        wmpv_abort_current_live_seek_without_waiting(player);
    }
    wmpv_drain_events(player);
    return 0;
}

static void *wmpv_get_proc_address(void *context, const char *name) {
    (void)context;

    CFBundleRef bundle = CFBundleGetBundleWithIdentifier(CFSTR("com.apple.opengl"));
    if (!bundle) {
        return NULL;
    }

    CFStringRef symbol = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingASCII);
    if (!symbol) {
        return NULL;
    }

    void *address = CFBundleGetFunctionPointerForName(bundle, symbol);
    CFRelease(symbol);
    return address;
}

static int wmpv_set_option(WMpvPlayer *player, const char *name, const char *value) {
    return mpv_set_option_string(player->handle, name, value);
}

WMpvPlayer *wmpv_create(void) {
    WMpvPlayer *player = calloc(1, sizeof(WMpvPlayer));
    if (!player) {
        return NULL;
    }

    player->handle = mpv_create();
    if (!player->handle) {
        free(player);
        return NULL;
    }

    player->async_seek_flags = WMPV_LIVE_SEEK_FLAGS;

    wmpv_set_option(player, "terminal", "no");
    wmpv_set_option(player, "msg-level", "all=no");
    wmpv_set_option(player, "config", "no");
    wmpv_set_option(player, "input-default-bindings", "no");
    wmpv_set_option(player, "input-vo-keyboard", "no");
    wmpv_set_option(player, "vo", "libmpv");
    wmpv_set_option(player, "hwdec", "videotoolbox-copy,auto-copy-safe");
    wmpv_set_option(player, "hwdec-software-fallback", "yes");
    wmpv_set_option(player, "gpu-hwdec-interop", "auto");
    wmpv_set_option(player, "vd-lavc-film-grain", "auto");
    wmpv_set_option(player, "hwdec-extra-frames", "64");
    wmpv_set_option(player, "vd-lavc-threads", "0");
    wmpv_set_option(player, "vd-lavc-dr", "yes");
    wmpv_set_option(player, "cache", "yes");
    wmpv_set_option(player, "cache-pause", "no");
    // 15 minutes and 2 GiB ahead plus 1.5 GiB behind: a 3.4 GB 4K file took 2.8 GB of memory in
    // 6 s and 4.3 GB after ten seeks, yet a landing took the same 0.9 s, because decoding sets
    // its pace on a local disk (report 15.12, item 10). A minute ahead and 256 MiB behind.
    wmpv_set_option(player, "cache-secs", "60");
    wmpv_set_option(player, "demuxer-seekable-cache", "yes");
    wmpv_set_option(player, "demuxer-cache-wait", "no");
    wmpv_set_option(player, "demuxer-thread", "yes");
    wmpv_set_option(player, "demuxer-max-back-bytes", "256MiB");
    wmpv_set_option(player, "demuxer-max-bytes", "512MiB");
    wmpv_set_option(player, "demuxer-readahead-secs", "60");
    wmpv_set_option(player, "keep-open", "yes");
    wmpv_set_option(player, "hr-seek", "yes");
    wmpv_set_option(player, "hr-seek-demuxer-offset", "0.05");
    wmpv_set_option(player, "hr-seek-framedrop", "no");
    wmpv_set_option(player, "correct-pts", "yes");
    // vo: at 8x and 16x a 30 fps clip needs 240–480 frames per second; without dropping frames
    // the picture fell behind and 16x played at about 4x.
    wmpv_set_option(player, "framedrop", "vo");
    wmpv_set_option(player, "video-sync", "audio");
    // CoreAudio here refuses a mono channel layout ("unable to set the input channel layout");
    // mpv then fell back to an output with a 2 s buffer, and every speed change froze the picture.
    // Stereo output works for mono and stereo clips alike.
    wmpv_set_option(player, "audio-channels", "stereo");
    wmpv_set_option(player, "interpolation", "no");
    wmpv_set_option(player, "scale", "lanczos");
    wmpv_set_option(player, "cscale", "lanczos");
    wmpv_set_option(player, "brightness", "0");
    wmpv_set_option(player, "contrast", "0");
    wmpv_set_option(player, "gamma", "0");
    wmpv_set_option(player, "saturation", "0");
    wmpv_set_option(player, "gamma-factor", "1");
    wmpv_set_option(player, "icc-profile-auto", "no");
    wmpv_set_option(player, "sdr-adjust-gamma", "no");
    wmpv_set_option(player, "target-colorspace-hint", "no");
    wmpv_set_option(player, "audio-pitch-correction", "yes");
    wmpv_set_option(player, "osd-on-seek", "no");
    wmpv_set_option(player, "screenshot-format", "png");
    wmpv_set_option(player, "screenshot-high-bit-depth", "yes");
    wmpv_set_option(player, "screenshot-tag-colorspace", "yes");
    wmpv_set_option(player, "screenshot-png-compression", "0");
    wmpv_set_option(player, "screenshot-png-filter", "0");
    wmpv_set_option(player, "screenshot-sw", "yes");

    return player;
}

int wmpv_initialize(WMpvPlayer *player) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_initialize(player->handle);
}

int wmpv_create_render_context(WMpvPlayer *player, WMpvRenderUpdateCallback callback, void *callback_context) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    if (player->render_context) {
        return 0;
    }

    mpv_opengl_init_params gl_init = {
        .get_proc_address = wmpv_get_proc_address,
        .get_proc_address_ctx = NULL
    };

    mpv_render_param params[] = {
        { MPV_RENDER_PARAM_API_TYPE, (void *)MPV_RENDER_API_TYPE_OPENGL },
        { MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl_init },
        { MPV_RENDER_PARAM_INVALID, NULL }
    };

    int status = mpv_render_context_create(&player->render_context, player->handle, params);
    if (status < 0) {
        return status;
    }

    mpv_render_context_set_update_callback(player->render_context, callback, callback_context);
    return 0;
}

int wmpv_load_file(WMpvPlayer *player, const char *path) {
    if (!player || !player->handle || !path) {
        return MPV_ERROR_UNINITIALIZED;
    }

    player->file_loaded = 0;
    player->load_error = 0;
    const char *command[] = { "loadfile", path, "replace", NULL };
    return mpv_command(player->handle, command);
}

int wmpv_load_state(WMpvPlayer *player) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    // loadfile only queues the file: whether it opened comes later, as an event.
    wmpv_drain_events(player);
    if (player->load_error < 0) {
        return player->load_error;
    }
    return player->file_loaded ? 1 : 0;
}

int wmpv_screenshot_to_file(WMpvPlayer *player, const char *path) {
    if (!player || !player->handle || !path) {
        return MPV_ERROR_UNINITIALIZED;
    }

    const char *command[] = { "screenshot-to-file", path, "video", NULL };
    return mpv_command(player->handle, command);
}

static void wmpv_render_frame(WMpvPlayer *player, uint32_t framebuffer, int32_t width, int32_t height) {
    if (!player || !player->render_context || width <= 0 || height <= 0) {
        return;
    }

    // Required after seek/pause: without update(), render often redraws the previous frame.
    mpv_render_context_update(player->render_context);

    mpv_opengl_fbo fbo = {
        .fbo = (int)framebuffer,
        .w = width,
        .h = height,
        .internal_format = 0
    };
    int flip_y = 1;

    mpv_render_param params[] = {
        { MPV_RENDER_PARAM_OPENGL_FBO, &fbo },
        { MPV_RENDER_PARAM_FLIP_Y, &flip_y },
        { MPV_RENDER_PARAM_INVALID, NULL }
    };

    mpv_render_context_render(player->render_context, params);
}

void wmpv_render(WMpvPlayer *player, int32_t width, int32_t height) {
    wmpv_render_frame(player, 0, width, height);
}

void wmpv_render_to_fbo(WMpvPlayer *player, uint32_t framebuffer, int32_t width, int32_t height) {
    wmpv_render_frame(player, framebuffer, width, height);
}

uint64_t wmpv_render_update(WMpvPlayer *player) {
    if (!player || !player->render_context) {
        return 0;
    }
    wmpv_drain_events(player);
    return mpv_render_context_update(player->render_context);
}

int wmpv_is_seeking(WMpvPlayer *player) {
    if (!player || !player->handle) {
        return 0;
    }
    int seeking = 0;
    if (mpv_get_property(player->handle, "seeking", MPV_FORMAT_FLAG, &seeking) < 0) {
        return 0;
    }
    return seeking ? 1 : 0;
}

int wmpv_wait_render_frame(WMpvPlayer *player, int timeout_ms) {
    if (!player || !player->handle) {
        return 0;
    }

    const int step_us = 2000;
    int waited_us = 0;
    int limit_us = timeout_ms > 0 ? timeout_ms * 1000 : 2000000;
    int saw_seek_start = 0;

    while (waited_us <= limit_us) {
        wmpv_drain_events(player);

        int seeking = wmpv_is_seeking(player);
        if (seeking) {
            saw_seek_start = 1;
        }

        if (player->render_context) {
            uint64_t flags = mpv_render_context_update(player->render_context);
            if ((flags & MPV_RENDER_UPDATE_FRAME) && (!seeking || waited_us > 50000)) {
                return 1;
            }
        }

        // Prefer "seeking" settled: true start then false means demux/decode finished.
        if (saw_seek_start && !seeking) {
            if (player->render_context) {
                (void)mpv_render_context_update(player->render_context);
            }
            return 1;
        }

        // Some builds never raise seeking=true for trivial keyframe hits; accept time-pos move.
        if (!saw_seek_start && waited_us > 30000 && !seeking) {
            if (player->render_context) {
                uint64_t flags = mpv_render_context_update(player->render_context);
                if (flags & MPV_RENDER_UPDATE_FRAME) {
                    return 1;
                }
            }
            if (waited_us > 80000) {
                return 1;
            }
        }

        usleep((useconds_t)step_us);
        waited_us += step_us;
    }
    return 0;
}

int wmpv_frame_step(WMpvPlayer *player, int forward) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    int paused = 1;
    mpv_set_property(player->handle, "pause", MPV_FORMAT_FLAG, &paused);
    const char *command[] = { forward ? "frame-step" : "frame-back-step", NULL };
    int status = mpv_command(player->handle, command);
    wmpv_drain_events(player);
    (void)wmpv_wait_render_frame(player, 1500);
    return status;
}

int wmpv_seek_scrub_start(WMpvPlayer *player, double seconds, int exact) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }

    int paused = 1;
    mpv_set_property(player->handle, "pause", MPV_FORMAT_FLAG, &paused);

    // Cancel any async queue so a single sync scrub is authoritative.
    player->has_pending_live_seek = 0;
    if (player->live_seek_in_flight) {
        wmpv_abort_current_live_seek_without_waiting(player);
        wmpv_drain_events(player);
    }

    char amount[64];
    snprintf(amount, sizeof(amount), "%.6f", seconds);
    const char *flags = exact ? WMPV_SCRUB_SEEK_FLAGS : WMPV_LIVE_SEEK_FLAGS;
    const char *command[] = { "seek", amount, flags, NULL };
    int status = mpv_command(player->handle, command);
    wmpv_drain_events(player);
    return status;
}

int wmpv_seek_scrub_sync(WMpvPlayer *player, double seconds, int exact, int timeout_ms) {
    int status = wmpv_seek_scrub_start(player, seconds, exact);
    if (status < 0) {
        return status;
    }

    // AV1 4K exact can take multiple seconds — never use a 300ms timeout here.
    int wait_ms = timeout_ms > 0 ? timeout_ms : (exact ? 8000 : 2500);
    (void)wmpv_wait_render_frame(player, wait_ms);
    return status;
}

int wmpv_poll_seek_landed(WMpvPlayer *player, int elapsed_ms, int *saw_seek_start) {
    if (!player || !player->handle) {
        return 1;
    }

    // One step of wmpv_wait_render_frame, for callers that wait on a timer and keep the
    // window responsive instead of blocking the thread that draws it.
    wmpv_drain_events(player);
    int seeking = wmpv_is_seeking(player);
    if (seeking && saw_seek_start) {
        *saw_seek_start = 1;
    }
    int saw = saw_seek_start ? *saw_seek_start : 0;

    if (player->render_context) {
        uint64_t flags = mpv_render_context_update(player->render_context);
        if ((flags & MPV_RENDER_UPDATE_FRAME) && (!seeking || elapsed_ms > 50)) {
            return 1;
        }
    }
    if (saw && !seeking) {
        return 1;
    }
    if (!saw && elapsed_ms > 80 && !seeking) {
        return 1;
    }
    return 0;
}

void wmpv_report_swap(WMpvPlayer *player) {
    if (player && player->render_context) {
        mpv_render_context_report_swap(player->render_context);
    }
    wmpv_pump_live_seek(player);
}

void wmpv_destroy(WMpvPlayer *player) {
    if (!player) {
        return;
    }

    if (player->render_context) {
        mpv_render_context_free(player->render_context);
    }
    if (player->handle) {
        wmpv_settle_async_commands(player);
        mpv_terminate_destroy(player->handle);
    }

    free(player);
}

int wmpv_set_pause(WMpvPlayer *player, int paused) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    int flag = paused ? 1 : 0;
    return mpv_set_property(player->handle, "pause", MPV_FORMAT_FLAG, &flag);
}

int wmpv_get_pause(WMpvPlayer *player, int *paused) {
    if (!player || !player->handle || !paused) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_get_property(player->handle, "pause", MPV_FORMAT_FLAG, paused);
}

int wmpv_seek_relative(WMpvPlayer *player, double seconds) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }

    char amount[64];
    snprintf(amount, sizeof(amount), "%.6f", seconds);
    // exact: ±10 s must move by 10 s. Keyframe seeks moved by 10.1–13.8 s on 4 s keyframe
    // spacing and up to 21.7 s on 13 s spacing. No wait for the frame here: an exact seek on
    // AV1 4K can take a second, and the render callback draws the frame when it is ready —
    // the window stays responsive meanwhile.
    const char *command[] = { "seek", amount, "relative+exact", NULL };
    int status = mpv_command(player->handle, command);
    wmpv_drain_events(player);
    return status;
}

const char *wmpv_live_seek_flags(void) {
    return WMPV_LIVE_SEEK_FLAGS;
}

int wmpv_seek_absolute(WMpvPlayer *player, double seconds) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }

    wmpv_abort_live_seek(player);

    char amount[64];
    snprintf(amount, sizeof(amount), "%.6f", seconds);
    const char *command[] = { "seek", amount, "absolute+exact", NULL };
    return mpv_command(player->handle, command);
}

int wmpv_seek_absolute_live(WMpvPlayer *player, double seconds) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }

    player->async_seek_flags = WMPV_LIVE_SEEK_FLAGS;
    player->pending_live_seek_target = seconds;
    player->has_pending_live_seek = 1;
    wmpv_drain_events(player);

    return wmpv_flush_pending_live_seek(player);
}

int wmpv_begin_scrub_mode(WMpvPlayer *player) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    // AV1/4K exact (hr-seek) can take 0.2–1s+ per sample; keyframe scrub stays interactive.
    mpv_set_property_string(player->handle, "hr-seek", "no");
    mpv_set_property_string(player->handle, "hr-seek-framedrop", "yes");
    return 0;
}

int wmpv_end_scrub_mode(WMpvPlayer *player) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    mpv_set_property_string(player->handle, "hr-seek", "yes");
    mpv_set_property_string(player->handle, "hr-seek-framedrop", "no");
    return 0;
}

int wmpv_seek_absolute_scrub(WMpvPlayer *player, double seconds, int exact) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }

    // CRITICAL: do NOT abort in-flight seeks. On AV1 4K an exact seek is often 200–1000ms;
    // aborting on every mouse sample means the picture never lands until mouse-up.
    // Latest-wins: keep one pending target and dispatch when the current seek finishes.
    player->async_seek_flags = exact ? WMPV_SCRUB_SEEK_FLAGS : WMPV_LIVE_SEEK_FLAGS;
    player->pending_live_seek_target = seconds;
    player->has_pending_live_seek = 1;
    wmpv_drain_events(player);
    return wmpv_flush_pending_live_seek(player);
}

int wmpv_finish_live_seek(WMpvPlayer *player, double seconds) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }

    player->pending_live_seek_target = seconds;
    player->has_pending_live_seek = 1;

    if (player->live_seek_in_flight) {
        wmpv_abort_current_live_seek_without_waiting(player);
    }

    int status = 0;
    while (player->has_pending_live_seek || player->live_seek_in_flight || player->retired_live_seek_count > 0) {
        wmpv_drain_events(player);
        if (player->has_pending_live_seek && !player->live_seek_in_flight) {
            status = wmpv_flush_pending_live_seek(player);
            if (status < 0) {
                return status;
            }
        }
        if (player->live_seek_in_flight || player->retired_live_seek_count > 0) {
            mpv_wait_async_requests(player->handle);
        }
    }

    wmpv_drain_events(player);
    return status;
}

int wmpv_set_time(WMpvPlayer *player, double seconds) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_set_property(player->handle, "time-pos", MPV_FORMAT_DOUBLE, &seconds);
}

int wmpv_get_time(WMpvPlayer *player, double *seconds) {
    if (!player || !player->handle || !seconds) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_get_property(player->handle, "time-pos", MPV_FORMAT_DOUBLE, seconds);
}

int wmpv_get_duration(WMpvPlayer *player, double *seconds) {
    if (!player || !player->handle || !seconds) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_get_property(player->handle, "duration", MPV_FORMAT_DOUBLE, seconds);
}

int wmpv_get_property_text(WMpvPlayer *player, const char *name, char *buffer, int32_t buffer_size) {
    if (!player || !player->handle || !name || !buffer || buffer_size <= 0) {
        return MPV_ERROR_UNINITIALIZED;
    }

    char *value = mpv_get_property_string(player->handle, name);
    if (!value) {
        buffer[0] = '\0';
        return MPV_ERROR_PROPERTY_UNAVAILABLE;
    }

    snprintf(buffer, (size_t)buffer_size, "%s", value);
    mpv_free(value);
    return 0;
}

int wmpv_set_property_text(WMpvPlayer *player, const char *name, const char *value) {
    if (!player || !player->handle || !name || !value) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_set_property_string(player->handle, name, value);
}

int wmpv_set_speed(WMpvPlayer *player, double speed) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_set_property(player->handle, "speed", MPV_FORMAT_DOUBLE, &speed);
}

int wmpv_get_speed(WMpvPlayer *player, double *speed) {
    if (!player || !player->handle || !speed) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_get_property(player->handle, "speed", MPV_FORMAT_DOUBLE, speed);
}

int wmpv_set_play_direction(WMpvPlayer *player, int backward) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }

    return mpv_set_property_string(player->handle, "play-direction", backward ? "backward" : "forward");
}

int wmpv_set_volume(WMpvPlayer *player, double volume) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_set_property(player->handle, "volume", MPV_FORMAT_DOUBLE, &volume);
}

int wmpv_get_volume(WMpvPlayer *player, double *volume) {
    if (!player || !player->handle || !volume) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_get_property(player->handle, "volume", MPV_FORMAT_DOUBLE, volume);
}

int wmpv_set_mute(WMpvPlayer *player, int muted) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    int flag = muted ? 1 : 0;
    return mpv_set_property(player->handle, "mute", MPV_FORMAT_FLAG, &flag);
}

int wmpv_get_mute(WMpvPlayer *player, int *muted) {
    if (!player || !player->handle || !muted) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_get_property(player->handle, "mute", MPV_FORMAT_FLAG, muted);
}

int wmpv_set_video_zoom(WMpvPlayer *player, double zoom) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_set_property(player->handle, "video-zoom", MPV_FORMAT_DOUBLE, &zoom);
}

int wmpv_set_video_pan(WMpvPlayer *player, double x, double y) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }

    int status = mpv_set_property(player->handle, "video-pan-x", MPV_FORMAT_DOUBLE, &x);
    if (status < 0) {
        return status;
    }

    return mpv_set_property(player->handle, "video-pan-y", MPV_FORMAT_DOUBLE, &y);
}

int wmpv_set_video_rotate(WMpvPlayer *player, int64_t degrees) {
    if (!player || !player->handle) {
        return MPV_ERROR_UNINITIALIZED;
    }
    return mpv_set_property(player->handle, "video-rotate", MPV_FORMAT_INT64, &degrees);
}

const char *wmpv_error_string(int status) {
    return mpv_error_string(status);
}
