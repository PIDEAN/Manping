#include "bridge.h"
#include "client.h"
#include "render.h"
#include "render_gl.h"
#include <CommonCrypto/CommonDigest.h>
#include <OpenGL/gl3.h>
#include <dlfcn.h>
#include <math.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <pthread.h>
#include <stdatomic.h>
#include <mach/mach.h>

struct offscreen_target {
    GLuint fbo, color;
};

struct bili_mpv {
    void *library;
    mpv_handle *handle;
    mpv_render_context *render;
    mpv_handle *(*create)(void);
    int (*initialize)(mpv_handle *);
    int (*set_option_string)(mpv_handle *, const char *, const char *);
    int (*set_property_string)(mpv_handle *, const char *, const char *);
    int (*get_property)(mpv_handle *, const char *, mpv_format, void *);
    char *(*get_property_string)(mpv_handle *, const char *);
    int (*command)(mpv_handle *, const char *const *);
    int (*command_node)(mpv_handle *, mpv_node *, mpv_node *);
    mpv_event *(*wait_event)(mpv_handle *, double);
    int (*request_log_messages)(mpv_handle *, const char *);
    int (*hook_add)(mpv_handle *, uint64_t, const char *, int);
    int (*hook_continue)(mpv_handle *, uint64_t);
    atomic_bool pause_intent;
    int paused_step;
    int hold_next_load, load_held, loaded_files, load_inflight, load_hook_seen, pool_unsafe;
    enum bili_mpv_video_stage video_stage;
    uint64_t held_hook;
    int64_t load_entry, event_entry;
    void (*terminate_destroy)(mpv_handle *);
    void (*free)(void *);
    void (*free_node_contents)(mpv_node *);
    uint64_t (*render_update)(mpv_render_context *);
    int (*render_get_info)(mpv_render_context *, mpv_render_param);
    void (*render_set_update)(mpv_render_context *, mpv_render_update_fn, void *);
    atomic_bool dirty;
    atomic_bool wake_enabled;
    dispatch_source_t wakeup;
    atomic_int target_peak;
    int diagnostics, sample_frame, sample_target_peak, capture_done;
    int isolation_mask;
    int shader_links, shader_link_failures, max_active_attributes;
    int width, height;
    unsigned long frames, background_frames;
    struct offscreen_target offscreen;
    int fbo, component_type, red_bits;
    float peak;
    unsigned long long sample_hash;
    const char *(*error_string)(int);
    int (*render_create)(mpv_render_context **, mpv_handle *, mpv_render_param *);
    int (*render_render)(mpv_render_context *, mpv_render_param *);
    int (*consume_hidden)(mpv_render_context *, int);
    int (*render_current)(mpv_render_context *, mpv_render_param *, double);
    uint64_t (*retire)(mpv_render_context *, uint64_t);
    uint64_t retirement; // main actor only
    uint64_t lease;      // handed to the serial worker at checkout
    void (*render_report_swap)(mpv_render_context *);
    void (*render_free)(mpv_render_context *);
};
static _Thread_local bili_mpv *active_engine;
static void diagnostic_link_program(GLuint program) {
    glLinkProgram(program);
    if(!active_engine) return;
    GLint status=0, attributes=0;
    glGetProgramiv(program,GL_LINK_STATUS,&status);
    glGetProgramiv(program,GL_ACTIVE_ATTRIBUTES,&attributes);
    active_engine->shader_links++;
    if(!status) active_engine->shader_link_failures++;
    if(attributes>active_engine->max_active_attributes) active_engine->max_active_attributes=attributes;
}
static void render_updated(void *ctx) {
    bili_mpv *e = ctx;
    atomic_store(&e->dirty, 1);
    // Called under libmpv's update_lock. Never take a client lock or enter mpv here.
    if(atomic_load_explicit(&e->wake_enabled,memory_order_relaxed) && e->wakeup)
        dispatch_source_merge_data(e->wakeup,1);
}
static void *gl_proc(void *ctx, const char *name) {
    bili_mpv *e=ctx;
    if(e->diagnostics && strcmp(name,"glLinkProgram")==0) return (void *)diagnostic_link_program;
    return dlsym(RTLD_DEFAULT, name);
}
bili_mpv *bili_mpv_create(const char *path, int isolated, char *error, size_t capacity) {
    bili_mpv *e = calloc(1, sizeof(*e));
    e->diagnostics = getenv("MANPING_RENDER_DIAGNOSTICS") != NULL;
    e->library = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!e->library) { snprintf(error, capacity, "%s", dlerror()); free(e); return NULL; }
#define LOAD(field, name) do { *(void **)(&e->field) = dlsym(e->library, name); if (!e->field) { snprintf(error, capacity, "Missing public mpv symbol: %s", name); bili_mpv_destroy(e); return NULL; } } while (0)
    LOAD(create, "mpv_create"); LOAD(initialize, "mpv_initialize");
    LOAD(set_option_string, "mpv_set_option_string"); LOAD(set_property_string, "mpv_set_property_string");
    LOAD(get_property, "mpv_get_property"); LOAD(get_property_string, "mpv_get_property_string");
    LOAD(command_node, "mpv_command_node"); LOAD(command, "mpv_command"); LOAD(wait_event, "mpv_wait_event");
    LOAD(request_log_messages, "mpv_request_log_messages"); LOAD(terminate_destroy, "mpv_terminate_destroy");
    LOAD(hook_add, "mpv_hook_add"); LOAD(hook_continue, "mpv_hook_continue");
    LOAD(free, "mpv_free"); LOAD(free_node_contents, "mpv_free_node_contents"); LOAD(render_update, "mpv_render_context_update"); LOAD(error_string, "mpv_error_string");
    LOAD(render_set_update, "mpv_render_context_set_update_callback");
    LOAD(render_get_info, "mpv_render_context_get_info");
    LOAD(render_create, "mpv_render_context_create"); LOAD(render_render, "mpv_render_context_render");
    LOAD(render_report_swap, "mpv_render_context_report_swap"); LOAD(render_free, "mpv_render_context_free");
#undef LOAD
    *(void **)(&e->consume_hidden) = dlsym(e->library, "manping_mpv_consume_hidden_v1");
    *(void **)(&e->render_current) = dlsym(e->library, "manping_mpv_render_current_v1");
    *(void **)(&e->retire) = dlsym(e->library, "manping_mpv_retire_v1");
    e->handle = e->create();
    if (!e->handle) { snprintf(error, capacity, "mpv_create failed"); bili_mpv_destroy(e); return NULL; }
    // video-timing-offset=0: mpv queues a frame only once it is due, so mpv_render_context_render
    // never sleeps for a target time. It used to wait up to 50 ms inside the render call, under
    // the CGL context lock and the layer's gate, and every main-thread layout (a window resize, a
    // full-screen transition step) stalled behind it. Waiting outside the call instead would not
    // cover layout redraws, which would then show queued frames early (render.h recommends this
    // option for that reason; it applies to the default "audio" video sync).
    const char *options[][2] = {{"vo","libmpv"},{"video-timing-offset","0"},{"dither-depth","no"},{"hwdec","videotoolbox"},{"keep-open","yes"},{"idle","yes"},{"config","no"},{"terminal","no"},{"tls-verify","yes"},{"input-default-bindings","no"},{"user-agent","Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"},{"referrer","https://www.bilibili.com/"}};
    for (size_t i=0;i<sizeof(options)/sizeof(options[0]);i++) {
        int status=e->set_option_string(e->handle,options[i][0],options[i][1]);
        if(status<0) { snprintf(error,capacity,"%s: %s",options[i][0],e->error_string(status)); bili_mpv_destroy(e);return NULL; }
    }
    // mpv_create's embedding contract plus config=no above disables config files;
    // config-dir is only needed when config loading is explicitly re-enabled (client.h).
    const char *isolated_options[] = {"ytdl", "load-scripts", "cookies"};
    if (isolated) {
        for (size_t i = 0; i < 3; i++) {
            if (e->set_option_string(e->handle, isolated_options[i], "no") < 0) {
                snprintf(error, capacity, "Media isolation option configuration failed");
                bili_mpv_destroy(e); return NULL;
            }
        }
    }
    // App clipboard actions use NSPasteboard. The unused native backend in
    // mpv 0.41 retains a Clipboard object per instance. Older custom libraries
    // may not expose this option, so keep this optional for compatibility.
    (void)e->set_option_string(e->handle,"clipboard-backends","");
    int status=e->initialize(e->handle);
    if(status<0) { snprintf(error,capacity,"%s",e->error_string(status));bili_mpv_destroy(e);return NULL; }
    atomic_init(&e->pause_intent, 0);
    e->load_entry=e->event_entry=-1;
    // on_load runs after load_per_file_options, before demuxers/decoders start.
    // An earlier loadfile's file-local pause must not replace newer playback intent.
    status=e->hook_add(e->handle,1,"on_load",0);
    if(status>=0 && isolated) status=e->hook_add(e->handle,2,"on_before_start_file",0);
    if(status<0) { snprintf(error,capacity,"Playback intent hook: %s",e->error_string(status));bili_mpv_destroy(e);return NULL; }
    if (isolated) {
        const char *properties[] = {"options/ytdl", "options/load-scripts", "options/cookies"};
        for (size_t i = 0; i < 3; i++) {
            char *value = e->get_property_string(e->handle, properties[i]);
            int disabled = value && strcmp(value, "no") == 0;
            if (value) e->free(value);
            if (!disabled) {
                snprintf(error, capacity, "Media isolation option verification failed");
                bili_mpv_destroy(e); return NULL;
            }
            e->isolation_mask |= 1 << i;
        }
    }
    e->request_log_messages(e->handle,"warn");
    return e;
}
int bili_mpv_isolation_mask(bili_mpv *e) { return e ? e->isolation_mask : 0; }
void bili_mpv_pause_intent(bili_mpv *e,int paused) {
    if(e) atomic_store(&e->pause_intent,paused!=0);
}
int bili_mpv_hold_next_load(bili_mpv *e) {
    if(!e || e->isolation_mask!=7 || e->load_held) return MPV_ERROR_INVALID_PARAMETER;
    e->hold_next_load=1; return 0;
}
int bili_mpv_load_held(bili_mpv *e) { return e && e->load_held; }
int bili_mpv_loaded_files(bili_mpv *e) { return e ? e->loaded_files : 0; }
int bili_mpv_load_inflight(bili_mpv *e) { return e && e->load_inflight; }
enum bili_mpv_video_stage bili_mpv_video_stage_get(bili_mpv *e) {
    return e ? e->video_stage : BILI_VIDEO_IDLE;
}
enum bili_mpv_capture_state bili_mpv_capture_state_get(bili_mpv *e) {
    if(!e) return BILI_CAPTURE_BUSY;
    int ready=0;
    int status=e->get_property(e->handle,"manping-capture-ready-v1",MPV_FORMAT_FLAG,&ready);
    if(status==MPV_ERROR_PROPERTY_NOT_FOUND)
        return bili_mpv_flag(e,"seeking") ? BILI_CAPTURE_BUSY : BILI_CAPTURE_LEGACY;
    return status>=0 && ready ? BILI_CAPTURE_READY : BILI_CAPTURE_BUSY;
}
int bili_mpv_poll_pause(bili_mpv *e) {
    int paused=bili_mpv_flag(e,"pause");
    if(!e || !e->paused_step) return paused;
    // A forward step briefly plays. Publishing that edge would cancel the
    // pending paused capture and turn the display clock back on.
    if(!paused && atomic_load(&e->pause_intent)) {
        if(bili_mpv_capture_state_get(e)==BILI_CAPTURE_BUSY) return -1;
        paused=bili_mpv_flag(e,"pause");
    }
    e->paused_step=0;
    return paused;
}
int bili_mpv_can_pool(bili_mpv *e) { return e && !e->load_inflight && !e->load_held && !e->pool_unsafe; }
void bili_mpv_retire(bili_mpv *e) {
    if(e && e->render && e->retire) e->retirement=e->retire(e->render,0);
}
void bili_mpv_checkout(bili_mpv *e) {
    if(e) e->lease=e->retirement;
}
void bili_mpv_release_load(bili_mpv *e) {
    if(!e) return;
    e->hold_next_load=0;
    if(e->load_held) { e->hook_continue(e->handle,e->held_hook); e->load_held=0; }
}
int bili_mpv_render_create(bili_mpv *e) {
    return bili_mpv_render_create_with_wakeup(e,NULL);
}
void bili_mpv_render_enable_wakeup(bili_mpv *e,int enabled) {
    if(e) atomic_store_explicit(&e->wake_enabled,enabled!=0,memory_order_relaxed);
}
int bili_mpv_render_create_with_wakeup(bili_mpv *e,dispatch_source_t wakeup) {
    if(!e) return MPV_ERROR_INVALID_PARAMETER;
    mpv_opengl_init_params gl = {gl_proc, e};
    mpv_render_param params[]={{MPV_RENDER_PARAM_API_TYPE,MPV_RENDER_API_TYPE_OPENGL},{MPV_RENDER_PARAM_OPENGL_INIT_PARAMS,&gl},{0,NULL}};
    active_engine=e;
    int result=e->render_create(&e->render,e->handle,params);
    active_engine=NULL;
    if(result>=0) {
        if(wakeup) dispatch_retain(wakeup);
        e->wakeup=wakeup;
        bili_mpv_render_enable_wakeup(e,0);
        e->render_set_update(e->render,render_updated,e);
    }
    return result;
}
int bili_mpv_render_pending(bili_mpv *e) {
    if(!e || !e->render || !atomic_exchange(&e->dirty,0)) return 0;
    return bili_mpv_render_requested(e);
}
int bili_mpv_render_requested(bili_mpv *e) {
    return e && e->render && (e->render_update(e->render) & MPV_RENDER_UPDATE_FRAME)!=0;
}
uint64_t bili_mpv_render_frame_flags(bili_mpv *e) {
    if(!e || !e->render) return 0;
    mpv_render_frame_info info={0};
    e->render_get_info(e->render,(mpv_render_param){MPV_RENDER_PARAM_NEXT_FRAME_INFO,&info});
    return info.flags;
}
int bili_mpv_consume_hidden(bili_mpv *e,int paced) {
    if(!e || !e->render || (paced!=0 && paced!=1)) return MPV_ERROR_INVALID_PARAMETER;
    if(!e->consume_hidden || atomic_load(&e->pause_intent)) return 0;
    return e->consume_hidden(e->render,paced);
}
static int read_capture(GLuint framebuffer,int width,int height,int floating,void *pixels) {
    int result=0;
    glBindFramebuffer(GL_READ_FRAMEBUFFER,framebuffer);
    glReadBuffer(GL_COLOR_ATTACHMENT0);
    glPixelStorei(GL_PACK_ALIGNMENT,1);
    // The caller allocated exactly one tightly packed image.
    GLint row=0, skip_rows=0, skip_pixels=0, pack_buffer=0;
    glGetIntegerv(GL_PACK_ROW_LENGTH,&row);
    glGetIntegerv(GL_PACK_SKIP_ROWS,&skip_rows);
    glGetIntegerv(GL_PACK_SKIP_PIXELS,&skip_pixels);
    glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING,&pack_buffer);
    if(row || skip_rows || skip_pixels || pack_buffer || glGetError()!=GL_NO_ERROR) {
        result=MPV_ERROR_GENERIC;
    } else {
        glReadPixels(0,0,width,height,GL_RGBA,floating?GL_FLOAT:GL_UNSIGNED_BYTE,pixels);
        if(glGetError()!=GL_NO_ERROR) result=MPV_ERROR_GENERIC;
    }
    return result;
}

static void free_offscreen(struct offscreen_target *target) {
    if(target->fbo) glDeleteFramebuffers(1,&target->fbo);
    if(target->color) glDeleteRenderbuffers(1,&target->color);
    *target=(struct offscreen_target){0};
}

// The normal target belongs to this render context for its lifetime. A requested
// screenshot replaces it for one tick only, at the requested size, without a
// second mpv render that could consume the next display-synced frame.
int bili_mpv_render_offscreen(bili_mpv *e,int floating,int width,int height,void *pixels) {
    int blocked;
    return bili_mpv_render_offscreen_checked(e,floating,width,height,pixels,1,&blocked);
}

static int offscreen_ready(bili_mpv *e,int have_slot,int *blocked) {
    uint64_t flags=bili_mpv_render_frame_flags(e);
    *blocked=(flags&MPV_RENDER_FRAME_INFO_BLOCK_VSYNC)!=0;
    if(have_slot==BILI_STARTUP_REDRAW)
        return flags==(MPV_RENDER_FRAME_INFO_PRESENT|MPV_RENDER_FRAME_INFO_REDRAW);
    if(have_slot==BILI_PAUSED_STARTUP)
        return atomic_load(&e->pause_intent) &&
            flags==(MPV_RENDER_FRAME_INFO_PRESENT|MPV_RENDER_FRAME_INFO_BLOCK_VSYNC);
    return (flags&MPV_RENDER_FRAME_INFO_PRESENT) && (have_slot || !*blocked);
}

int bili_mpv_render_offscreen_checked(bili_mpv *e,int floating,int width,int height,
                                     void *pixels,int have_slot,int *blocked) {
    if(!blocked) return MPV_ERROR_INVALID_PARAMETER;
    *blocked=0;
    if(!e || !e->render) return MPV_ERROR_INVALID_PARAMETER;
    if(!pixels) { width=160; height=90; }
    if(width<=0 || height<=0 || width>8192 || height>8192) return MPV_ERROR_INVALID_PARAMETER;
    if(!offscreen_ready(e,have_slot,blocked)) return 0;
    for(int i=0; glGetError()!=GL_NO_ERROR; i++)
        if(i>=16) return MPV_ERROR_GENERIC;
    GLint draw,read,renderbuffer,viewport[4],alignment,unit,texture;
    GLfloat clear[4];
    glGetFloatv(GL_COLOR_CLEAR_VALUE,clear);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING,&draw);
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING,&read);
    glGetIntegerv(GL_RENDERBUFFER_BINDING,&renderbuffer);
    glGetIntegerv(GL_VIEWPORT,viewport);
    glGetIntegerv(GL_PACK_ALIGNMENT,&alignment);
    glGetIntegerv(GL_ACTIVE_TEXTURE,&unit);
    glGetIntegerv(GL_TEXTURE_BINDING_2D,&texture);

    struct offscreen_target capture={0};
    struct offscreen_target *target=pixels?&capture:&e->offscreen;
    int result=MPV_ERROR_GENERIC;
    GLenum format=floating?GL_RGBA16F:GL_RGBA8;
    if(!target->fbo) {
        glGenFramebuffers(1,&target->fbo);
        glGenRenderbuffers(1,&target->color);
        if(!target->fbo || !target->color) goto done;
        glBindFramebuffer(GL_FRAMEBUFFER,target->fbo);
        glBindRenderbuffer(GL_RENDERBUFFER,target->color);
        glRenderbufferStorage(GL_RENDERBUFFER,format,width,height);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_RENDERBUFFER,target->color);
        if(glCheckFramebufferStatus(GL_FRAMEBUFFER)!=GL_FRAMEBUFFER_COMPLETE || glGetError()!=GL_NO_ERROR)
            goto done;
    } else {
        glBindFramebuffer(GL_FRAMEBUFFER,target->fbo);
    }
    glViewport(0,0,width,height);
    if(glGetError()!=GL_NO_ERROR) goto done;
    // Allocation may take time. Recheck before entering mpv, including REDRAW
    // and REPEAT frames, which can also carry still-frame state.
    if(!offscreen_ready(e,have_slot,blocked)) {
        result=0;
        goto done;
    }
    mpv_opengl_fbo fbo={(int)target->fbo,width,height,(int)format};
    int flip=0,block=0;
    mpv_render_param params[]={{MPV_RENDER_PARAM_OPENGL_FBO,&fbo},{MPV_RENDER_PARAM_FLIP_Y,&flip},
        {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME,&block},{0,NULL}};
    active_engine=e;
    result=e->render_render(e->render,params);
    active_engine=NULL;
    glFlush();
    if(glGetError()!=GL_NO_ERROR) result=MPV_ERROR_GENERIC;
    if(result>=0) {
        result=1;
        if(pixels && read_capture(target->fbo,width,height,floating,pixels)>=0) result=2;
    }
done:
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER,(GLuint)draw);
    glBindFramebuffer(GL_READ_FRAMEBUFFER,(GLuint)read);
    glBindRenderbuffer(GL_RENDERBUFFER,(GLuint)renderbuffer);
    glActiveTexture((GLenum)unit);
    glBindTexture(GL_TEXTURE_2D,(GLuint)texture);
    glPixelStorei(GL_PACK_ALIGNMENT,alignment);
    glViewport(viewport[0],viewport[1],viewport[2],viewport[3]);
    glClearColor(clear[0],clear[1],clear[2],clear[3]);
    if(pixels || result<0) free_offscreen(target);
    return result;
}

int bili_mpv_capture(bili_mpv *e,int width,int height,int floating,int current_frame,void *pixels) {
    int result=bili_mpv_capture_checked(e,width,height,floating,current_frame,NAN,pixels);
    return result>0 ? 0 : result<0 ? result : MPV_ERROR_GENERIC;
}

int bili_mpv_capture_checked(bili_mpv *e,int width,int height,int floating,int current_frame,
                             double expected_pts,void *pixels) {
    if(!e || !e->render || width<=0 || height<=0 || width>8192 || height>8192 || !pixels) return MPV_ERROR_INVALID_PARAMETER;
    // Discard errors left by earlier draws. Never publish a failed blit or readback.
    for(int i=0; glGetError()!=GL_NO_ERROR; i++)
        if(i>=16) return MPV_ERROR_GENERIC;
    GLint previous=0, previous_read=0, viewport[4], alignment=0, texture_binding=0;
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING,&previous);
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING,&previous_read);
    glGetIntegerv(GL_VIEWPORT,viewport);
    glGetIntegerv(GL_PACK_ALIGNMENT,&alignment);
    glGetIntegerv(GL_TEXTURE_BINDING_2D,&texture_binding);
    GLuint texture=0, framebuffer=0;
    glGenTextures(1,&texture);
    glBindTexture(GL_TEXTURE_2D,texture);
    glTexImage2D(GL_TEXTURE_2D,0,floating?GL_RGBA16F:GL_RGBA8,width,height,0,GL_RGBA,floating?GL_FLOAT:GL_UNSIGNED_BYTE,NULL);
    glGenFramebuffers(1,&framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER,framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,texture,0);
    int result=MPV_ERROR_GENERIC;
    if(glCheckFramebufferStatus(GL_FRAMEBUFFER)==GL_FRAMEBUFFER_COMPLETE && glGetError()==GL_NO_ERROR) {
        glViewport(0,0,width,height);
        if(current_frame) {
            // During display-sync, a second mpv render would consume the next BLOCK_VSYNC
            // frame early. Copy the frame just drawn in CA's still-valid target instead.
            glBindFramebuffer(GL_READ_FRAMEBUFFER,(GLuint)previous);
            glReadBuffer(previous?GL_COLOR_ATTACHMENT0:GL_BACK);
            glBlitFramebuffer(viewport[0],viewport[1]+viewport[3],viewport[0]+viewport[2],viewport[1],
              0,0,width,height,GL_COLOR_BUFFER_BIT,GL_LINEAR);
            result=1;
        } else if(bili_mpv_render_frame_flags(e)&MPV_RENDER_FRAME_INFO_PRESENT) {
            result=0;
        } else {
            // Not flipped: in a texture-backed framebuffer mpv writes the top row first.
            // Never wait for another target time or take an already queued frame.
            // An idle draw follows this readback with a screen render in case one races us.
            mpv_opengl_fbo fbo={(int)framebuffer,width,height,floating?GL_RGBA16F:GL_RGBA8};
            int flip=0, block=0;
            mpv_render_param params[]={{MPV_RENDER_PARAM_OPENGL_FBO,&fbo},{MPV_RENDER_PARAM_FLIP_Y,&flip},
              {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME,&block},{0,NULL}};
            active_engine=e;
            if(e->render_current) {
                result=e->render_current(e->render,params,expected_pts);
            } else {
                // Older libraries only have the best-effort public flags guard.
                result=e->render_render(e->render,params);
                if(result>=0) result=1;
            }
            active_engine=NULL;
        }
        if(result>0) result=read_capture(framebuffer,width,height,floating,pixels)<0 ? MPV_ERROR_GENERIC : 1;
    }
    glPixelStorei(GL_PACK_ALIGNMENT,alignment);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER,(GLuint)previous);
    glBindFramebuffer(GL_READ_FRAMEBUFFER,(GLuint)previous_read);
    glBindTexture(GL_TEXTURE_2D,(GLuint)texture_binding);
    glViewport(viewport[0],viewport[1],viewport[2],viewport[3]);
    glDeleteFramebuffers(1,&framebuffer);
    glDeleteTextures(1,&texture);
    return result;
}

int bili_mpv_render(bili_mpv *e,int floating) {
    if(!e || !e->render) return MPV_ERROR_INVALID_PARAMETER;
    GLint viewport[4], framebuffer=0;
    glGetIntegerv(GL_VIEWPORT,viewport);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING,&framebuffer);
    if(viewport[2]<=0 || viewport[3]<=0) return 0;
    mpv_opengl_fbo fbo={framebuffer,viewport[2],viewport[3],floating?GL_RGBA16F:GL_RGBA8};
    int flip=1;
    // Audio frames are already due (video-timing-offset=0); display-sync is host-vsync paced.
    // Disable waiting unconditionally: a BLOCK_VSYNC frame can arrive between get_info and
    // render, and must never introduce a wait while CGL/CA locks are held.
    int block=0;
    mpv_render_param params[]={{MPV_RENDER_PARAM_OPENGL_FBO,&fbo},{MPV_RENDER_PARAM_FLIP_Y,&flip},
      {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME,&block},{0,NULL}};
    active_engine=e;
    int result=e->render_render(e->render,params);
    active_engine=NULL;
    if(result>=0) {
        e->frames++; if(!pthread_main_np()) e->background_frames++;
        e->width=viewport[2]; e->height=viewport[3]; e->fbo=framebuffer;
        glBindFramebuffer(GL_FRAMEBUFFER,framebuffer);
        GLenum attachment=framebuffer?GL_COLOR_ATTACHMENT0:GL_BACK_LEFT;
        glGetFramebufferAttachmentParameteriv(GL_DRAW_FRAMEBUFFER,attachment,GL_FRAMEBUFFER_ATTACHMENT_COMPONENT_TYPE,&e->component_type);
        glGetFramebufferAttachmentParameteriv(GL_DRAW_FRAMEBUFFER,attachment,GL_FRAMEBUFFER_ATTACHMENT_RED_SIZE,&e->red_bits);
        const char *capture=getenv("MANPING_CAPTURE_PATH");
        if(e->diagnostics && capture && !e->capture_done && e->frames>=30) {
            e->capture_done=1;
            size_t count=(size_t)viewport[2]*viewport[3]*3;
            float *pixels=malloc(count*sizeof(float));
            if(pixels) {
                glReadBuffer(framebuffer?GL_COLOR_ATTACHMENT0:GL_BACK);
                glReadPixels(0,0,viewport[2],viewport[3],GL_RGB,GL_FLOAT,pixels);
                FILE *file=fopen(capture,"wb");
                if(file) { fprintf(file,"PF\n%d %d\n-1.0\n",viewport[2],viewport[3]); fwrite(pixels,sizeof(float),count,file); fclose(file); }
                free(pixels);
            }
        }
        // Bounded diagnostic samples only; production rendering never reads pixels back.
        if(e->diagnostics && (e->frames==10 || e->frames%30==0)) {
            e->peak=0; e->sample_frame=(int)e->frames;
            e->sample_target_peak=atomic_load(&e->target_peak);
            e->sample_hash=1469598103934665603ULL;
            float sample[4]={0};
            glReadBuffer(framebuffer?GL_COLOR_ATTACHMENT0:GL_BACK);
            for(int y=1;y<8;y++) for(int x=1;x<8;x++) {
                glReadPixels(viewport[2]*x/8,viewport[3]*y/8,1,1,GL_RGBA,GL_FLOAT,sample);
                for(int c=0;c<3;c++) {
                    if(sample[c]>e->peak) e->peak=sample[c];
                    int quantized=(int)(sample[c]*4096);
                    e->sample_hash=(e->sample_hash^(unsigned int)quantized)*1099511628211ULL;
                }
            }
        }
    }
    return result<0?result:1;
}
void bili_mpv_render_stats(bili_mpv *e,char *buffer,size_t capacity) {
    snprintf(buffer,capacity,"frames=%lu backgroundFrames=%lu fbo=%d size=%dx%d componentType=0x%x redBits=%d sampledPeak=%g sampleHash=%llx sampleFrame=%d sampleTargetNits=%d shaderLinks=%d linkFailures=%d maxActiveAttributes=%d",e->frames,e->background_frames,e->fbo,e->width,e->height,e->component_type,e->red_bits,e->peak,e->sample_hash,e->sample_frame,e->sample_target_peak,e->shader_links,e->shader_link_failures,e->max_active_attributes);
}
void bili_mpv_render_destroy(bili_mpv *e) {
    if(e && e->render) {
        // vo_libmpv serializes both registration and callback invocation under
        // update_lock. No callback can still be merging data after this returns.
        e->render_set_update(e->render,NULL,NULL);
        if(e->wakeup) {
            dispatch_source_cancel(e->wakeup);
            dispatch_release(e->wakeup);
            e->wakeup=NULL;
        }
        e->render_free(e->render); e->render=NULL;
        free_offscreen(&e->offscreen);
    }
}
void bili_mpv_destroy(bili_mpv *e) {
    if(!e) return;
    // The caller makes the original OpenGL context current before freeing render state.
    bili_mpv_render_destroy(e);
    if(e->handle && e->terminate_destroy) e->terminate_destroy(e->handle);
    if(e->library) dlclose(e->library);
    free(e);
}
static void begin_load(bili_mpv *e,const mpv_node *result) {
    e->paused_step=0;
    e->video_stage=BILI_VIDEO_OPENING;
    e->load_inflight=1; e->load_hook_seen=0; e->load_entry=-1;
    // Prefer the ID returned by loadfile itself. Older versions only expose it
    // through the playlist, which replace reduces to the new entry.
    if(result && result->format==MPV_FORMAT_NODE_MAP) {
        mpv_node_list *map=result->u.list;
        for(int i=0;i<map->num;i++) {
            if(!strcmp(map->keys[i],"playlist_entry_id") && map->values[i].format==MPV_FORMAT_INT64)
                e->load_entry=map->values[i].u.int64;
        }
    }
    if(e->load_entry<0 && e->get_property(e->handle,"playlist/0/id",MPV_FORMAT_INT64,&e->load_entry)<0)
        e->load_entry=-1;
}
static void interrupt_load(bili_mpv *e) {
    e->paused_step=0;
    e->video_stage=BILI_VIDEO_IDLE;
    if(!e->load_inflight) return;
    // stop can precede START_FILE and then there is no matching END_FILE.
    e->load_inflight=0; e->pool_unsafe=1;
}
int bili_mpv_load(bili_mpv *e,const char *video,const char *audio,double start,int paused) {
    char start_text[64]; snprintf(start_text,sizeof(start_text),"%.6f",start);
    // The node map preserves commas; -append treats the entire URL as one path
    // (unlike audio-files, which splits colons). These are file-local options.
    char *keys[]={"start","pause","audio-files-append"};
    mpv_node values[3]={{.u.string=start_text,.format=MPV_FORMAT_STRING},
      {.u.string=paused?"yes":"no",.format=MPV_FORMAT_STRING},
      {.u.string=(char *)audio,.format=MPV_FORMAT_STRING}};
    mpv_node_list options={audio?3:2,values,keys};
    mpv_node args[5]={ {.u.string="loadfile",.format=MPV_FORMAT_STRING},
      {.u.string=(char *)video,.format=MPV_FORMAT_STRING},
      {.u.string="replace",.format=MPV_FORMAT_STRING},
      {.u.int64=-1,.format=MPV_FORMAT_INT64},
      {.u.list=&options,.format=MPV_FORMAT_NODE_MAP}};
    mpv_node_list list={5,args,NULL}; mpv_node command={.u.list=&list,.format=MPV_FORMAT_NODE_ARRAY};
    mpv_node result={0}; int status=e->command_node(e->handle,&command,&result);
    if(status>=0) begin_load(e,&result);
    else e->video_stage=BILI_VIDEO_IDLE;
    e->free_node_contents(&result);
    return status;
}
int bili_mpv_command(bili_mpv *e,const char *const *args) {
    if(!e) return MPV_ERROR_INVALID_PARAMETER;
    int status=e->command(e->handle,args);
    if(status>=0 && args && args[0]) {
        if(!strcmp(args[0],"frame-step")) e->paused_step=atomic_load(&e->pause_intent);
        if(!strcmp(args[0],"seek") || !strcmp(args[0],"frame-back-step")) e->paused_step=0;
        if(!strcmp(args[0],"stop")) interrupt_load(e);
        if(!strcmp(args[0],"loadfile") && args[1] && (!args[2] || !strcmp(args[2],"replace"))) begin_load(e,NULL);
    }
    return status;
}
int bili_mpv_set(bili_mpv *e,const char *name,const char *value) {
    if(!e) return MPV_ERROR_INVALID_PARAMETER;
    int result=e->set_property_string(e->handle,name,value);
    if(!strcmp(name,"pause")) e->paused_step=0;
    if(result>=0 && strcmp(name,"target-peak")==0) atomic_store(&e->target_peak,atoi(value));
    return result;
}
int bili_mpv_number_checked(bili_mpv *e,const char *name,double *value) { return e?e->get_property(e->handle,name,MPV_FORMAT_DOUBLE,value):MPV_ERROR_INVALID_PARAMETER; }
uint64_t bili_process_resident_bytes(void) {
    mach_task_basic_info_data_t info; mach_msg_type_number_t count=MACH_TASK_BASIC_INFO_COUNT;
    return task_info(mach_task_self(),MACH_TASK_BASIC_INFO,(task_info_t)&info,&count)==KERN_SUCCESS?info.resident_size:0;
}
double bili_mpv_number(bili_mpv *e,const char *name) { double value=0;if(e) e->get_property(e->handle,name,MPV_FORMAT_DOUBLE,&value);return value; }
int bili_mpv_flag(bili_mpv *e,const char *name) { int value=0;if(e) e->get_property(e->handle,name,MPV_FORMAT_FLAG,&value);return value; }
int bili_mpv_string(bili_mpv *e,const char *name,char *buffer,size_t capacity) {
    if(!e) return -1;
    char *value=e->get_property_string(e->handle,name);if(!value) return -1;
    snprintf(buffer,capacity,"%s",value);e->free(value);return 0;
}
int bili_mpv_event(bili_mpv *e,char *buffer,size_t capacity) {
    if(!e) return 0;
    mpv_event *event=e->wait_event(e->handle,0);
    if(event->event_id==MPV_EVENT_NONE) return 0;
    if(event->event_id==MPV_EVENT_HOOK) {
        mpv_event_hook *hook=event->data;
        int status=0;
        if(event->reply_userdata==2 && e->hold_next_load) {
            e->hold_next_load=0; e->held_hook=hook->id; e->load_held=1;
        } else {
            if(event->reply_userdata==1)
                status=e->set_property_string(e->handle,"pause",atomic_load(&e->pause_intent)?"yes":"no");
            // Fail closed instead of starting audio with an unconfirmed pause intent.
            if(status<0) bili_mpv_command(e,(const char *const[]){"stop",NULL});
            // Only a parked, live render context can have a lease. It stays
            // pinned until this worker drains. Arm before continuing the hook
            // so even a paused first frame is eligible. A concurrent retire
            // invalidates this lease under the same VO handoff lock.
            if(event->reply_userdata==1 && status>=0 && e->lease && e->load_inflight &&
               e->load_entry>=0 && e->event_entry==e->load_entry) {
                e->retire(e->render,e->lease);
                e->lease=0;
            }
            int continued=e->hook_continue(e->handle,hook->id);
            if(continued<0) {
                e->pool_unsafe=1;
                if(status>=0) status=continued;
                bili_mpv_command(e,(const char *const[]){"stop",NULL});
            } else if(event->reply_userdata==1 && status>=0) {
                e->load_hook_seen=1;
                if(e->load_inflight && (e->load_entry<0 || e->event_entry<0 || e->load_entry==e->event_entry))
                    e->video_stage=BILI_VIDEO_PRESENTING;
            }
        }
        if(status<0) snprintf(buffer,capacity,"end-file: Playback intent hook failed: %s",e->error_string(status));
        else snprintf(buffer,capacity,"event:%d",event->event_id);
    }
    else if(event->event_id==MPV_EVENT_END_FILE) {
        mpv_event_end_file *end=event->data;
        int identified=e->load_entry>=0 && e->event_entry>=0;
        if(e->load_inflight && (identified ? e->event_entry==e->load_entry :
            (e->load_hook_seen && end->reason!=MPV_END_FILE_REASON_STOP) || bili_mpv_flag(e,"idle-active"))) {
            if(end->reason==MPV_END_FILE_REASON_REDIRECT) {
                e->load_entry=-1;
                e->video_stage=BILI_VIDEO_OPENING;
            }
            else interrupt_load(e);
        }
        if(!e->load_inflight) e->video_stage=BILI_VIDEO_IDLE;
        e->event_entry=-1; e->load_hook_seen=0;
        snprintf(buffer,capacity,"end-file: %s",e->error_string(end->error));
    }
    else if(event->event_id==MPV_EVENT_LOG_MESSAGE) { mpv_event_log_message *log=event->data;snprintf(buffer,capacity,"%s: %s",log->prefix,log->text); }
    else {
        if(event->event_id==MPV_EVENT_START_FILE) {
            e->event_entry=event->data ? ((mpv_event_start_file *)event->data)->playlist_entry_id : -1;
            e->load_hook_seen=0;
        }
        if(event->event_id==MPV_EVENT_FILE_LOADED) {
            e->loaded_files++;
            // A delayed FILE_LOADED from before replace has no on_load hook
            // since begin_load. Without IDs, require that hook and never pool.
            int identified=e->load_entry>=0 && e->event_entry>=0;
            if(e->load_inflight && e->load_hook_seen && (!identified || e->event_entry==e->load_entry)) {
                e->load_inflight=0; e->pool_unsafe=!identified;
            }
        }
        if(event->event_id==MPV_EVENT_PLAYBACK_RESTART && !e->load_inflight &&
           e->load_hook_seen && e->video_stage==BILI_VIDEO_PRESENTING)
            e->video_stage=BILI_VIDEO_READY;
        snprintf(buffer,capacity,"event:%d",event->event_id);
    }
    return (int)event->event_id;
}
void bili_md5(const void *bytes,unsigned long length,unsigned char output[16]) { CC_MD5(bytes,(CC_LONG)length,output); }

void bili_mpv_log_level(bili_mpv *e,const char *level) {if(e) e->request_log_messages(e->handle,level);}
void bili_mpv_report_swap(bili_mpv *e) {if(e && e->render) e->render_report_swap(e->render);}
int bili_mpv_passes(bili_mpv *e,char *buffer,size_t capacity) {
    if(!e || !capacity) return -1;
    mpv_node root={0};buffer[0]=0;
    int status=e->get_property(e->handle,"vo-passes",MPV_FORMAT_NODE,&root);
    if(status<0) return status;
    size_t used=0;
    if(root.format==MPV_FORMAT_NODE_MAP) {
        for(int i=0;i<root.u.list->num;i++) {
            mpv_node *group=&root.u.list->values[i];
            if(group->format!=MPV_FORMAT_NODE_ARRAY) continue;
            for(int j=0;j<group->u.list->num;j++) {
                mpv_node *pass=&group->u.list->values[j];
                if(pass->format!=MPV_FORMAT_NODE_MAP) continue;
                for(int k=0;k<pass->u.list->num;k++) {
                    mpv_node *value=&pass->u.list->values[k];
                    if(strcmp(pass->u.list->keys[k],"desc")==0 && value->format==MPV_FORMAT_STRING && used<capacity-1) {
                        int n=snprintf(buffer+used,capacity-used,"%s\n",value->u.string);
                        if(n>0) used+= (size_t)n<capacity-used?(size_t)n:capacity-used-1;
                    }
                }
            }
        }
    }
    e->free_node_contents(&root);return 0;
}
