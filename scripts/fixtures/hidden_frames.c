// Local CGL regression fixture. Inspect only the bridge's own offscreen target.
#include "bridge.c"
#include <OpenGL/OpenGL.h>
#include <time.h>
#include <unistd.h>

#define CHECK(test) do { if (!(test)) { printf("failed_line %d\n", __LINE__); exit(1); } } while (0)

static double now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9;
}

static void events(bili_mpv *e) {
    char message[256];
    while (bili_mpv_event(e, message, sizeof message) > 0) {}
}

static void color(const char *label, const unsigned char *rgb, int green) {
    printf("%s %u %u %u\n", label, rgb[0], rgb[1], rgb[2]);
    CHECK(green ? rgb[1] > rgb[2] + 45 : rgb[2] > rgb[1] + 45);
}

static void sample(bili_mpv *e, const char *label, int green) {
    unsigned char rgb[4] = {0};
    GLint width, height;
    glBindRenderbuffer(GL_RENDERBUFFER, e->offscreen.color);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &width);
    glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &height);
    glBindRenderbuffer(GL_RENDERBUFFER, 0);
    CHECK(width == 160 && height == 90);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, e->offscreen.fbo);
    glReadBuffer(GL_COLOR_ATTACHMENT0);
    glReadPixels(80, 45, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, rgb);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, 0);
    CHECK(glGetError() == GL_NO_ERROR);
    color(label, rgb, green);
}

static void hidden(bili_mpv *e, int smooth) {
    double next = now(), deadline = next + 6;
    GLuint target = 0;
    int paced = 0, skips = 0;
    for (int n = 1; n <= 154;) {
        CHECK(now() < deadline);
        events(e);
        bili_mpv_render_pending(e);
        uint64_t flags = bili_mpv_render_frame_flags(e);
        if (!(flags & MPV_RENDER_FRAME_INFO_PRESENT)) {
            usleep(200);
            continue;
        }
        int block = !!(flags & MPV_RENDER_FRAME_INFO_BLOCK_VSYNC);
        if (n > 30 && n <= 150) {
            CHECK(block == smooth);
            CHECK(bili_mpv_consume_hidden(e, !smooth) == 0);
            CHECK(bili_mpv_render_frame_flags(e) == flags);
            CHECK(bili_mpv_consume_hidden(e, smooth) == 1);
            CHECK(!bili_mpv_render_frame_flags(e));
            skips++;
            if (n == 150) sample(e, "retained_rgb", 0);
        } else {
            CHECK(bili_mpv_render_offscreen(e, 0, 0, 0, NULL) == 1);
            if (n == 1) target = e->offscreen.fbo;
            if (n == 30) sample(e, "frame30_rgb", 0);
            if (n >= 151) {
                char label[24];
                snprintf(label, sizeof label, "frame%d_rgb", n);
                sample(e, label, 1);
            }
        }
        CHECK(target && e->offscreen.fbo == target);
        if (block) {
            paced++;
            next = fmax(next, now()) + 1.0 / 120;
            double delay = next - now();
            if (delay > 0) usleep((unsigned)(delay * 1e6));
        }
        bili_mpv_report_swap(e);
        n++;
    }
    printf("skips %d\npaced %d\n", skips, paced);
    CHECK(skips == 120 && (smooth ? paced > 140 : paced == 0));
}

static void paused_seek(bili_mpv *e) {
    unsigned char pixels[160 * 90 * 4];
    unsigned char *center = pixels + (45 * 160 + 80) * 4;
    double deadline = now() + 3, settled = 0;
    while (!settled || now() < settled) {
        CHECK(now() < deadline);
        events(e);
        bili_mpv_render_pending(e);
        if (bili_mpv_render_frame_flags(e)) {
            CHECK(bili_mpv_render_offscreen(e, 0, 0, 0, NULL) == 1);
            bili_mpv_report_swap(e);
            settled = 0;
        }
        if (!settled && e->offscreen.fbo && bili_mpv_flag(e, "pause") &&
            bili_mpv_video_stage_get(e) == BILI_VIDEO_READY) settled = now() + 0.22;
        usleep(2500);
    }
    CHECK(bili_mpv_capture_checked(e, 160, 90, 0, 0, 0, pixels) == 1);
    color("initial_rgb", center, 0);
    CHECK(!bili_mpv_render_frame_flags(e));
    CHECK(!bili_mpv_command(e, (const char *[]){"seek", "1.0", "absolute+exact", NULL}));

    // Observe the handoff without servicing the render callback during the stall.
    double start = now();
    int queued = 0;
    while (now() - start < 0.6) {
        events(e);
        if (bili_mpv_render_frame_flags(e) & MPV_RENDER_FRAME_INFO_PRESENT) queued = 1;
        usleep(2500);
    }
    int expired = queued && !bili_mpv_render_frame_flags(e);
    printf("injected_ms %.0f\nqueued %d\nexpired %d\n", (now() - start) * 1000, queued, expired);
    CHECK(expired);
    int swaps = 0, reads = 0, captured = 0;
    deadline = now() + 2;
    while (now() < deadline) {
        events(e);
        int pending = bili_mpv_render_pending(e), drew = 1;
        if (bili_mpv_render_frame_flags(e)) {
            CHECK(bili_mpv_render_offscreen(e, 0, 0, 0, NULL) == 1);
        } else if (pending && bili_mpv_render_requested(e)) {
            // An expired frame can leave only a redraw notification.
            glBindFramebuffer(GL_FRAMEBUFFER, e->offscreen.fbo);
            glViewport(0, 0, 160, 90);
            CHECK(bili_mpv_render(e, 0) == 1);
            glBindFramebuffer(GL_FRAMEBUFFER, 0);
            puts("pending_only 1");
        } else {
            drew = 0;
            usleep(10000);
        }
        if (drew) {
            bili_mpv_report_swap(e);
            swaps++;
            sample(e, "present_rgb", 1);
        }
        if (bili_mpv_flag(e, "pause") && fabs(bili_mpv_number(e, "time-pos") - 1) < .001) {
            reads++;
            captured = bili_mpv_capture_checked(e, 160, 90, 0, 0, 1, pixels);
            CHECK(captured >= 0);
            if (captured) break;
        }
    }
    printf("post_swaps %d\nreads %d\ncaptured %d\n", swaps, reads, captured);
    CHECK(swaps && captured == 1);
    color("current_rgb", center, 1);
}

static void await_frame(bili_mpv *e) {
    double deadline = now() + 2;
    for (;;) {
        CHECK(now() < deadline);
        events(e);
        bili_mpv_render_pending(e);
        uint64_t flags = bili_mpv_render_frame_flags(e);
        if (flags & MPV_RENDER_FRAME_INFO_PRESENT) {
            if (!(flags & MPV_RENDER_FRAME_INFO_REDRAW)) return;
            CHECK(bili_mpv_render_offscreen(e, 0, 0, 0, NULL) == 1);
            bili_mpv_report_swap(e);
        }
        usleep(200);
    }
}

// Alternate both flip_page waits. No callbacks consume video during shutdown.
// Keep the actual swap, if any, until after the synchronous pool work finishes.
static void retire_and_reuse(bili_mpv *e, const char *path) {
    CHECK(e->retire);
    double checkout = 0;
    for (int i = 0; i < 5; ++i) {
        int held = i % 2, paused = i == 4;
        await_frame(e);
        if (checkout) {
            printf("reload_%d_us %.0f\n", i, (now() - checkout) * 1e6);
            CHECK(now() - checkout < .15);
        }
        CHECK(bili_mpv_render_offscreen(e, 0, 0, 0, NULL) == 1);
        char label[24];
        snprintf(label, sizeof label, "first_%d_rgb", i);
        sample(e, label, held);
        bili_mpv_report_swap(e);
        if (paused) {
            CHECK(bili_mpv_flag(e, "pause"));
            bili_mpv_retire(e);
            break;
        }
        await_frame(e);
        if (held) CHECK(bili_mpv_render_offscreen(e, 0, 0, 0, NULL) == 1);
        usleep(5000);
        CHECK(!!bili_mpv_render_frame_flags(e) == !held);
        CHECK(bili_mpv_can_pool(e));
        uint64_t stale = e->retirement;
        double start = now();
        bili_mpv_retire(e);
        if (stale) e->retire(e->render, stale); // delayed old on_load
        if (i == 2) usleep(40000); // allow new offers on the retired VO
        CHECK(!bili_mpv_render_frame_flags(e) && !bili_mpv_render_requested(e));
        CHECK(!bili_mpv_consume_hidden(e, 0) && !bili_mpv_consume_hidden(e, 1));
        CHECK(!bili_mpv_command(e, (const char *[]){"stop", NULL}));
        CHECK(!bili_mpv_set(e, "pause", "no"));
        CHECK(!bili_mpv_set(e, "speed", "1"));
        CHECK(!bili_mpv_set(e, "glsl-shaders", ""));
        CHECK(!bili_mpv_set(e, "sid", "auto"));
        if (i >= 2) {
            // For the last two cycles also require the actual VO teardown
            // before returning a held swap. mpv 0.41 posts IDLE after uninit.
            char message[256];
            while (bili_mpv_event(e, message, sizeof message) != MPV_EVENT_IDLE) {
                CHECK(now() - start < .15);
                usleep(200);
            }
        }
        printf("%s_%s_us %.0f\n", i >= 2 ? "drain" : "retire",
              held ? "swap" : "queued", (now() - start) * 1e6);
        CHECK(now() - start < .15);
        if (held) bili_mpv_report_swap(e);
        checkout = now();
        bili_mpv_checkout(e);
        CHECK(!bili_mpv_render_frame_flags(e) && !bili_mpv_render_requested(e));
        bili_mpv_pause_intent(e, i == 3);
        CHECK(!bili_mpv_load(e, path, NULL, held ? 0 : 1, i == 3));
    }
    CHECK(bili_mpv_loaded_files(e) == 5);
    puts("reloaded 4");
}

int main(int argc, char **argv) {
    setbuf(stdout, NULL);
    CHECK(argc == 5);
    int smooth = !strcmp(argv[3], "smooth"), paused = !strcmp(argv[4], "seek");
    CHECK(smooth || !strcmp(argv[3], "normal"));
    int retire = !strcmp(argv[4], "retire");
    CHECK(paused || retire || !strcmp(argv[4], "hidden"));
    CGLPixelFormatAttribute attrs[] = {kCGLPFAOpenGLProfile,
        (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core, kCGLPFAAllowOfflineRenderers, 0};
    CGLPixelFormatObj format = NULL;
    CGLContextObj context = NULL;
    GLint count = 0;
    CHECK(!CGLChoosePixelFormat(attrs, &format, &count) && format);
    CHECK(!CGLCreateContext(format, NULL, &context));
    CGLDestroyPixelFormat(format);
    CHECK(!CGLSetCurrentContext(context));
    char error[256] = {0};
    bili_mpv *e = bili_mpv_create(argv[1], 1, error, sizeof error);
    CHECK(e);
    printf("mask %d\nhidden_extension %d\n", bili_mpv_isolation_mask(e), !!e->consume_hidden);
    CHECK(bili_mpv_isolation_mask(e) == 7 && e->consume_hidden && (!paused || e->render_current));
    CHECK(!bili_mpv_render_create(e));
    CHECK(!bili_mpv_set(e, "audio", "no"));
    CHECK(!bili_mpv_set(e, "hwdec", "no"));
    CHECK(!bili_mpv_set(e, "video-sync", smooth ? "display-resample" : "audio"));
    CHECK(!bili_mpv_set(e, "display-fps-override", "120"));
    CHECK(!bili_mpv_set(e, "interpolation", smooth ? "yes" : "no"));
    CHECK(!bili_mpv_set(e, "tscale", "oversample"));
    bili_mpv_pause_intent(e, paused);
    CHECK(!bili_mpv_load(e, argv[2], NULL, 0, paused));
    if (paused) paused_seek(e);
    else if (retire) retire_and_reuse(e, argv[2]);
    else hidden(e, smooth);
    bili_mpv_destroy(e);
    CGLSetCurrentContext(NULL);
    CGLDestroyContext(context);
    puts("complete 1");
    return 0;
}
