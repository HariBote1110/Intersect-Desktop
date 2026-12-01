/*
 * vshim: loads virglrenderer, libEGL and libGLESv2 from a prefix with dlopen and
 * resolves every entry point with dlsym. The EGL setup and the version 4 callbacks
 * follow vmm_research/tools/virgl-probe/probe.c, which runs on this Mac.
 */

#include "cvirgl_shim.h"

#include <dlfcn.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* The scanout handles (virgl_renderer_create_handle_for_scanout) are behind the unstable
 * API guard in the vendored header. */
#define VIRGL_RENDERER_UNSTABLE_APIS 1

#include <virgl/virglrenderer.h>

/* EGL 1.5 and ANGLE constants (EGL_EXT_device_query, EGL_ANGLE_device_metal). */
#define VSHIM_EGL_FALSE 0u
#define VSHIM_EGL_NONE 0x3038
#define VSHIM_EGL_SURFACE_TYPE 0x3033
#define VSHIM_EGL_WINDOW_BIT 0x0004
#define VSHIM_EGL_RENDERABLE_TYPE 0x3040
#define VSHIM_EGL_OPENGL_ES3_BIT 0x0040
#define VSHIM_EGL_RED_SIZE 0x3024
#define VSHIM_EGL_GREEN_SIZE 0x3023
#define VSHIM_EGL_BLUE_SIZE 0x3022
#define VSHIM_EGL_ALPHA_SIZE 0x3021
#define VSHIM_EGL_CONTEXT_CLIENT_VERSION 0x3098
#define VSHIM_EGL_OPENGL_ES_API 0x30A0
#define VSHIM_EGL_EXTENSIONS 0x3055
#define VSHIM_EGL_VENDOR 0x3053
#define VSHIM_EGL_DEVICE_EXT 0x322C
#define VSHIM_EGL_METAL_DEVICE_ANGLE 0x34A6
#define VSHIM_EGL_CONTEXT_OPENGL_DEBUG 0x31B0
#define VSHIM_EGL_TRUE 1

typedef void *(*fn_egl_get_display)(void *);
typedef uint32_t (*fn_egl_initialize)(void *, int32_t *, int32_t *);
typedef uint32_t (*fn_egl_bind_api)(uint32_t);
typedef uint32_t (*fn_egl_choose_config)(void *, const int32_t *, void **, int32_t, int32_t *);
typedef void *(*fn_egl_create_context)(void *, void *, void *, const int32_t *);
typedef uint32_t (*fn_egl_destroy_context)(void *, void *);
typedef uint32_t (*fn_egl_make_current)(void *, void *, void *, void *);
typedef const char *(*fn_egl_query_string)(void *, int32_t);
typedef int32_t (*fn_egl_get_error)(void);
typedef uint32_t (*fn_egl_terminate)(void *);
typedef void *(*fn_egl_get_proc_address)(const char *);
typedef uint32_t (*fn_egl_query_display_attrib)(void *, int32_t, intptr_t *);
typedef uint32_t (*fn_egl_query_device_attrib)(void *, int32_t, intptr_t *);

typedef int (*fn_vr_init)(void *, int, struct virgl_renderer_callbacks *);
typedef void (*fn_vr_cleanup)(void *);
typedef void (*fn_vr_get_cap_set)(uint32_t, uint32_t *, uint32_t *);
typedef void (*fn_vr_fill_caps)(uint32_t, uint32_t, void *);
typedef int (*fn_vr_context_create)(uint32_t, uint32_t, const char *);
typedef int (*fn_vr_context_create_with_flags)(uint32_t, uint32_t, uint32_t, const char *);
typedef void (*fn_vr_context_destroy)(uint32_t);
typedef void (*fn_vr_ctx_attach)(int, int);
typedef int (*fn_vr_resource_create)(struct virgl_renderer_resource_create_args *, struct iovec *, uint32_t);
typedef void (*fn_vr_resource_unref)(uint32_t);
typedef int (*fn_vr_resource_attach_iov)(int, struct iovec *, int);
typedef void (*fn_vr_resource_detach_iov)(int, struct iovec **, int *);
typedef int (*fn_vr_transfer_iov)(uint32_t, uint32_t, uint32_t, uint32_t, uint32_t,
                                  struct virgl_box *, uint64_t, struct iovec *, uint32_t);
typedef int (*fn_vr_submit_cmd)(void *, int, int);
typedef int (*fn_vr_resource_create_blob)(const struct virgl_renderer_resource_create_blob_args *);
typedef int (*fn_vr_resource_map)(uint32_t, void **, uint64_t *);
typedef int (*fn_vr_resource_unmap)(uint32_t);
typedef int (*fn_vr_resource_get_map_info)(uint32_t, uint32_t *);
typedef int (*fn_vr_create_fence)(int, uint32_t);
typedef int (*fn_vr_context_create_fence)(uint32_t, uint32_t, uint32_t, uint64_t);
typedef void (*fn_vr_poll)(void);
typedef int (*fn_vr_context_get_poll_fd)(uint32_t);
typedef int (*fn_vr_resource_get_info_ext)(int, struct virgl_renderer_resource_info_ext *);
typedef enum virgl_renderer_native_handle_type (*fn_vr_create_handle_for_scanout)(
    uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, virgl_renderer_native_handle *);
typedef void (*fn_vr_release_handle_for_scanout)(enum virgl_renderer_native_handle_type,
                                                 virgl_renderer_native_handle);

/* GL entry points, resolved from libGLESv2 for the SECANT_GPU3D_TRACE probe only. */
typedef uint32_t (*fn_gl_get_error)(void);
typedef void (*fn_gl_get_integerv)(uint32_t, int32_t *);
typedef void (*fn_gl_enable)(uint32_t);
typedef void (*fn_gl_debug_message_callback)(void *, const void *);
typedef void (*fn_gl_finish)(void);
typedef const char *(*fn_egl_query_device_string)(void *, int32_t);

/* One scanout handle (virgl_renderer_create_handle_for_scanout), with the type
 * virglrenderer gave it: the release needs the type. */
struct scanout_handle {
    virgl_renderer_native_handle handle;
    enum virgl_renderer_native_handle_type type;
};

struct vshim {
    void *gles;
    void *egl;
    void *virgl;

    fn_egl_get_display egl_get_display;
    fn_egl_initialize egl_initialize;
    fn_egl_bind_api egl_bind_api;
    fn_egl_choose_config egl_choose_config;
    fn_egl_create_context egl_create_context;
    fn_egl_destroy_context egl_destroy_context;
    fn_egl_make_current egl_make_current;
    fn_egl_query_string egl_query_string;
    fn_egl_get_error egl_get_error;
    fn_egl_terminate egl_terminate;
    fn_egl_get_proc_address egl_get_proc_address;
    fn_egl_query_device_string egl_query_device_string;

    fn_vr_init vr_init;
    fn_vr_cleanup vr_cleanup;
    fn_vr_get_cap_set vr_get_cap_set;
    fn_vr_fill_caps vr_fill_caps;
    fn_vr_context_create vr_context_create;
    fn_vr_context_create_with_flags vr_context_create_with_flags;
    fn_vr_context_destroy vr_context_destroy;
    fn_vr_ctx_attach vr_ctx_attach_resource;
    fn_vr_ctx_attach vr_ctx_detach_resource;
    fn_vr_resource_create vr_resource_create;
    fn_vr_resource_unref vr_resource_unref;
    fn_vr_resource_attach_iov vr_resource_attach_iov;
    fn_vr_resource_detach_iov vr_resource_detach_iov;
    fn_vr_transfer_iov vr_transfer_write_iov;
    fn_vr_transfer_iov vr_transfer_read_iov;
    fn_vr_submit_cmd vr_submit_cmd;
    fn_vr_resource_create_blob vr_resource_create_blob;
    fn_vr_resource_map vr_resource_map;
    fn_vr_resource_unmap vr_resource_unmap;
    fn_vr_resource_get_map_info vr_resource_get_map_info;
    fn_vr_create_fence vr_create_fence;
    fn_vr_context_create_fence vr_context_create_fence;
    fn_vr_poll vr_poll;
    fn_vr_context_get_poll_fd vr_context_get_poll_fd;
    fn_vr_resource_get_info_ext vr_resource_get_info_ext;
    fn_vr_create_handle_for_scanout vr_create_handle_for_scanout;
    fn_vr_release_handle_for_scanout vr_release_handle_for_scanout;
    fn_gl_finish gl_finish;

    /* SECANT_GPU3D_TRACE: GL state probe run at each readback (see probe_gl_state). */
    fn_gl_get_error gl_get_error;
    fn_gl_get_integerv gl_get_integerv;
    fn_gl_enable gl_enable;
    fn_gl_debug_message_callback gl_debug_message_callback;
    int trace;
    int probe_pending;
    int probe_ran;

    void *dpy;
    void *cfg;
    void *main_ctx;
    int native_device;
    void *metal_device;
    int initialized;
    char lib_dir[PATH_MAX];
    struct virgl_renderer_callbacks callbacks;

    vshim_fence_cb fence_cb;
    void *fence_user;

    /* The scanout handles made for blobs, with the type virglrenderer gave them: the release
     * needs the type, and the handle pointer is the key. Only the GPU thread uses it. */
    struct scanout_handle scanout_handles[16];
    int scanout_handle_count;
};

static void set_error(char *error, size_t error_len, const char *format, ...)
{
    if (error == NULL || error_len == 0) {
        return;
    }
    va_list ap;
    va_start(ap, format);
    vsnprintf(error, error_len, format, ap);
    va_end(ap);
}

static void set_env_if_unset(const char *name, const char *value)
{
    if (getenv(name) == NULL) {
        setenv(name, value, 1);
    }
}

/*
 * ANGLE's libEGL loads libGLESv2 through the relative name "GLESv2.framework/...",
 * which is looked up in the current directory. So the shim runs its EGL and renderer
 * calls from the prefix's lib directory and then returns to the caller's directory.
 */
static int enter_dir(const char *dir, int *saved_fd)
{
    *saved_fd = open(".", O_RDONLY | O_DIRECTORY);
    if (*saved_fd < 0) {
        return -1;
    }
    if (chdir(dir) != 0) {
        close(*saved_fd);
        *saved_fd = -1;
        return -1;
    }
    return 0;
}

static void leave_dir(int saved_fd)
{
    if (saved_fd >= 0) {
        /* A failed fchdir cannot be reported from a cleanup path; the descriptor is still closed. */
        (void)fchdir(saved_fd);
        close(saved_fd);
    }
}

/* Scoped entry into the lib directory: restored when the enclosing function returns. */
typedef struct dir_guard {
    int saved_fd;
} dir_guard_t;

static void dir_guard_leave(dir_guard_t *guard)
{
    leave_dir(guard->saved_fd);
    guard->saved_fd = -1;
}

static dir_guard_t dir_guard_enter(const char *dir)
{
    dir_guard_t guard = { -1 };
    if (enter_dir(dir, &guard.saved_fd) != 0) {
        guard.saved_fd = -1;
    }
    return guard;
}

#define IN_LIB_DIR(v) \
    dir_guard_t dir_guard __attribute__((cleanup(dir_guard_leave))) = dir_guard_enter((v)->lib_dir)

static int load_library(const char *path, void **handle, char *error, size_t error_len)
{
    *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (*handle == NULL) {
        set_error(error, error_len, "dlopen %s: %s", path, dlerror());
        return -1;
    }
    return 0;
}

#define RESOLVE(handle, field, name)                                                  \
    do {                                                                              \
        v->field = (__typeof__(v->field))dlsym(handle, name);                         \
        if (v->field == NULL) {                                                       \
            set_error(error, error_len, "dlsym %s: %s", name, dlerror());             \
            return -1;                                                                \
        }                                                                             \
    } while (0)

static int resolve_symbols(struct vshim *v, char *error, size_t error_len)
{
    RESOLVE(v->egl, egl_get_display, "eglGetDisplay");
    RESOLVE(v->egl, egl_initialize, "eglInitialize");
    RESOLVE(v->egl, egl_bind_api, "eglBindAPI");
    RESOLVE(v->egl, egl_choose_config, "eglChooseConfig");
    RESOLVE(v->egl, egl_create_context, "eglCreateContext");
    RESOLVE(v->egl, egl_destroy_context, "eglDestroyContext");
    RESOLVE(v->egl, egl_make_current, "eglMakeCurrent");
    RESOLVE(v->egl, egl_query_string, "eglQueryString");
    RESOLVE(v->egl, egl_get_error, "eglGetError");
    RESOLVE(v->egl, egl_terminate, "eglTerminate");
    RESOLVE(v->egl, egl_get_proc_address, "eglGetProcAddress");

    RESOLVE(v->virgl, vr_init, "virgl_renderer_init");
    RESOLVE(v->virgl, vr_cleanup, "virgl_renderer_cleanup");
    RESOLVE(v->virgl, vr_get_cap_set, "virgl_renderer_get_cap_set");
    RESOLVE(v->virgl, vr_fill_caps, "virgl_renderer_fill_caps");
    RESOLVE(v->virgl, vr_context_create, "virgl_renderer_context_create");
    RESOLVE(v->virgl, vr_context_create_with_flags, "virgl_renderer_context_create_with_flags");
    RESOLVE(v->virgl, vr_context_destroy, "virgl_renderer_context_destroy");
    RESOLVE(v->virgl, vr_ctx_attach_resource, "virgl_renderer_ctx_attach_resource");
    RESOLVE(v->virgl, vr_ctx_detach_resource, "virgl_renderer_ctx_detach_resource");
    RESOLVE(v->virgl, vr_resource_create, "virgl_renderer_resource_create");
    RESOLVE(v->virgl, vr_resource_unref, "virgl_renderer_resource_unref");
    RESOLVE(v->virgl, vr_resource_attach_iov, "virgl_renderer_resource_attach_iov");
    RESOLVE(v->virgl, vr_resource_detach_iov, "virgl_renderer_resource_detach_iov");
    RESOLVE(v->virgl, vr_transfer_write_iov, "virgl_renderer_transfer_write_iov");
    RESOLVE(v->virgl, vr_transfer_read_iov, "virgl_renderer_transfer_read_iov");
    RESOLVE(v->virgl, vr_submit_cmd, "virgl_renderer_submit_cmd");
    RESOLVE(v->virgl, vr_resource_create_blob, "virgl_renderer_resource_create_blob");
    RESOLVE(v->virgl, vr_resource_map, "virgl_renderer_resource_map");
    RESOLVE(v->virgl, vr_resource_unmap, "virgl_renderer_resource_unmap");
    RESOLVE(v->virgl, vr_resource_get_map_info, "virgl_renderer_resource_get_map_info");
    RESOLVE(v->virgl, vr_create_fence, "virgl_renderer_create_fence");
    RESOLVE(v->virgl, vr_context_create_fence, "virgl_renderer_context_create_fence");
    RESOLVE(v->virgl, vr_poll, "virgl_renderer_poll");
    RESOLVE(v->virgl, vr_context_get_poll_fd, "virgl_renderer_context_get_poll_fd");
    RESOLVE(v->virgl, vr_resource_get_info_ext, "virgl_renderer_resource_get_info_ext");
    RESOLVE(v->virgl, vr_create_handle_for_scanout, "virgl_renderer_create_handle_for_scanout");
    RESOLVE(v->virgl, vr_release_handle_for_scanout, "virgl_renderer_release_handle_for_scanout");
    return 0;
}

/*
 * EGL_EXT_device_query and EGL_ANGLE_device_metal are looked up the way vrend's
 * virgl_egl_metal_init does it: EGL_EXT_device_query is a client extension (listed for
 * EGL_NO_DISPLAY), the device's extension string is read with eglQueryDeviceStringEXT, and
 * EGL_METAL_DEVICE_ANGLE is read from the device.
 */
static int has_client_extension(struct vshim *v, const char *name)
{
    const char *list = v->egl_query_string(NULL, VSHIM_EGL_EXTENSIONS);
    return list != NULL && strstr(list, name) != NULL;
}

static int device_has_extension(struct vshim *v, void *device, const char *name)
{
    if (v->egl_query_device_string == NULL) {
        return 0;
    }
    const char *list = v->egl_query_device_string(device, VSHIM_EGL_EXTENSIONS);
    return list != NULL && strstr(list, name) != NULL;
}

/* The MTLDevice behind the display, or NULL when ANGLE does not expose one. */
static void *query_metal_device(struct vshim *v)
{
    if (!has_client_extension(v, "EGL_EXT_device_query")) {
        return NULL;
    }
    fn_egl_query_display_attrib q_display =
        (fn_egl_query_display_attrib)v->egl_get_proc_address("eglQueryDisplayAttribEXT");
    fn_egl_query_device_attrib q_device =
        (fn_egl_query_device_attrib)v->egl_get_proc_address("eglQueryDeviceAttribEXT");
    v->egl_query_device_string =
        (fn_egl_query_device_string)v->egl_get_proc_address("eglQueryDeviceStringEXT");
    if (q_display == NULL || q_device == NULL) {
        return NULL;
    }
    intptr_t device = 0, metal_device = 0;
    if (!q_display(v->dpy, VSHIM_EGL_DEVICE_EXT, &device) || device == 0) {
        return NULL;
    }
    if (!device_has_extension(v, (void *)device, "EGL_ANGLE_device_metal")) {
        return NULL;
    }
    if (!q_device((void *)device, VSHIM_EGL_METAL_DEVICE_ANGLE, &metal_device)) {
        return NULL;
    }
    return (void *)metal_device;
}

/*
 * The context attributes. With tracing on, the context is a debug context, so ANGLE reports
 * the reason for each GL error through KHR_debug (see cb_gl_debug). Otherwise it is the plain one.
 */
static const int32_t *context_attributes(const struct vshim *v, int32_t client)
{
    static int32_t plain[3];
    static int32_t debug[5];
    if (v->trace) {
        debug[0] = VSHIM_EGL_CONTEXT_CLIENT_VERSION;
        debug[1] = client;
        debug[2] = VSHIM_EGL_CONTEXT_OPENGL_DEBUG;
        debug[3] = VSHIM_EGL_TRUE;
        debug[4] = VSHIM_EGL_NONE;
        return debug;
    }
    plain[0] = VSHIM_EGL_CONTEXT_CLIENT_VERSION;
    plain[1] = client;
    plain[2] = VSHIM_EGL_NONE;
    return plain;
}

static int start_egl(struct vshim *v, char *error, size_t error_len)
{
    /*
     * EGL_DEFAULT_DISPLAY is ANGLE's OpenGL (CGL) platform on macOS, whose device has no
     * EGL_ANGLE_device_metal. ANGLE picks the Metal platform from this variable when it is set,
     * and that device exposes EGL_METAL_DEVICE_ANGLE. A value already set in the environment wins.
     */
    setenv("ANGLE_DEFAULT_PLATFORM", "metal", 0);
    v->dpy = v->egl_get_display(NULL);
    if (v->dpy == NULL) {
        set_error(error, error_len, "eglGetDisplay(EGL_DEFAULT_DISPLAY) returned EGL_NO_DISPLAY (0x%x)",
                  (unsigned)v->egl_get_error());
        return -2;
    }
    int32_t major = 0, minor = 0;
    if (v->egl_initialize(v->dpy, &major, &minor) == VSHIM_EGL_FALSE) {
        set_error(error, error_len, "eglInitialize failed (0x%x)", (unsigned)v->egl_get_error());
        return -2;
    }
    if (v->egl_bind_api(VSHIM_EGL_OPENGL_ES_API) == VSHIM_EGL_FALSE) {
        set_error(error, error_len, "eglBindAPI(GLES) failed (0x%x)", (unsigned)v->egl_get_error());
        return -2;
    }
    const int32_t cfg_attr[] = {
        VSHIM_EGL_SURFACE_TYPE, VSHIM_EGL_WINDOW_BIT,
        VSHIM_EGL_RENDERABLE_TYPE, VSHIM_EGL_OPENGL_ES3_BIT,
        VSHIM_EGL_RED_SIZE, 8, VSHIM_EGL_GREEN_SIZE, 8, VSHIM_EGL_BLUE_SIZE, 8, VSHIM_EGL_ALPHA_SIZE, 8,
        VSHIM_EGL_NONE,
    };
    int32_t count = 0;
    if (v->egl_choose_config(v->dpy, cfg_attr, &v->cfg, 1, &count) == VSHIM_EGL_FALSE || count < 1) {
        set_error(error, error_len, "eglChooseConfig failed (count %d, 0x%x)", (int)count,
                  (unsigned)v->egl_get_error());
        return -2;
    }
    v->main_ctx = v->egl_create_context(v->dpy, v->cfg, NULL, context_attributes(v, 3));
    if (v->main_ctx == NULL) {
        set_error(error, error_len, "eglCreateContext (main) failed (0x%x)", (unsigned)v->egl_get_error());
        return -2;
    }
    if (v->egl_make_current(v->dpy, NULL, NULL, v->main_ctx) == VSHIM_EGL_FALSE) {
        set_error(error, error_len, "eglMakeCurrent (surfaceless) failed (0x%x)", (unsigned)v->egl_get_error());
        return -2;
    }
    v->metal_device = query_metal_device(v);
    v->native_device = v->metal_device != NULL;
    return 0;
}

/* ---- virglrenderer callbacks (version 4), cookie is the vshim_t ---------- */

static void cb_write_fence(void *cookie, uint32_t fence)
{
    struct vshim *v = cookie;
    if (v->fence_cb != NULL) {
        v->fence_cb(v->fence_user, 0, 0, fence, 0);
    }
}

static void cb_write_context_fence(void *cookie, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id)
{
    struct vshim *v = cookie;
    if (v->fence_cb != NULL) {
        v->fence_cb(v->fence_user, ctx_id, ring_idx, fence_id, 1);
    }
}

/* KHR_debug messages of the current context (trace only): ANGLE gives the reason for a GL error here. */
static void cb_gl_debug(uint32_t source, uint32_t type, uint32_t id, uint32_t severity, int length,
                        const char *message, const void *user)
{
    (void)source;
    (void)id;
    (void)user;
    fprintf(stderr, "[gpu3d-gl] message type=0x%x severity=0x%x: %.*s\n", (unsigned)type,
            (unsigned)severity, length, message);
}

/*
 * Trace only. Runs right after virglrenderer makes a context current for a readback, so
 * the GL state it prints is the one the read sees. It drains the error flag first, which
 * shows errors left by earlier commands, then prints the bindings that matter to a read.
 * It queries only bindings: IMPLEMENTATION_COLOR_READ_* needs a complete read framebuffer and
 * would raise GL_INVALID_OPERATION itself.
 */
static void probe_gl_state(struct vshim *v, const char *where)
{
    if (v->gl_debug_message_callback != NULL && v->gl_enable != NULL) {
        v->gl_enable(0x92E0 /* GL_DEBUG_OUTPUT */);
        v->gl_enable(0x8242 /* GL_DEBUG_OUTPUT_SYNCHRONOUS */);
        v->gl_debug_message_callback((void *)cb_gl_debug, NULL);
    }
    uint32_t err;
    int drained = 0;
    while ((err = v->gl_get_error()) != 0 && drained < 8) {
        fprintf(stderr, "[gpu3d-gl] %s: stale GL error 0x%x\n", where, (unsigned)err);
        drained++;
    }
    int32_t pack_buffer = 0, unpack_buffer = 0, read_fb = 0, draw_fb = 0, program = 0;
    v->gl_get_integerv(0x88ED /* PIXEL_PACK_BUFFER_BINDING */, &pack_buffer);
    v->gl_get_integerv(0x88EF /* PIXEL_UNPACK_BUFFER_BINDING */, &unpack_buffer);
    v->gl_get_integerv(0x8CAA /* READ_FRAMEBUFFER_BINDING */, &read_fb);
    v->gl_get_integerv(0x8CA6 /* DRAW_FRAMEBUFFER_BINDING */, &draw_fb);
    v->gl_get_integerv(0x8B8D /* CURRENT_PROGRAM */, &program);
    fprintf(stderr,
            "[gpu3d-gl] %s: drained=%d pack_buffer=%d unpack_buffer=%d read_fb=%d draw_fb=%d "
            "program=%d\n",
            where, drained, (int)pack_buffer, (int)unpack_buffer, (int)read_fb, (int)draw_fb,
            (int)program);
}

static virgl_renderer_gl_context cb_create_gl_context(void *cookie, int scanout_idx,
                                                     struct virgl_renderer_gl_ctx_param *param)
{
    struct vshim *v = cookie;
    (void)scanout_idx;
    int32_t client = (param->major_ver == 2 || param->major_ver == 3) ? param->major_ver : 3;
    /*
     * Every context shares the main context's objects, whatever virglrenderer asks for. A texture
     * is made in whichever context is current when its resource is created, and the guest creates
     * the scanout in ctx 0 before its VIRGL2 context exists. A context outside that namespace
     * cannot attach the texture to a framebuffer, so its readback fails with GL_INVALID_OPERATION.
     */
    (void)param->shared;
    return (virgl_renderer_gl_context)v->egl_create_context(v->dpy, v->cfg, v->main_ctx,
                                                            context_attributes(v, client));
}

static void cb_destroy_gl_context(void *cookie, virgl_renderer_gl_context ctx)
{
    struct vshim *v = cookie;
    v->egl_destroy_context(v->dpy, ctx);
}

static int cb_make_current(void *cookie, int scanout_idx, virgl_renderer_gl_context ctx)
{
    struct vshim *v = cookie;
    (void)scanout_idx;
    if (v->egl_make_current(v->dpy, NULL, NULL, ctx) == VSHIM_EGL_FALSE) {
        return -1;
    }
    if (v->probe_pending) {
        v->probe_pending = 0;
        v->probe_ran = 1;
        probe_gl_state(v, "readback");
    }
    return 0;
}

static void *cb_get_egl_display(void *cookie)
{
    struct vshim *v = cookie;
    return v->dpy;
}

/* ---- open, init, close --------------------------------------------------- */

static int open_in_lib_dir(struct vshim *v, const char *prefix, char *error, size_t error_len);

int vshim_open(const char *prefix, vshim_t **out, char *error, size_t error_len)
{
    *out = NULL;
    struct vshim *v = calloc(1, sizeof(*v));
    if (v == NULL) {
        set_error(error, error_len, "out of memory");
        return -1;
    }
    snprintf(v->lib_dir, sizeof(v->lib_dir), "%s/lib", prefix);
    int saved_fd = -1;
    if (enter_dir(v->lib_dir, &saved_fd) != 0) {
        set_error(error, error_len, "cannot enter %s", v->lib_dir);
        free(v);
        return -1;
    }
    int rc = open_in_lib_dir(v, prefix, error, error_len);
    leave_dir(saved_fd);
    if (rc != 0) {
        return rc;
    }
    *out = (vshim_t *)v;
    return 0;
}

static int open_in_lib_dir(struct vshim *v, const char *prefix, char *error, size_t error_len)
{
    char path[PATH_MAX];

    /* Environment for the render server and the DXMT / D3DMetal loader, as probe.c sets it. */
    snprintf(path, sizeof(path), "%s/libexec/virgl_render_server", prefix);
    if (access(path, X_OK) == 0) {
        set_env_if_unset("RENDER_SERVER_EXEC_PATH", path);
    }
    snprintf(path, sizeof(path), "%s/lib/libdxmt-native.dylib", prefix);
    if (access(path, R_OK) == 0) {
        set_env_if_unset("NPT_D3D11_LIBRARY_PATH", path);
        set_env_if_unset("NPT_DXGI_LIBRARY_PATH", path);
        set_env_if_unset("NPT_D3D12_LIBRARY_PATH", path);
    }

    /* libGLESv2 first: libEGL refers to it by @rpath, which resolves against the loaded image. */
    snprintf(path, sizeof(path), "%s/lib/libGLESv2.dylib", prefix);
    if (load_library(path, &v->gles, error, error_len) != 0) {
        free(v);
        return -1;
    }
    v->gl_get_error = (fn_gl_get_error)dlsym(v->gles, "glGetError");
    v->gl_get_integerv = (fn_gl_get_integerv)dlsym(v->gles, "glGetIntegerv");
    v->gl_finish = (fn_gl_finish)dlsym(v->gles, "glFinish");
    v->gl_enable = (fn_gl_enable)dlsym(v->gles, "glEnable");
    v->gl_debug_message_callback = (fn_gl_debug_message_callback)dlsym(v->gles, "glDebugMessageCallback");
    if (v->gl_debug_message_callback == NULL) {
        v->gl_debug_message_callback = (fn_gl_debug_message_callback)dlsym(v->gles, "glDebugMessageCallbackKHR");
    }
    const char *trace = getenv("SECANT_GPU3D_TRACE");
    v->trace = trace != NULL && trace[0] != '\0' && strcmp(trace, "0") != 0
        && v->gl_get_error != NULL && v->gl_get_integerv != NULL;
    snprintf(path, sizeof(path), "%s/lib/libEGL.dylib", prefix);
    if (load_library(path, &v->egl, error, error_len) != 0) {
        vshim_close(v);
        return -1;
    }
    snprintf(path, sizeof(path), "%s/lib/libvirglrenderer.dylib", prefix);
    if (load_library(path, &v->virgl, error, error_len) != 0) {
        vshim_close(v);
        return -1;
    }
    if (resolve_symbols(v, error, error_len) != 0) {
        vshim_close(v);
        return -1;
    }
    if (start_egl(v, error, error_len) != 0) {
        vshim_close(v);
        return -2;
    }
    return 0;
}

void vshim_close(vshim_t *v)
{
    if (v == NULL) {
        return;
    }
    /* The scanout handles are released before the renderer is cleaned up. */
    for (int index = 0; index < v->scanout_handle_count; index++) {
        v->vr_release_handle_for_scanout(v->scanout_handles[index].type,
                                         v->scanout_handles[index].handle);
    }
    v->scanout_handle_count = 0;
    if (v->initialized) {
        v->vr_cleanup(v);
    }
    if (v->egl != NULL && v->dpy != NULL) {
        if (v->main_ctx != NULL) {
            v->egl_make_current(v->dpy, NULL, NULL, NULL);
            v->egl_destroy_context(v->dpy, v->main_ctx);
        }
        v->egl_terminate(v->dpy);
    }
    if (v->virgl != NULL) {
        dlclose(v->virgl);
    }
    if (v->egl != NULL) {
        dlclose(v->egl);
    }
    if (v->gles != NULL) {
        dlclose(v->gles);
    }
    free(v);
}

int vshim_has_native_device(const vshim_t *v)
{
    return v->native_device;
}

void *vshim_metal_device(const vshim_t *v)
{
    return v->metal_device;
}

/*
 * The MTLTexture behind a resource, or NULL. virglrenderer does not retain it: the pointer is
 * valid only until the resource is unreferenced, so the caller uses it at once.
 */
void *vshim_resource_metal_texture(vshim_t *v, uint32_t resource)
{
    struct virgl_renderer_resource_info_ext info;
    memset(&info, 0, sizeof(info));
    if (v->vr_resource_get_info_ext((int)resource, &info) != 0) {
        return NULL;
    }
    if (info.native_type != VIRGL_NATIVE_HANDLE_METAL_TEXTURE) {
        return NULL;
    }
    return info.native_handle;
}

/*
 * The MTLTexture of the scanout, or NULL.
 *
 * A 3D resource (is_blob 0): the Metal texture of the resource itself. It belongs to the
 * resource and is not released here.
 *
 * A blob (is_blob 1): a handle made for the scanout, which the caller releases with
 * vshim_release_scanout_texture. A handle of another type is released at once, and NULL is
 * returned.
 */
void *vshim_scanout_texture(vshim_t *v, uint32_t res_id, int is_blob, uint32_t width, uint32_t height,
                            uint32_t format, uint32_t stride, uint32_t offset)
{
    if (is_blob == 0) {
        struct virgl_renderer_resource_info_ext info;
        memset(&info, 0, sizeof(info));
        if (v->vr_resource_get_info_ext((int)res_id, &info) != 0) {
            return NULL;
        }
        if (info.native_type != VIRGL_NATIVE_HANDLE_METAL_TEXTURE) {
            return NULL;
        }
        return info.native_handle;
    }

    virgl_renderer_native_handle handle = NULL;
    enum virgl_renderer_native_handle_type type = v->vr_create_handle_for_scanout(
        res_id, width, height, format, 0, stride, offset, &handle);
    if (type != VIRGL_NATIVE_HANDLE_METAL_TEXTURE || handle == NULL) {
        if (type != VIRGL_NATIVE_HANDLE_NONE && handle != NULL) {
            v->vr_release_handle_for_scanout(type, handle);
        }
        return NULL;
    }
    if (v->scanout_handle_count >= (int)(sizeof(v->scanout_handles) / sizeof(v->scanout_handles[0]))) {
        /* The table is full: the handle cannot be released later, so it goes now. */
        v->vr_release_handle_for_scanout(type, handle);
        return NULL;
    }
    v->scanout_handles[v->scanout_handle_count].handle = handle;
    v->scanout_handles[v->scanout_handle_count].type = type;
    v->scanout_handle_count++;
    return handle;
}

/* Releases a handle made by vshim_scanout_texture for a blob. */
void vshim_release_scanout_texture(vshim_t *v, void *texture)
{
    if (texture == NULL) {
        return;
    }
    for (int index = 0; index < v->scanout_handle_count; index++) {
        if (v->scanout_handles[index].handle == (virgl_renderer_native_handle)texture) {
            v->vr_release_handle_for_scanout(v->scanout_handles[index].type,
                                             v->scanout_handles[index].handle);
            /* The last entry takes the place of the released one. */
            v->scanout_handle_count--;
            v->scanout_handles[index] = v->scanout_handles[v->scanout_handle_count];
            return;
        }
    }
}

/* Waits until the GL commands of the current context are done, before a Metal read of their output. */
void vshim_gl_finish(vshim_t *v)
{
    if (v->gl_finish != NULL) {
        v->gl_finish();
    }
}

int vshim_init(vshim_t *v, uint32_t flags, vshim_fence_cb cb, void *user)
{
    IN_LIB_DIR(v);
    v->fence_cb = cb;
    v->fence_user = user;
    /* virglrenderer keeps the pointer, so the table lives in the shim, not on this stack frame. */
    v->callbacks = (struct virgl_renderer_callbacks){
        .version = 4,
        .write_fence = cb_write_fence,
        .create_gl_context = cb_create_gl_context,
        .destroy_gl_context = cb_destroy_gl_context,
        .make_current = cb_make_current,
        .get_drm_fd = NULL,
        .write_context_fence = cb_write_context_fence,
        .get_server_fd = NULL,
        .get_egl_display = cb_get_egl_display,
    };
    int rc = v->vr_init(v, (int)flags, &v->callbacks);
    v->initialized = rc == 0;
    return rc;
}

/* ---- wrappers ------------------------------------------------------------ */

void vshim_get_cap_set(vshim_t *v, uint32_t set, uint32_t *max_version, uint32_t *max_size)
{
    v->vr_get_cap_set(set, max_version, max_size);
}

void vshim_fill_caps(vshim_t *v, uint32_t set, uint32_t version, void *caps)
{
    v->vr_fill_caps(set, version, caps);
}

int vshim_context_create(vshim_t *v, uint32_t ctx_id, uint32_t capset_id, const char *name)
{
    uint32_t nlen = (uint32_t)strlen(name);
    if (capset_id == 0) {
        return v->vr_context_create(ctx_id, nlen, name);
    }
    return v->vr_context_create_with_flags(ctx_id, capset_id, nlen, name);
}

void vshim_context_destroy(vshim_t *v, uint32_t ctx_id)
{
    v->vr_context_destroy(ctx_id);
}

void vshim_ctx_attach_resource(vshim_t *v, int ctx_id, int resource)
{
    v->vr_ctx_attach_resource(ctx_id, resource);
}

void vshim_ctx_detach_resource(vshim_t *v, int ctx_id, int resource)
{
    v->vr_ctx_detach_resource(ctx_id, resource);
}

int vshim_resource_create(vshim_t *v, uint32_t handle, uint32_t target, uint32_t format,
                          uint32_t bind, uint32_t width, uint32_t height, uint32_t depth,
                          uint32_t array_size, uint32_t last_level, uint32_t samples,
                          uint32_t flags)
{
    struct virgl_renderer_resource_create_args args = {
        .handle = handle,
        .target = target,
        .format = format,
        .bind = bind,
        .width = width,
        .height = height,
        .depth = depth,
        .array_size = array_size,
        .last_level = last_level,
        .nr_samples = samples,
        .flags = flags,
    };
    return v->vr_resource_create(&args, NULL, 0);
}

void vshim_resource_unref(vshim_t *v, uint32_t handle)
{
    v->vr_resource_unref(handle);
}

int vshim_resource_attach_iov(vshim_t *v, int resource, struct iovec *iov, int count)
{
    return v->vr_resource_attach_iov(resource, iov, count);
}

void vshim_resource_detach_iov(vshim_t *v, int resource, struct iovec **iov, int *count)
{
    v->vr_resource_detach_iov(resource, iov, count);
}

int vshim_transfer_write_iov(vshim_t *v, uint32_t resource, uint32_t ctx_id, uint32_t level,
                             uint32_t stride, uint32_t layer_stride, const vshim_box_t *box,
                             uint64_t offset, struct iovec *iov, uint32_t count)
{
    return v->vr_transfer_write_iov(resource, ctx_id, level, stride, layer_stride,
                                    (struct virgl_box *)box, offset, iov, count);
}

int vshim_transfer_read_iov(vshim_t *v, uint32_t resource, uint32_t ctx_id, uint32_t level,
                            uint32_t stride, uint32_t layer_stride, const vshim_box_t *box,
                            uint64_t offset, struct iovec *iov, uint32_t count)
{
    if (v->trace) {
        /* The context current on entry, then the one virglrenderer makes current for the read. */
        probe_gl_state(v, "read entry");
        v->probe_pending = 1;
        v->probe_ran = 0;
    }
    int rc = v->vr_transfer_read_iov(resource, ctx_id, level, stride, layer_stride,
                                     (struct virgl_box *)box, offset, iov, count);
    if (v->trace) {
        fprintf(stderr, "[gpu3d-gl] read res=%u ctx=%u rc=%d make_current_probe=%s\n",
                (unsigned)resource, (unsigned)ctx_id, rc,
                v->probe_ran ? "ran" : "not run (no make_current)");
        v->probe_pending = 0;
        v->probe_ran = 0;
    }
    return rc;
}

int vshim_submit_cmd(vshim_t *v, void *buffer, int ctx_id, int ndw)
{
    return v->vr_submit_cmd(buffer, ctx_id, ndw);
}

int vshim_resource_create_blob(vshim_t *v, uint32_t resource, uint32_t ctx_id, uint32_t blob_mem,
                               uint32_t blob_flags, uint64_t blob_id, uint64_t size,
                               const struct iovec *iovecs, uint32_t count)
{
    struct virgl_renderer_resource_create_blob_args args = {
        .res_handle = resource,
        .ctx_id = ctx_id,
        .blob_mem = blob_mem,
        .blob_flags = blob_flags,
        .blob_id = blob_id,
        .size = size,
        .iovecs = iovecs,
        .num_iovs = count,
    };
    return v->vr_resource_create_blob(&args);
}

int vshim_resource_map(vshim_t *v, uint32_t resource, void **map, uint64_t *size)
{
    return v->vr_resource_map(resource, map, size);
}

int vshim_resource_unmap(vshim_t *v, uint32_t resource)
{
    return v->vr_resource_unmap(resource);
}

int vshim_resource_get_map_info(vshim_t *v, uint32_t resource, uint32_t *map_info)
{
    return v->vr_resource_get_map_info(resource, map_info);
}

int vshim_create_fence(vshim_t *v, uint64_t fence_id)
{
    return v->vr_create_fence((int)fence_id, 0);
}

int vshim_context_create_fence(vshim_t *v, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id)
{
    return v->vr_context_create_fence(ctx_id, 0, ring_idx, fence_id);
}

/* The fence channel of a context: readable when its fences may have retired; -1 when it has none. */
int vshim_context_poll_fd(vshim_t *v, uint32_t ctx_id)
{
    if (v->vr_context_get_poll_fd == NULL) {
        return -1;
    }
    return v->vr_context_get_poll_fd(ctx_id);
}

void vshim_poll(vshim_t *v)
{
    v->vr_poll();
}
