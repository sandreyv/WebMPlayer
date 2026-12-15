#pragma once

#include <stdint.h>

typedef struct WMpvPlayer WMpvPlayer;
typedef void (*WMpvRenderUpdateCallback)(void *context);

WMpvPlayer *wmpv_create(void);
int wmpv_initialize(WMpvPlayer *player);
int wmpv_create_render_context(WMpvPlayer *player, WMpvRenderUpdateCallback callback, void *callback_context);
int wmpv_load_file(WMpvPlayer *player, const char *path);
/// 0 while the file is opening, 1 once it opened, an mpv error code (< 0) if it did not open.
int wmpv_load_state(WMpvPlayer *player);
int wmpv_screenshot_to_file(WMpvPlayer *player, const char *path);
void wmpv_render(WMpvPlayer *player, int32_t width, int32_t height);
void wmpv_render_to_fbo(WMpvPlayer *player, uint32_t framebuffer, int32_t width, int32_t height);
void wmpv_report_swap(WMpvPlayer *player);
/// Pull new video into the render context after seek/pause. Returns mpv update flags.
uint64_t wmpv_render_update(WMpvPlayer *player);
/// Block until a new frame is ready or timeout_ms elapses. Returns 1 if frame available.
int wmpv_wait_render_frame(WMpvPlayer *player, int timeout_ms);
/// Synchronous scrub seek and wait until mpv reports seeking=false (or timeout).
/// exact=0 → absolute+keyframes, exact=1 → absolute+exact.
int wmpv_seek_scrub_sync(WMpvPlayer *player, double seconds, int exact, int timeout_ms);
/// Same seek as wmpv_seek_scrub_sync without the wait: poll wmpv_poll_seek_landed from a timer.
int wmpv_seek_scrub_start(WMpvPlayer *player, double seconds, int exact);
/// Non-blocking: 1 once the seek started by wmpv_seek_scrub_start has a frame, 0 to poll again.
/// `elapsed_ms` — time since the seek started; `saw_seek_start` starts at 0 and is kept between polls.
int wmpv_poll_seek_landed(WMpvPlayer *player, int elapsed_ms, int *saw_seek_start);
/// Step one video frame forward (1) or backward (0) while paused. Faster for fine scrub.
int wmpv_frame_step(WMpvPlayer *player, int forward);
/// 1 while a seek is in progress.
int wmpv_is_seeking(WMpvPlayer *player);
void wmpv_destroy(WMpvPlayer *player);

int wmpv_set_pause(WMpvPlayer *player, int paused);
int wmpv_get_pause(WMpvPlayer *player, int *paused);
int wmpv_seek_relative(WMpvPlayer *player, double seconds);
const char *wmpv_live_seek_flags(void);
int wmpv_seek_absolute_live(WMpvPlayer *player, double seconds);
/// Scrub seek, latest-wins without aborting in-flight work.
/// exact=0 → absolute+keyframes (responsive drag), exact=1 → absolute+exact (fine land).
int wmpv_seek_absolute_scrub(WMpvPlayer *player, double seconds, int exact);
/// Enter/leave drag-scrub profile (faster keyframe seeks on heavy codecs like AV1 4K).
int wmpv_begin_scrub_mode(WMpvPlayer *player);
int wmpv_end_scrub_mode(WMpvPlayer *player);
int wmpv_finish_live_seek(WMpvPlayer *player, double seconds);
int wmpv_seek_absolute(WMpvPlayer *player, double seconds);
int wmpv_pump_live_seek(WMpvPlayer *player);
int wmpv_has_live_seek_work(WMpvPlayer *player);
void wmpv_settle_async_commands(WMpvPlayer *player);
void wmpv_abort_live_seek(WMpvPlayer *player);
int wmpv_cancel_live_seek_nowait(WMpvPlayer *player);
int wmpv_set_time(WMpvPlayer *player, double seconds);
int wmpv_get_time(WMpvPlayer *player, double *seconds);
int wmpv_get_duration(WMpvPlayer *player, double *seconds);
int wmpv_get_property_text(WMpvPlayer *player, const char *name, char *buffer, int32_t buffer_size);
int wmpv_set_property_text(WMpvPlayer *player, const char *name, const char *value);
int wmpv_set_speed(WMpvPlayer *player, double speed);
int wmpv_get_speed(WMpvPlayer *player, double *speed);
int wmpv_set_play_direction(WMpvPlayer *player, int backward);
int wmpv_set_volume(WMpvPlayer *player, double volume);
int wmpv_get_volume(WMpvPlayer *player, double *volume);
int wmpv_set_mute(WMpvPlayer *player, int muted);
int wmpv_get_mute(WMpvPlayer *player, int *muted);
int wmpv_set_video_zoom(WMpvPlayer *player, double zoom);
int wmpv_set_video_pan(WMpvPlayer *player, double x, double y);
int wmpv_set_video_rotate(WMpvPlayer *player, int64_t degrees);

const char *wmpv_error_string(int status);
