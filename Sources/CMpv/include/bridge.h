#ifndef MANPING_MPV_BRIDGE_H
#define MANPING_MPV_BRIDGE_H
#include <stdint.h>
#include <stddef.h>
#include <dispatch/dispatch.h>
typedef struct bili_mpv bili_mpv;
// Commands/events belong to one serial worker. Render is serialized by the layer lock and uses one current CGL context.
bili_mpv *bili_mpv_create(const char *library_path, int isolated, char *error, size_t capacity);
// Read-back proof captured at initialization: bit 0 ytdl=no, bit 1 load-scripts=no,
// bit 2 cookies=no. Zero for ordinary engines; isolated creation fails unless all are set.
int bili_mpv_isolation_mask(bili_mpv *engine);
// Atomic intent publication may run on the main actor; it makes no mpv calls.
void bili_mpv_pause_intent(bili_mpv *engine, int paused);
// Serial-worker diagnostics: only isolated engines can hold a load before file options.
int bili_mpv_hold_next_load(bili_mpv *engine);
int bili_mpv_load_held(bili_mpv *engine);
int bili_mpv_loaded_files(bili_mpv *engine);
// Serial worker only. A cancelled or unidentified load may allow polling again
// without proving that the engine is safe to park without an event consumer.
int bili_mpv_load_inflight(bili_mpv *engine);
// Serial worker only. A matched on_load permits fresh VO presentations. Only
// PLAYBACK_RESTART after the matching FILE_LOADED permits idle redraws.
enum bili_mpv_video_stage { BILI_VIDEO_IDLE, BILI_VIDEO_OPENING, BILI_VIDEO_PRESENTING, BILI_VIDEO_READY };
enum bili_mpv_video_stage bili_mpv_video_stage_get(bili_mpv *engine);
// Serial worker, paused captures only. Legacy libraries lack the private
// property but may still report an in-progress seek via public "seeking".
enum bili_mpv_capture_state { BILI_CAPTURE_LEGACY, BILI_CAPTURE_BUSY, BILI_CAPTURE_READY };
enum bili_mpv_capture_state bili_mpv_capture_state_get(bili_mpv *engine);
// Serial UI poll only. -1 skips a transient unpause during a requested step.
int bili_mpv_poll_pause(bili_mpv *engine);
int bili_mpv_can_pool(bili_mpv *engine);
// Main actor only, with a stable renderer. Retire before draining the old
// client worker. Checkout only after that drain, before starting the next one.
// Optional VO control signals, no GL or public mpv client/render calls.
void bili_mpv_retire(bili_mpv *engine);
void bili_mpv_checkout(bili_mpv *engine);
void bili_mpv_release_load(bili_mpv *engine);
int bili_mpv_render_create(bili_mpv *engine);
// Optional DATA_ADD source, retained on success until synchronous callback removal.
// The caller installs the handler and activates the source. Wakes start disabled.
int bili_mpv_render_create_with_wakeup(bili_mpv *engine, dispatch_source_t wakeup);
void bili_mpv_render_enable_wakeup(bili_mpv *engine, int enabled);
int bili_mpv_render_pending(bili_mpv *engine);
// Revalidate a paused wake immediately before presentation, even if a previous
// check consumed dirty and the VO timed out (NEXT_FRAME_INFO is then empty).
int bili_mpv_render_requested(bili_mpv *engine);
// NEXT_FRAME_INFO flags; call with the same current context and render serialization.
uint64_t bili_mpv_render_frame_flags(bili_mpv *engine);
int bili_mpv_render(bili_mpv *engine, int floating);
// Optional v1 extension. 1 consumes one moving frame and owns one swap, without
// drawing. On 0 (including old libraries) recheck via render_offscreen_checked.
// A negative result is an error and owns no swap. paced requires a refresh slot.
int bili_mpv_consume_hidden(bili_mpv *engine, int paced);
// One queued frame, no target-time wait or screen counters. With NULL pixels,
// reuse the small target (floating must match the layer for its lifetime).
// Otherwise use a one-shot target and the same pixel layout as bili_mpv_capture.
// Returns <0 on render failure, 0 if idle, 1 if rendered, 2 if also read back.
// Only positive results own a swap, including a draw whose readback failed.
int bili_mpv_render_offscreen(bili_mpv *engine, int floating, int width, int height, void *pixels);
// Same result contract. Report BLOCK_VSYNC from the last PRESENT check, including
// after target allocation. Without a refresh slot, leave a blocking frame queued
// (return 0, *blocked = 1) and retry the same capture on a later slot.
// BILI_PAUSED_STARTUP permits only a fresh, synced first image while paused.
// BILI_STARTUP_REDRAW permits only PRESENT | REDRAW, never a new presentation.
enum { BILI_PAUSED_STARTUP = -1, BILI_STARTUP_REDRAW = -2 };
int bili_mpv_render_offscreen_checked(bili_mpv *engine, int floating, int width, int height,
                                     void *pixels, int have_slot, int *blocked);
// Renders the current frame into an offscreen framebuffer of width x height and reads it back
// top row first into `pixels`: RGBA8 (width * height * 4 bytes), or with `floating` RGBA16F read
// as 32-bit floats (width * height * 16 bytes) for EDR output. Needs the render context current.
// current_frame copies CA's current draw target without consuming a queued mpv frame; only
// call that variant inside draw, before CA releases the target. Native readback requires
// pause, ownership of a real non-display-synced frame's swap, or an idle non-paced CA draw
// with no queued frame or outstanding swap. In the idle case immediately render to CA even
// if capture fails: a frame can arrive after the internal PRESENT check. Report only the
// real screen swap and discard pixels if the screen render fails. A negative capture
// result (failed render, blit or readback) also requires discarding the pixels.
int bili_mpv_capture(bili_mpv *engine, int width, int height, int floating, int current_frame, void *pixels);
// 1 = pixels, 0 = busy (discard storage and retry after presentation), <0 = failure.
// A finite expected_pts is a short-lived pause hint. Pass NaN otherwise.
int bili_mpv_capture_checked(bili_mpv *engine, int width, int height, int floating,
                             int current_frame, double expected_pts, void *pixels);
void bili_mpv_render_stats(bili_mpv *engine, char *buffer, size_t capacity);
void bili_mpv_render_destroy(bili_mpv *engine);
void bili_mpv_destroy(bili_mpv *engine);
int bili_mpv_load(bili_mpv *engine, const char *video, const char *audio, double start, int paused);
int bili_mpv_command(bili_mpv *engine, const char *const *args);
int bili_mpv_set(bili_mpv *engine, const char *name, const char *value);
int bili_mpv_number_checked(bili_mpv *engine, const char *name, double *value);
uint64_t bili_process_resident_bytes(void);
double bili_mpv_number(bili_mpv *engine, const char *name);
int bili_mpv_flag(bili_mpv *engine, const char *name);
// Copy and free strings in the same library that allocated them.
int bili_mpv_string(bili_mpv *engine, const char *name, char *buffer, size_t capacity);
void bili_mpv_log_level(bili_mpv *engine, const char *level);
void bili_mpv_report_swap(bili_mpv *engine);
int bili_mpv_passes(bili_mpv *engine, char *buffer, size_t capacity);
int bili_mpv_event(bili_mpv *engine, char *buffer, size_t capacity);
void bili_md5(const void *bytes, unsigned long length, unsigned char output[16]);
#endif
