// A standalone test. Include the real worker so synthetic mpv callbacks need no public test API.
#include "bridge.c"
#include <assert.h>
#include <OpenGL/OpenGL.h>

static mpv_event next;
static int64_t playlist = -1, command_id = -1;
static int fail_set, fail_continue, fail_load, last_pause = -1, stops;
static int ready_status = MPV_ERROR_PROPERTY_NOT_FOUND, ready, seeking, public_reads, pause_flag;

static mpv_event *fixture_wait(mpv_handle *h, double timeout) {
    (void)h;
    assert(timeout == 0);
    return &next;
}
static int get(mpv_handle *h, const char *name, mpv_format format, void *value) {
    (void)h;
    if (!strcmp(name, "pause")) {
        assert(format == MPV_FORMAT_FLAG);
        *(int *)value = pause_flag;
        return 0;
    }
    if (!strcmp(name, "manping-capture-ready-v1")) {
        assert(format == MPV_FORMAT_FLAG);
        *(int *)value = ready;
        return ready_status;
    }
    if (!strcmp(name, "seeking")) {
        assert(format == MPV_FORMAT_FLAG);
        public_reads++;
        *(int *)value = seeking;
        return 0;
    }
    if (!strcmp(name, "playlist/0/id") && playlist >= 0) {
        assert(format == MPV_FORMAT_INT64);
        *(int64_t *)value = playlist;
        return 0;
    }
    if (!strcmp(name, "idle-active")) {
        assert(format == MPV_FORMAT_FLAG);
        *(int *)value = 0;
        return 0;
    }
    return -1;
}
static int set(mpv_handle *h, const char *name, const char *value) {
    (void)h;
    assert(!strcmp(name, "pause"));
    last_pause = !strcmp(value, "yes");
    return fail_set ? -1 : 0;
}
static int command(mpv_handle *h, const char *const *args) {
    (void)h;
    if (!strcmp(args[0], "stop")) stops++;
    return 0;
}
static int load(mpv_handle *h, mpv_node *cmd, mpv_node *result) {
    (void)h;
    assert(cmd->format == MPV_FORMAT_NODE_ARRAY && cmd->u.list->num >= 2);
    assert(cmd->u.list->values[0].format == MPV_FORMAT_STRING);
    assert(!strcmp(cmd->u.list->values[0].u.string, "loadfile"));
    static char *keys[] = {"playlist_entry_id"};
    static mpv_node value;
    static mpv_node_list map = {.num = 1, .keys = keys, .values = &value};
    if (fail_load) return -1;
    if (command_id >= 0) {
        value = (mpv_node){.format = MPV_FORMAT_INT64, .u.int64 = command_id};
        *result = (mpv_node){.format = MPV_FORMAT_NODE_MAP, .u.list = &map};
    }
    return 0;
}
static void free_result(mpv_node *result) { (void)result; }
static int proceed(mpv_handle *h, uint64_t id) {
    (void)h;
    assert(id == 2);
    return fail_continue ? -1 : 0;
}
static const char *error_string(int status) { return status < 0 ? "failed" : "success"; }
static bili_mpv engine = {
    .load_entry = -1, .event_entry = -1, .get_property = get, .set_property_string = set,
    .wait_event = fixture_wait, .command = command, .command_node = load,
    .free_node_contents = free_result, .hook_continue = proceed, .error_string = error_string,
};
static void test_capture_state(void) {
    assert(bili_mpv_capture_state_get(&engine) == BILI_CAPTURE_LEGACY);
    seeking = 1;
    assert(bili_mpv_capture_state_get(&engine) == BILI_CAPTURE_BUSY);
    seeking = 0;
    ready_status = 0;
    // The previous seek restarted, but the newer command is still queued.
    assert(bili_mpv_capture_state_get(&engine) == BILI_CAPTURE_BUSY);
    ready = 1;
    assert(bili_mpv_capture_state_get(&engine) == BILI_CAPTURE_READY);
    ready_status = MPV_ERROR_PROPERTY_UNAVAILABLE;
    assert(bili_mpv_capture_state_get(&engine) == BILI_CAPTURE_BUSY);
    assert(public_reads == 2);
    ready_status = 0;
    ready = 0;
    bili_mpv_pause_intent(&engine, 1);
    assert(!bili_mpv_command(&engine, (const char *const[]){"frame-step", NULL}));
    assert(bili_mpv_poll_pause(&engine) < 0 && !bili_mpv_flag(&engine, "pause"));
    pause_flag = 1;
    assert(bili_mpv_poll_pause(&engine) == 1);
    pause_flag = 0;
    assert(!bili_mpv_poll_pause(&engine));
    assert(!bili_mpv_command(&engine, (const char *const[]){"frame-step", NULL}));
    bili_mpv_pause_intent(&engine, 0);
    assert(!bili_mpv_poll_pause(&engine));
    puts("PASS queued seek, transient unavailability and legacy seeking fallback");
}

static void event(mpv_event_id type, void *data) {
    next = (mpv_event){.event_id = type, .reply_userdata = 1, .data = data};
    char text[200];
    assert(bili_mpv_event(&engine, text, sizeof text) == (int)type);
    if (type == MPV_EVENT_HOOK && (fail_continue || fail_set))
        assert(strstr(text, "failed"));
}
static void start(int64_t id) {
    event(MPV_EVENT_START_FILE, id < 0 ? NULL : &(mpv_event_start_file){.playlist_entry_id = id});
}
static void hook(void) { event(MPV_EVENT_HOOK, &(mpv_event_hook){.id = 2}); }
static void request(int64_t id) {
    playlist = id;
    assert(!bili_mpv_load(&engine, "fixture", NULL, 0, 0));
    assert(bili_mpv_load_inflight(&engine) && !bili_mpv_can_pool(&engine));
}

static uint64_t generation, resumed, attempts;
static uint64_t retire(mpv_render_context *render, uint64_t lease) {
    assert(render == (mpv_render_context *)&engine);
    if (!lease) return ++generation;
    attempts++;
    if (lease == generation) resumed = lease;
    return generation;
}

static void test_retirement(void) {
    engine.render = (mpv_render_context *)&engine;
    bili_mpv_retire(&engine); // No extension in an older library.
    bili_mpv_checkout(&engine);
    assert(!engine.lease);
    engine.render = NULL;
    engine.retire = retire;
    bili_mpv_retire(&engine); // No surface was ever created.
    assert(!generation);
    engine.render = (mpv_render_context *)&engine;

    bili_mpv_retire(&engine);
    request(9); // Work already submitted before shutdown.
    start(9);
    hook();
    assert(!attempts);
    event(MPV_EVENT_FILE_LOADED, NULL);
    bili_mpv_checkout(&engine);
    hook(); // Late notification, no load by this owner.
    assert(!attempts);
    request(10);
    start(10);
    request(11);
    hook(); // Superseded hook.
    assert(!attempts);
    start(11);
    bili_mpv_retire(&engine); // Shutdown races with this owner's on_load.
    hook();
    assert(attempts == 1 && !resumed);
    event(MPV_EVENT_FILE_LOADED, NULL);
    assert(bili_mpv_can_pool(&engine));

    bili_mpv_checkout(&engine);
    fail_load = 1;
    assert(bili_mpv_load(&engine, "fixture", NULL, 0, 0) < 0);
    fail_load = 0;
    request(12);
    start(-1);
    hook(); // An unknown ID cannot re-enable a retired VO.
    assert(attempts == 1);
    request(13);
    start(13);
    fail_set = 1;
    hook();
    fail_set = 0;
    assert(attempts == 1);
    playlist = 14;
    assert(!bili_mpv_command(&engine, (const char *[]){"loadfile", "fixture", "replace", NULL}));
    start(14);
    hook();
    assert(attempts == 2 && resumed == generation);
    event(MPV_EVENT_FILE_LOADED, NULL);
    request(15);
    start(15);
    hook();
    assert(attempts == 2); // Ordinary same-owner replacements don't signal.
    event(MPV_EVENT_FILE_LOADED, NULL);
    assert(bili_mpv_can_pool(&engine));
    puts("PASS optional retirement, stale lease, matched load, failure and replacement");
}

static mpv_render_update_fn update_callback;
static void *update_context;
static int create_render(mpv_render_context **out, mpv_handle *h, mpv_render_param *params) {
    (void)h;
    assert(params->type == MPV_RENDER_PARAM_API_TYPE);
    assert(!strcmp(params->data, MPV_RENDER_API_TYPE_OPENGL));
    *out = (mpv_render_context *)&engine;
    return 0;
}
static void set_update(mpv_render_context *render, mpv_render_update_fn callback, void *context) {
    assert(render == (mpv_render_context *)&engine);
    update_callback = callback;
    update_context = context;
    if (callback) callback(context); // libmpv notifies immediately on registration.
}
static uint64_t update_render(mpv_render_context *render) {
    assert(render == (mpv_render_context *)&engine);
    return MPV_RENDER_UPDATE_FRAME;
}
static void free_render(mpv_render_context *render) {
    assert(render == (mpv_render_context *)&engine);
    assert(!update_callback && !update_context);
}
static dispatch_semaphore_t received;
static void receive(void *context) {
    assert(dispatch_source_get_data(context) == 2048);
    dispatch_semaphore_signal(received);
}
static void test_wakeup(void) {
    bili_mpv renderer = {.render_create = create_render, .render_set_update = set_update,
        .render_update = update_render, .render_free = free_render};
    assert(bili_mpv_render_create(&renderer) == 0);
    assert(bili_mpv_render_pending(&renderer) && !bili_mpv_render_pending(&renderer));
    assert(bili_mpv_render_requested(&renderer) && !bili_mpv_render_pending(&renderer));
    bili_mpv_render_destroy(&renderer);
    dispatch_queue_t queue = dispatch_queue_create("fixture.render", NULL);
    dispatch_suspend(queue);
    received = dispatch_semaphore_create(0);
    dispatch_source_t wakeup = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD, 0, 0, queue);
    dispatch_set_context(wakeup, wakeup);
    dispatch_source_set_event_handler_f(wakeup, receive);
    dispatch_activate(wakeup);
    assert(bili_mpv_render_create_with_wakeup(&renderer, wakeup) == 0);
    dispatch_release(wakeup); // The renderer owns the source until unregister.
    assert(bili_mpv_render_pending(&renderer));
    bili_mpv_render_enable_wakeup(&renderer, 1);
    for (int i = 0; i < 2048; ++i) update_callback(update_context);
    assert(bili_mpv_render_pending(&renderer) && !bili_mpv_render_pending(&renderer));
    bili_mpv_render_enable_wakeup(&renderer, 0);
    update_callback(update_context);
    assert(bili_mpv_render_pending(&renderer));
    dispatch_resume(queue);
    assert(!dispatch_semaphore_wait(received, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)));
    bili_mpv_render_destroy(&renderer);
    assert(!renderer.wakeup && !renderer.render);
    dispatch_release(received);
    dispatch_release(queue);
    puts("PASS optional render wakeup, coalescing, dirty fallback and unregister");
}

static uint64_t next_flags;
static int recheck_flags = -1, draws, fail_draw;
static int hidden_calls, hidden_result;
static int current_calls, swaps, legacy_calls;
static void report_swap(mpv_render_context *render) {
    assert(render == (mpv_render_context *)&engine);
    swaps++;
}
static int consume_hidden(mpv_render_context *render, int paced) {
    assert(render == (mpv_render_context *)&engine);
    assert(paced == !!(next_flags & MPV_RENDER_FRAME_INFO_BLOCK_VSYNC));
    hidden_calls++;
    if (hidden_result == 1) next_flags = 0;
    return hidden_result;
}
static mpv_opengl_fbo last_target;
static int frame_info(mpv_render_context *render, mpv_render_param param) {
    assert(render == (mpv_render_context *)&engine);
    assert(param.type == MPV_RENDER_PARAM_NEXT_FRAME_INFO);
    ((mpv_render_frame_info *)param.data)->flags = next_flags;
    if (recheck_flags >= 0) {
        next_flags = (uint64_t)recheck_flags;
        recheck_flags = -1;
    }
    return 0;
}
static int render_frame(mpv_render_context *render, mpv_render_param *params) {
    assert(render == (mpv_render_context *)&engine);
    const mpv_opengl_fbo *target = NULL;
    int block = -1, flip = -1;
    for (; params->type; params++) {
        switch (params->type) {
        case MPV_RENDER_PARAM_OPENGL_FBO: target = params->data; break;
        case MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME: block = *(int *)params->data; break;
        case MPV_RENDER_PARAM_FLIP_Y: flip = *(int *)params->data; break;
        default: assert(0);
        }
    }
    assert(target && target->fbo && !block && !flip);
    assert(next_flags & MPV_RENDER_FRAME_INFO_PRESENT);
    next_flags = 0;
    last_target = *target;
    draws++;
    if (fail_draw) return MPV_ERROR_GENERIC;
    glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)target->fbo);
    glClearColor(1, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glViewport(0, 0, 1, 1);
    return 0;
}
static int render_current(mpv_render_context *render, mpv_render_param *params, double pts) {
    assert(render == (mpv_render_context *)&engine);
    current_calls++;
    if (next_flags || (isfinite(pts) && pts != 5.0)) return 0;
    if (fail_draw) return MPV_ERROR_GENERIC;
    assert(params[0].type == MPV_RENDER_PARAM_OPENGL_FBO);
    assert(params[1].type == MPV_RENDER_PARAM_FLIP_Y && !*(int *)params[1].data);
    assert(params[2].type == MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME && !*(int *)params[2].data);
    mpv_opengl_fbo *target = params[0].data;
    assert(target->w == 32 && target->h == 18);
    glBindFramebuffer(GL_FRAMEBUFFER, (GLuint)target->fbo);
    glClearColor(0, 1, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    return 1;
}
static int render_legacy(mpv_render_context *render, mpv_render_param *params) {
    legacy_calls++;
    assert(!next_flags);
    return render_current(render, params, NAN) - 1;
}
static void test_current(bili_mpv *renderer) {
    unsigned char pixels[32*18*4];
    memset(pixels, 41, sizeof pixels);
    renderer->render_current = render_current;
    renderer->render_report_swap = report_swap;
    const int before = draws;
    // NEXT_FRAME_INFO returned idle, then the queued repeat won the lock.
    next_flags = 0;
    recheck_flags = 13;
    assert(!bili_mpv_capture_checked(renderer, 32, 18, 0, 0, 5.0, pixels));
    assert(next_flags == 13 && current_calls == 1 && draws == before && !swaps && pixels[0] == 41);
    assert(bili_mpv_capture(renderer, 32, 18, 0, 0, pixels) < 0);
    assert(current_calls == 1 && next_flags == 13 && pixels[0] == 41);
    assert(bili_mpv_render_offscreen(renderer, 1, 0, 0, NULL) == 1);
    bili_mpv_report_swap(renderer);
    assert(!bili_mpv_capture_checked(renderer, 32, 18, 0, 0, 5.1, pixels));
    assert(swaps == 1 && pixels[0] == 41);
    next_flags = 9;
    assert(!bili_mpv_capture_checked(renderer, 32, 18, 0, 0, 5.0, pixels));
    assert(next_flags == 9 && swaps == 1 && current_calls == 2);
    assert(bili_mpv_render_offscreen(renderer, 1, 0, 0, NULL) == 1);
    bili_mpv_report_swap(renderer);
    assert(bili_mpv_capture_checked(renderer, 32, 18, 0, 0, 5.0, pixels) == 1);
    assert(!pixels[0] && pixels[1] == 255 && pixels[3] == 255);
    fail_draw = 1;
    assert(bili_mpv_capture_checked(renderer, 32, 18, 0, 0, NAN, pixels) < 0);
    fail_draw = 0;
    glPixelStorei(GL_PACK_SKIP_ROWS, 1);
    assert(bili_mpv_capture_checked(renderer, 32, 18, 0, 0, NAN, pixels) < 0);
    glPixelStorei(GL_PACK_SKIP_ROWS, 0);
    renderer->render_current = NULL;
    renderer->render_render = render_legacy;
    next_flags = 3;
    assert(!bili_mpv_capture_checked(renderer, 32, 18, 0, 0, NAN, pixels));
    assert(!legacy_calls && next_flags == 3);
    next_flags = 0;
    assert(bili_mpv_capture(renderer, 32, 18, 0, 0, pixels) == 0 && legacy_calls == 1);
    assert(bili_mpv_capture_checked(renderer, 32, 18, 0, 0, NAN, pixels) == 1 && legacy_calls == 2);
    assert(swaps == 2 && draws == before + 2 && !renderer->frames);
    puts("PASS current readback, busy race, PTS hint, GL failure, legacy fallback and swap ownership");
}
static void test_startup_redraw(bili_mpv *renderer) {
    const int before = draws, reported = swaps;
    int blocked;
    bili_mpv_pause_intent(renderer, 0);
    const int rejected[] = {0, 1, 2, 5, 7, 9, 11, 13, 19};
    for (size_t i = 0; i < sizeof rejected / sizeof *rejected; i++) {
        // Reject both an already different frame and a replacement during allocation.
        next_flags = rejected[i];
        recheck_flags = 3;
        assert(!bili_mpv_render_offscreen_checked(renderer, 1, 0, 0, NULL, BILI_STARTUP_REDRAW, &blocked));
        assert(next_flags == 3 && blocked == !!(rejected[i] & 8) && draws == before);
        recheck_flags = rejected[i];
        assert(!bili_mpv_render_offscreen_checked(renderer, 1, 0, 0, NULL, BILI_STARTUP_REDRAW, &blocked));
        assert(next_flags == (uint64_t)rejected[i] && blocked == !!(rejected[i] & 8));
        assert(draws == before && swaps == reported);
    }
    next_flags = 3;
    fail_draw = 1;
    assert(bili_mpv_render_offscreen_checked(renderer, 1, 0, 0, NULL, BILI_STARTUP_REDRAW, &blocked) < 0);
    fail_draw = 0;
    assert(!renderer->offscreen.fbo && draws == before + 1 && swaps == reported);
    next_flags = 3;
    recheck_flags = 1;
    assert(!bili_mpv_render_offscreen_checked(renderer, 1, 0, 0, NULL, BILI_STARTUP_REDRAW, &blocked));
    assert(renderer->offscreen.fbo && next_flags == 1 && draws == before + 1);
    next_flags = 3;
    assert(bili_mpv_render_offscreen_checked(renderer, 1, 0, 0, NULL, BILI_STARTUP_REDRAW, &blocked) == 1);
    assert(!blocked && !next_flags && last_target.w == 160 && last_target.h == 90);
    assert((GLuint)last_target.fbo == renderer->offscreen.fbo && swaps == reported);
    bili_mpv_report_swap(renderer);
    assert(!bili_mpv_render_offscreen_checked(renderer, 1, 0, 0, NULL, BILI_STARTUP_REDRAW, &blocked));
    assert(draws == before + 2 && swaps == reported + 1);
    puts("PASS startup redraw strict flags, allocation race, failure and single swap");
}
static void test_offscreen(void) {
    bili_mpv renderer = {.render_create = create_render, .render_set_update = set_update,
        .render_get_info = frame_info, .render_render = render_frame, .render_free = free_render};
    assert(!bili_mpv_render_create(&renderer));
    assert(!bili_mpv_render_offscreen(&renderer, 1, 0, 0, NULL) && !draws);
    CGLPixelFormatAttribute attrs[] = {kCGLPFAOpenGLProfile,
        (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core, kCGLPFAAllowOfflineRenderers, 0};
    CGLPixelFormatObj format = NULL;
    CGLContextObj context = NULL;
    GLint count = 0;
    if (CGLChoosePixelFormat(attrs, &format, &count) || !format ||
        CGLCreateContext(format, NULL, &context)) {
        if (format) CGLDestroyPixelFormat(format);
        bili_mpv_render_destroy(&renderer);
        puts("SKIP offscreen GL checks: no CGL context");
        return;
    }
    CGLDestroyPixelFormat(format);
    assert(!CGLSetCurrentContext(context));
    GLuint fb[2], color;
    glGenFramebuffers(2, fb);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, fb[0]);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, fb[1]);
    glGenRenderbuffers(1, &color);
    glBindRenderbuffer(GL_RENDERBUFFER, color);
    glViewport(3, 5, 1920, 1080);
    glClearColor(0, 1, 0, 1);
    next_flags = 9;
    recheck_flags = 0;
    assert(!bili_mpv_render_offscreen(&renderer, 1, 0, 0, NULL) && !draws);
    GLuint small = renderer.offscreen.fbo;
    const uint64_t frames[] = {1, 3, 9, 13};
    for (int i = 0; i < 4; i++) {
        next_flags = frames[i];
        assert(bili_mpv_render_offscreen(&renderer, 1, 0, 0, NULL) == 1);
        assert(draws == i + 1 && (GLuint)last_target.fbo == small);
        assert(last_target.w == 160 && last_target.h == 90 && last_target.internal_format == GL_RGBA16F);
    }
    unsigned char pixels[32*18*4] = {0};
    next_flags = 9;
    assert(bili_mpv_render_offscreen(&renderer, 0, 32, 18, pixels) == 2);
    assert(draws == 5 && last_target.w == 32 && last_target.h == 18);
    assert(pixels[0] == 255 && pixels[1] == 0 && pixels[2] == 0 && pixels[3] == 255);
    assert(!glIsFramebuffer((GLuint)last_target.fbo) && glIsFramebuffer(small));
    glPixelStorei(GL_PACK_SKIP_ROWS, 1);
    next_flags = 9;
    assert(bili_mpv_render_offscreen(&renderer, 0, 32, 18, pixels) == 1);
    glPixelStorei(GL_PACK_SKIP_ROWS, 0);
    next_flags = 9;
    fail_draw = 1;
    assert(bili_mpv_render_offscreen(&renderer, 1, 0, 0, NULL) < 0);
    assert(!glIsFramebuffer(small));
    fail_draw = 0;
    next_flags = 9;
    assert(bili_mpv_render_offscreen(&renderer, 1, 0, 0, NULL) == 1);
    small = renderer.offscreen.fbo;
    int blocked = -1;
    const int before = draws;
    next_flags = 9;
    assert(!bili_mpv_render_offscreen_checked(&renderer, 1, 0, 0, NULL, 0, &blocked));
    assert(blocked && draws == before && next_flags == 9);
    next_flags = 1;
    recheck_flags = 13;
    assert(!bili_mpv_render_offscreen_checked(&renderer, 1, 0, 0, NULL, 0, &blocked));
    assert(blocked && draws == before && next_flags == 13);
    next_flags = 3;
    recheck_flags = 9;
    memset(pixels, 0, sizeof pixels);
    assert(!bili_mpv_render_offscreen_checked(&renderer, 0, 32, 18, pixels, 0, &blocked));
    assert(blocked && draws == before && next_flags == 9 && !pixels[0]);
    assert(bili_mpv_render_offscreen_checked(&renderer, 0, 32, 18, pixels, 1, &blocked) == 2);
    assert(blocked && draws == before + 1 && pixels[0] == 255 && last_target.w == 32);
    assert(!glIsFramebuffer((GLuint)last_target.fbo) && glIsFramebuffer(small));
    next_flags = 9;
    recheck_flags = 3;
    assert(bili_mpv_render_offscreen_checked(&renderer, 1, 0, 0, NULL, 1, &blocked) == 1);
    assert(!blocked && draws == before + 2 && (GLuint)last_target.fbo == small);
    next_flags = 3;
    assert(bili_mpv_render_offscreen_checked(&renderer, 1, 0, 0, NULL, 0, &blocked) == 1);
    assert(!blocked && draws == before + 3);
    next_flags = 1;
    recheck_flags = 0;
    assert(!bili_mpv_render_offscreen_checked(&renderer, 0, 32, 18, pixels, 0, &blocked));
    assert(!blocked && draws == before + 3);
    next_flags = 1;
    glPixelStorei(GL_PACK_SKIP_ROWS, 1);
    assert(bili_mpv_render_offscreen_checked(&renderer, 0, 32, 18, pixels, 0, &blocked) == 1);
    glPixelStorei(GL_PACK_SKIP_ROWS, 0);
    assert(!blocked && draws == before + 4);
    // The optional extension owns a swap only on 1. A missing symbol or
    // declined frame leaves the checked FBO path responsible for revalidation.
    next_flags = 1;
    assert(!bili_mpv_consume_hidden(&renderer, 0) && next_flags == 1);
    assert(bili_mpv_render_offscreen_checked(&renderer, 1, 0, 0, NULL, 0, &blocked) == 1);
    assert(!blocked && draws == before + 5 && (GLuint)last_target.fbo == small);
    renderer.consume_hidden = consume_hidden;
    next_flags = 1;
    bili_mpv_pause_intent(&renderer, 1);
    assert(!bili_mpv_consume_hidden(&renderer, 0) && !hidden_calls);
    bili_mpv_pause_intent(&renderer, 0);
    assert(bili_mpv_consume_hidden(&renderer, 2) < 0 && !hidden_calls);
    assert(!bili_mpv_consume_hidden(&renderer, 0) && hidden_calls == 1);
    next_flags = 13;
    assert(!bili_mpv_render_offscreen_checked(&renderer, 1, 0, 0, NULL, 0, &blocked));
    assert(blocked && draws == before + 5 && next_flags == 13);
    hidden_result = MPV_ERROR_GENERIC;
    assert(bili_mpv_consume_hidden(&renderer, 1) < 0 && next_flags == 13);
    hidden_result = 1;
    assert(bili_mpv_consume_hidden(&renderer, 1) == 1 && !next_flags);
    next_flags = 1;
    assert(bili_mpv_consume_hidden(&renderer, 0) == 1 && !next_flags);
    assert(hidden_calls == 4 && draws == before + 5);
    next_flags = 9;
    memset(pixels, 0, sizeof pixels);
    assert(bili_mpv_render_offscreen_checked(&renderer, 0, 32, 18, pixels, 1, &blocked) == 2);
    assert(blocked && draws == before + 6 && hidden_calls == 4 && pixels[0] == 255);
    test_current(&renderer);
    const int initial = draws;
    next_flags = 9;
    assert(!bili_mpv_render_offscreen_checked(&renderer, 1, 0, 0, NULL, BILI_PAUSED_STARTUP, &blocked));
    bili_mpv_pause_intent(&renderer, 1);
    recheck_flags = 13;
    assert(!bili_mpv_render_offscreen_checked(&renderer, 1, 0, 0, NULL, BILI_PAUSED_STARTUP, &blocked));
    assert(next_flags == 13 && blocked && draws == initial);
    next_flags = 9;
    recheck_flags = 3;
    assert(!bili_mpv_render_offscreen_checked(&renderer, 1, 0, 0, NULL, BILI_PAUSED_STARTUP, &blocked));
    assert(next_flags == 3 && !blocked && draws == initial);
    renderer.render_render = render_frame;
    next_flags = 9;
    assert(bili_mpv_render_offscreen_checked(&renderer, 1, 0, 0, NULL, BILI_PAUSED_STARTUP, &blocked) == 1);
    assert(blocked && draws == initial + 1 && last_target.w == 160 && last_target.h == 90);
    bili_mpv_report_swap(&renderer);
    assert(swaps == 3 && !next_flags);
    puts("PASS paused startup FBO, intent, allocation race and swap");
    test_startup_redraw(&renderer);
    small = renderer.offscreen.fbo;
    assert(!renderer.frames && !renderer.background_frames && !renderer.width && !renderer.sample_frame);
    GLfloat clear[4];
    glGetFloatv(GL_COLOR_CLEAR_VALUE, clear);
    assert(clear[0] == 0 && clear[1] == 1 && clear[2] == 0 && clear[3] == 1);
    GLint v[4], binding;
    glGetIntegerv(GL_VIEWPORT, v);
    assert(v[0] == 3 && v[1] == 5 && v[2] == 1920 && v[3] == 1080);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &binding);
    assert((GLuint)binding == fb[0]);
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &binding);
    assert((GLuint)binding == fb[1]);
    glGetIntegerv(GL_RENDERBUFFER_BINDING, &binding);
    assert((GLuint)binding == color);
    bili_mpv_render_destroy(&renderer);
    assert(!glIsFramebuffer(small) && glGetError() == GL_NO_ERROR);
    glDeleteFramebuffers(2, fb);
    glDeleteRenderbuffers(1, &color);
    CGLSetCurrentContext(NULL);
    CGLDestroyContext(context);
    puts("PASS offscreen FBO, optional hidden consumption, fallback, flags, expiry, vsync, capture, failure, bindings, counters and teardown");
}

int main(void) {
    mpv_event_end_file failed = {.reason = MPV_END_FILE_REASON_ERROR, .error = -1};
    mpv_event_end_file stopped = {.reason = MPV_END_FILE_REASON_STOP};
    atomic_init(&engine.pause_intent, 0);
    test_capture_state();

    request(1);
    start(1);
    hook();
    request(2);
    event(MPV_EVENT_FILE_LOADED, NULL);
    event(MPV_EVENT_PLAYBACK_RESTART, NULL);
    assert(bili_mpv_video_stage_get(&engine) == BILI_VIDEO_OPENING);
    event(MPV_EVENT_END_FILE, &stopped);
    assert(bili_mpv_load_inflight(&engine) && !bili_mpv_can_pool(&engine));
    start(2);
    bili_mpv_pause_intent(&engine, 1);
    hook();
    assert(last_pause == 1);
    event(MPV_EVENT_PLAYBACK_RESTART, NULL);
    assert(bili_mpv_video_stage_get(&engine) == BILI_VIDEO_PRESENTING);
    event(MPV_EVENT_FILE_LOADED, NULL);
    assert(bili_mpv_video_stage_get(&engine) == BILI_VIDEO_PRESENTING);
    event(MPV_EVENT_PLAYBACK_RESTART, NULL);
    assert(bili_mpv_video_stage_get(&engine) == BILI_VIDEO_READY);
    event(MPV_EVENT_SEEK, NULL);
    assert(bili_mpv_video_stage_get(&engine) == BILI_VIDEO_READY);
    assert(!bili_mpv_load_inflight(&engine) && bili_mpv_can_pool(&engine));

    // Newer libraries identify the accepted load even if playlist/0 has already changed.
    command_id = 3;
    request(99);
    event(MPV_EVENT_PLAYBACK_RESTART, NULL);
    assert(bili_mpv_video_stage_get(&engine) == BILI_VIDEO_OPENING);
    command_id = -1;
    start(3);
    bili_mpv_pause_intent(&engine, 0);
    hook();
    assert(last_pause == 0);
    event(MPV_EVENT_FILE_LOADED, NULL);
    assert(!bili_mpv_load_inflight(&engine) && bili_mpv_can_pool(&engine));

    request(4);
    start(4);
    hook();
    event(MPV_EVENT_END_FILE, &failed);
    event(MPV_EVENT_PLAYBACK_RESTART, NULL);
    assert(bili_mpv_video_stage_get(&engine) == BILI_VIDEO_IDLE);
    assert(!bili_mpv_load_inflight(&engine) && !bili_mpv_can_pool(&engine));
    fail_load = 1;
    assert(bili_mpv_load(&engine, "fixture", NULL, 0, 0) < 0);
    fail_load = 0;
    assert(!bili_mpv_load_inflight(&engine));

    // Without an ID we may resume polling after the hook, but cannot park the engine.
    request(-1);
    event(MPV_EVENT_FILE_LOADED, NULL);
    assert(bili_mpv_load_inflight(&engine));
    start(-1);
    hook();
    event(MPV_EVENT_FILE_LOADED, NULL);
    assert(!bili_mpv_load_inflight(&engine) && !bili_mpv_can_pool(&engine));
    request(-1);
    start(-1);
    hook();
    request(-1);
    event(MPV_EVENT_END_FILE, &stopped);
    assert(bili_mpv_load_inflight(&engine));
    start(-1);
    hook();
    event(MPV_EVENT_END_FILE, &failed);
    assert(!bili_mpv_load_inflight(&engine) && !bili_mpv_can_pool(&engine));

    request(5);
    assert(!bili_mpv_command(&engine, (const char *const[]){"stop", NULL}));
    event(MPV_EVENT_PLAYBACK_RESTART, NULL);
    assert(bili_mpv_video_stage_get(&engine) == BILI_VIDEO_IDLE);
    assert(!bili_mpv_load_inflight(&engine) && !bili_mpv_can_pool(&engine));
    request(6);
    start(6);
    fail_set = 1;
    hook();
    fail_set = 0;
    assert(!bili_mpv_load_inflight(&engine) && !bili_mpv_can_pool(&engine));
    request(7);
    start(7);
    fail_continue = 1;
    hook();
    fail_continue = 0;
    assert(stops == 3 && !bili_mpv_load_inflight(&engine) && !bili_mpv_can_pool(&engine));
    request(8);
    start(8);
    hook();
    event(MPV_EVENT_FILE_LOADED, NULL);
    assert(!bili_mpv_load_inflight(&engine) && bili_mpv_can_pool(&engine));
    puts("PASS load IDs, pause intent, hook failures, interrupted loads and pooling");
    test_retirement();
    test_wakeup();
    test_offscreen();
    return 0;
}
