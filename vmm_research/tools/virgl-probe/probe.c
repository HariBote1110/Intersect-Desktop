/*
 * virgl-probe: initialise virglrenderer outside any VM and read its capsets.
 *
 * What it does, in order:
 *   1. Opens an EGL display through ANGLE (Metal backend), as QEMU's
 *      qemu_egl_init_dpy_cocoa does, and makes a surfaceless context current.
 *   2. Calls virgl_renderer_init with VIRGL_RENDERER_RENDER_SERVER |
 *      VIRGL_RENDERER_NEPTUNE, plus NATIVE_SHARE_TEXTURE when ANGLE exposes
 *      EGL_METAL_DEVICE_ANGLE (QEMU's flag computation for macOS, minus VENUS).
 *   3. Reads capsets 1, 2 and 7 and fetches capset 7 (Neptune).
 *   4. Creates a Neptune context (capset 7) and a VIRGL2 context (capset 2),
 *      destroys both, and cleans up.
 *
 * Every return code is printed. Callbacks are logged with a "[cb]" prefix.
 * The program exits 0 only if every step it attempted returned success.
 *
 * Build and run: see README.md next to this file (build.sh).
 */

#define EGL_EGLEXT_PROTOTYPES 1
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>
#include <unistd.h>
#include <virglrenderer.h>

/* Fallbacks for ANGLE enums in case the header set predates them. */
#ifndef EGL_PLATFORM_ANGLE_ANGLE
#define EGL_PLATFORM_ANGLE_ANGLE 0x3202
#endif
#ifndef EGL_DEVICE_EXT
#define EGL_DEVICE_EXT 0x322C
#endif

/* GL string queries, resolved from libGLESv2 (ANGLE). No GL header is needed. */
#define PROBE_GL_VENDOR 0x1F00
#define PROBE_GL_RENDERER 0x1F01
#define PROBE_GL_VERSION 0x1F02
/* libGLESv2 from ANGLE restricts its clients at link time, so it is dlopen'd. */
typedef const unsigned char *(*gl_get_string_fn)(unsigned int name);
static gl_get_string_fn g_gl_get_string;

static const unsigned char *probe_gl_string(unsigned int name)
{
    return g_gl_get_string != NULL ? g_gl_get_string(name) : (const unsigned char *)"(unresolved)";
}

#ifndef GPU_PREFIX
#define GPU_PREFIX "."
#endif

static EGLDisplay g_dpy = EGL_NO_DISPLAY;
static EGLConfig g_cfg;
static EGLContext g_main_ctx = EGL_NO_CONTEXT;
static int g_cookie_marker;
static int g_failures;

static void check_rc(const char *what, int rc)
{
    printf("%s rc=%d\n", what, rc);
    if (rc != 0) {
        g_failures++;
    }
    fflush(stdout);
}

static void set_default_env(const char *name, const char *value)
{
    if (getenv(name) == NULL) {
        setenv(name, value, 1);
    }
    printf("env %s=%s\n", name, getenv(name));
}

/* Locate the render server, trying the install paths meson may use. */
static void pick_render_server(void)
{
    static const char *candidates[] = {
        "/libexec/virgl_render_server",
        "/bin/virgl_render_server",
        "/server/virgl_render_server",
        NULL,
    };
    if (getenv("RENDER_SERVER_EXEC_PATH") != NULL) {
        printf("env RENDER_SERVER_EXEC_PATH=%s (preset)\n", getenv("RENDER_SERVER_EXEC_PATH"));
        return;
    }
    for (int i = 0; candidates[i] != NULL; i++) {
        char path[1024];
        snprintf(path, sizeof(path), "%s%s", GPU_PREFIX, candidates[i]);
        if (access(path, X_OK) == 0) {
            set_default_env("RENDER_SERVER_EXEC_PATH", path);
            return;
        }
    }
    printf("render server not found under %s; virglrenderer will use its built-in path\n", GPU_PREFIX);
}

/* ---- EGL -------------------------------------------------------------- */

static bool has_extension(EGLDisplay dpy, const char *ext)
{
    const char *list = eglQueryString(dpy, EGL_EXTENSIONS);
    return list != NULL && strstr(list, ext) != NULL;
}

/* EGL_EXT_device_query is a client extension in ANGLE: it is listed for EGL_NO_DISPLAY only. */
static bool has_client_extension(const char *ext)
{
    const char *list = eglQueryString(EGL_NO_DISPLAY, EGL_EXTENSIONS);
    return list != NULL && strstr(list, ext) != NULL;
}

static bool has_device_extension(EGLDeviceEXT device, const char *ext)
{
    typedef const char *(*query_device_string_fn)(EGLDeviceEXT, EGLint);
    query_device_string_fn q_string = (query_device_string_fn)eglGetProcAddress("eglQueryDeviceStringEXT");
    if (q_string == NULL) {
        return false;
    }
    const char *list = q_string(device, EGL_EXTENSIONS);
    return list != NULL && strstr(list, ext) != NULL;
}

/* Mirrors qemu_egl_angle_native_device: EGL_DEVICE_EXT -> EGL_METAL_DEVICE_ANGLE. */
typedef EGLBoolean (*query_display_attrib_fn)(EGLDisplay, EGLint, EGLAttrib *);
typedef EGLBoolean (*query_device_attrib_fn)(EGLDeviceEXT, EGLint, EGLAttrib *);

static void *angle_native_device(EGLDisplay dpy)
{
#ifdef EGL_METAL_DEVICE_ANGLE
    (void)dpy;
    if (!has_client_extension("EGL_EXT_device_query")) {
        return NULL;
    }
    /* ANGLE exports these through eglGetProcAddress, not as link symbols. */
    query_display_attrib_fn q_display = (query_display_attrib_fn)eglGetProcAddress("eglQueryDisplayAttribEXT");
    query_device_attrib_fn q_device = (query_device_attrib_fn)eglGetProcAddress("eglQueryDeviceAttribEXT");
    if (q_display == NULL || q_device == NULL) {
        return NULL;
    }
    EGLAttrib device = 0, metal_device = 0;
    if (!q_display(dpy, EGL_DEVICE_EXT, &device)) {
        return NULL;
    }
    if (device == 0 || !has_device_extension((EGLDeviceEXT)device, "EGL_ANGLE_device_metal")) {
        return NULL;
    }
    if (!q_device((EGLDeviceEXT)device, EGL_METAL_DEVICE_ANGLE, &metal_device)) {
        return NULL;
    }
    return (void *)metal_device;
#else
    (void)dpy;
    printf("note: this EGL header has no EGL_METAL_DEVICE_ANGLE\n");
    return NULL;
#endif
}

static int init_egl(bool *native_device_found)
{
    void *gles = dlopen(GPU_PREFIX "/lib/libGLESv2.dylib", RTLD_NOW | RTLD_LOCAL);
    if (gles == NULL) {
        printf("dlopen libGLESv2 failed: %s\n", dlerror());
        return -1;
    }
    g_gl_get_string = (gl_get_string_fn)dlsym(gles, "glGetString");
    /* QEMU's cocoa path: eglGetDisplay(EGL_DEFAULT_DISPLAY) on ANGLE. */
    /* EGL_DEFAULT_DISPLAY is the CGL platform unless ANGLE_DEFAULT_PLATFORM=metal (see vshim.c). */
    setenv("ANGLE_DEFAULT_PLATFORM", "metal", 0);
    g_dpy = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    if (g_dpy == EGL_NO_DISPLAY) {
        printf("eglGetDisplay(EGL_DEFAULT_DISPLAY) returned EGL_NO_DISPLAY (error 0x%x)\n", eglGetError());
        return -1;
    }
    EGLint major = 0, minor = 0;
    if (eglInitialize(g_dpy, &major, &minor) == EGL_FALSE) {
        printf("eglInitialize failed (error 0x%x)\n", eglGetError());
        return -1;
    }
    printf("egl: version %d.%d, vendor \"%s\"\n", major, minor, eglQueryString(g_dpy, EGL_VENDOR));
    if (eglBindAPI(EGL_OPENGL_ES_API) == EGL_FALSE) {
        printf("eglBindAPI(GLES) failed (error 0x%x)\n", eglGetError());
        return -1;
    }
    const EGLint cfg_attr[] = {
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
        EGL_NONE,
    };
    EGLint n = 0;
    if (eglChooseConfig(g_dpy, cfg_attr, &g_cfg, 1, &n) == EGL_FALSE || n < 1) {
        printf("eglChooseConfig failed (count %d, error 0x%x)\n", n, eglGetError());
        return -1;
    }
    const EGLint ctx_attr[] = { EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE };
    g_main_ctx = eglCreateContext(g_dpy, g_cfg, EGL_NO_CONTEXT, ctx_attr);
    if (g_main_ctx == EGL_NO_CONTEXT) {
        printf("eglCreateContext (main) failed (error 0x%x)\n", eglGetError());
        return -1;
    }
    bool surfaceless = has_extension(g_dpy, "EGL_KHR_surfaceless_context");
    printf("egl: EGL_KHR_surfaceless_context=%s\n", surfaceless ? "yes" : "no");
    if (eglMakeCurrent(g_dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, g_main_ctx) == EGL_FALSE) {
        printf("eglMakeCurrent (surfaceless) failed (error 0x%x)\n", eglGetError());
        return -1;
    }
    printf("gl: vendor \"%s\"\n", (const char *)probe_gl_string(PROBE_GL_VENDOR));
    printf("gl: renderer \"%s\"\n", (const char *)probe_gl_string(PROBE_GL_RENDERER));
    printf("gl: version \"%s\"\n", (const char *)probe_gl_string(PROBE_GL_VERSION));
    *native_device_found = angle_native_device(g_dpy) != NULL;
    printf("egl: EGL_METAL_DEVICE_ANGLE available=%s\n", *native_device_found ? "yes" : "no");
    return 0;
}

/* ---- virglrenderer callbacks (version 4) ------------------------------- */

static void cb_write_fence(void *cookie, uint32_t fence)
{
    (void)cookie;
    printf("  [cb] write_fence fence=%u\n", fence);
}

static void cb_write_context_fence(void *cookie, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id)
{
    (void)cookie;
    printf("  [cb] write_context_fence ctx=%u ring=%u fence=%llu\n", ctx_id, ring_idx,
           (unsigned long long)fence_id);
}

static virgl_renderer_gl_context cb_create_gl_context(void *cookie, int scanout_idx,
                                                     struct virgl_renderer_gl_ctx_param *param)
{
    (void)cookie;
    EGLint client = (param->major_ver == 2 || param->major_ver == 3) ? param->major_ver : 3;
    const EGLint attr[] = { EGL_CONTEXT_CLIENT_VERSION, client, EGL_NONE };
    EGLContext share = param->shared ? g_main_ctx : EGL_NO_CONTEXT;
    EGLContext ctx = eglCreateContext(g_dpy, g_cfg, share, attr);
    printf("  [cb] create_gl_context scanout=%d shared=%d client=%d -> %p\n", scanout_idx,
           param->shared, client, (void *)ctx);
    fflush(stdout);
    return (virgl_renderer_gl_context)ctx;
}

static void cb_destroy_gl_context(void *cookie, virgl_renderer_gl_context ctx)
{
    (void)cookie;
    printf("  [cb] destroy_gl_context %p\n", ctx);
    eglDestroyContext(g_dpy, (EGLContext)ctx);
}

static int cb_make_current(void *cookie, int scanout_idx, virgl_renderer_gl_context ctx)
{
    (void)cookie;
    EGLBoolean ok = eglMakeCurrent(g_dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, (EGLContext)ctx);
    if (ok == EGL_FALSE) {
        printf("  [cb] make_current scanout=%d ctx=%p failed (error 0x%x)\n", scanout_idx, ctx, eglGetError());
        return -1;
    }
    return 0;
}

static void *cb_get_egl_display(void *cookie)
{
    (void)cookie;
    return (void *)g_dpy;
}

/* ---- main ------------------------------------------------------------- */

static void print_capset(uint32_t id, uint32_t max_ver, uint32_t max_size)
{
    printf("capset %u: present=%s max_version=%u max_size=%u\n", id,
           max_size != 0 ? "yes" : "no", max_ver, max_size);
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("virgl-probe (GPU_PREFIX=%s)\n", GPU_PREFIX);

    /* Environment for the render server and the DXMT / D3DMetal loader. */
    pick_render_server();
    char dxmt[1024];
    snprintf(dxmt, sizeof(dxmt), "%s/lib/libdxmt-native.dylib", GPU_PREFIX);
    if (access(dxmt, R_OK) == 0) {
        set_default_env("NPT_D3D11_LIBRARY_PATH", dxmt);
        set_default_env("NPT_DXGI_LIBRARY_PATH", dxmt);
        set_default_env("NPT_D3D12_LIBRARY_PATH", dxmt);
    } else {
        printf("libdxmt-native.dylib not found at %s\n", dxmt);
    }

    bool native_device = false;
    if (init_egl(&native_device) != 0) {
        check_rc("egl init", -1);
        return 1;
    }
    check_rc("egl init", 0);

    int flags = VIRGL_RENDERER_RENDER_SERVER | VIRGL_RENDERER_NEPTUNE;
    if (native_device) {
        flags |= VIRGL_RENDERER_NATIVE_SHARE_TEXTURE;
    }
    printf("virgl_renderer_init flags=0x%x (NATIVE_SHARE_TEXTURE %s)\n", flags,
           native_device ? "on" : "off");

    struct virgl_renderer_callbacks cbs = {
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
    int rc = virgl_renderer_init(&g_cookie_marker, flags, &cbs);
    check_rc("virgl_renderer_init", rc);
    if (rc != 0) {
        return 1;
    }

    uint32_t neptune_max_ver = 0, neptune_max_size = 0;
    static const uint32_t ids[] = { 1, 2, 7 };
    for (size_t i = 0; i < sizeof(ids) / sizeof(ids[0]); i++) {
        uint32_t max_ver = 0, max_size = 0;
        virgl_renderer_get_cap_set(ids[i], &max_ver, &max_size);
        print_capset(ids[i], max_ver, max_size);
        if (ids[i] == 7) {
            neptune_max_ver = max_ver;
            neptune_max_size = max_size;
        }
    }
    if (neptune_max_size == 0) {
        printf("capset 7 (NEPTUNE) absent\n");
        g_failures++;
    } else {
        uint32_t *caps = calloc(1, neptune_max_size);
        if (caps == NULL) {
            return 1;
        }
        virgl_renderer_fill_caps(7, neptune_max_ver, caps);
        printf("capset 7 fill: wire_format_version=%u caps_flags=0x%x (%u bytes)\n",
               caps[0], caps[1], neptune_max_size);
        free(caps);
    }

    rc = virgl_renderer_context_create_with_flags(1, 7, 5, "probe");
    check_rc("virgl_renderer_context_create_with_flags(ctx=1, capset=7 NEPTUNE, \"probe\")", rc);
    rc = virgl_renderer_context_create(2, 5, "probe");
    check_rc("virgl_renderer_context_create(ctx=2, VIRGL2, \"probe\")", rc);

    virgl_renderer_context_destroy(1);
    printf("virgl_renderer_context_destroy(1) done\n");
    virgl_renderer_context_destroy(2);
    printf("virgl_renderer_context_destroy(2) done\n");

    virgl_renderer_cleanup(&g_cookie_marker);
    printf("virgl_renderer_cleanup done\n");

    printf("result: %s (%d failing step(s))\n", g_failures == 0 ? "OK" : "FAILED", g_failures);
    return g_failures == 0 ? 0 : 1;
}
