#ifndef CVIRGL_SHIM_H
#define CVIRGL_SHIM_H

#include <stddef.h>
#include <stdint.h>
#include <sys/uio.h>

/*
 * Thin C layer over virglrenderer and ANGLE, loaded with dlopen from a prefix
 * directory at run time. Nothing here links against the gpu-deps libraries.
 * Each wrapper has the meaning of the virgl_renderer_* function it is named
 * after (vshim_ replaces virgl_renderer_), with an explicit handle argument.
 *
 * Not thread safe: call every function from the one GPU thread. Fence callbacks
 * run on the thread that calls into virglrenderer.
 */

typedef struct vshim vshim_t;

/* Fence retirement. is_context_fence 0 = global (write_fence): ctx_id and ring_idx are 0. */
typedef void (*vshim_fence_cb)(void *user, uint32_t ctx_id, uint32_t ring_idx,
                               uint64_t fence_id, int is_context_fence);

/* Same layout as virtio_gpu_box and struct virgl_box. */
typedef struct vshim_box {
    uint32_t x, y, z;
    uint32_t width, height, depth;
} vshim_box_t;

/* Returns 0 on success, -1 when a library or symbol cannot be loaded (error explains),
 * -2 when EGL cannot start. On failure *out is NULL. */
int vshim_open(const char *prefix, vshim_t **out, char *error, size_t error_len);
void vshim_close(vshim_t *v);

/* 1 when EGL_METAL_DEVICE_ANGLE is available, so NATIVE_SHARE_TEXTURE may be set. */
int vshim_has_native_device(const vshim_t *v);

/* The MTLDevice (EGL_METAL_DEVICE_ANGLE) as a void pointer, or NULL. Not retained. */
void *vshim_metal_device(const vshim_t *v);

/* The MTLTexture (id<MTLTexture>) of a resource, or NULL. Not retained: use it before any further
 * virglrenderer call that could release the resource. */
void *vshim_resource_metal_texture(vshim_t *v, uint32_t resource);

/* The MTLTexture of the scanout, or NULL. is_blob 0: the texture of a 3D resource (owned by the
 * resource, not released here). is_blob 1: a handle made for a blob, which vshim_release_scanout_texture
 * releases. */
void *vshim_scanout_texture(vshim_t *v, uint32_t res_id, int is_blob, uint32_t width, uint32_t height,
                            uint32_t format, uint32_t stride, uint32_t offset);

/* Releases a handle made by vshim_scanout_texture for a blob. NULL is ignored. */
void vshim_release_scanout_texture(vshim_t *v, void *texture);

/* glFinish on the GL context that is current on this thread. */
void vshim_gl_finish(vshim_t *v);

/* virgl_renderer_init with callbacks version 4. Returns the renderer's rc. */
int vshim_init(vshim_t *v, uint32_t flags, vshim_fence_cb cb, void *user);

void vshim_get_cap_set(vshim_t *v, uint32_t set, uint32_t *max_version, uint32_t *max_size);
void vshim_fill_caps(vshim_t *v, uint32_t set, uint32_t version, void *caps);

/* capset_id 0 uses virgl_renderer_context_create (VIRGL2); otherwise context_create_with_flags. */
int vshim_context_create(vshim_t *v, uint32_t ctx_id, uint32_t capset_id, const char *name);
void vshim_context_destroy(vshim_t *v, uint32_t ctx_id);
void vshim_ctx_attach_resource(vshim_t *v, int ctx_id, int resource);
void vshim_ctx_detach_resource(vshim_t *v, int ctx_id, int resource);

int vshim_resource_create(vshim_t *v, uint32_t handle, uint32_t target, uint32_t format,
                          uint32_t bind, uint32_t width, uint32_t height, uint32_t depth,
                          uint32_t array_size, uint32_t last_level, uint32_t samples,
                          uint32_t flags);
void vshim_resource_unref(vshim_t *v, uint32_t handle);
int vshim_resource_attach_iov(vshim_t *v, int resource, struct iovec *iov, int count);
void vshim_resource_detach_iov(vshim_t *v, int resource, struct iovec **iov, int *count);

int vshim_transfer_write_iov(vshim_t *v, uint32_t resource, uint32_t ctx_id, uint32_t level,
                             uint32_t stride, uint32_t layer_stride, const vshim_box_t *box,
                             uint64_t offset, struct iovec *iov, uint32_t count);
int vshim_transfer_read_iov(vshim_t *v, uint32_t resource, uint32_t ctx_id, uint32_t level,
                            uint32_t stride, uint32_t layer_stride, const vshim_box_t *box,
                            uint64_t offset, struct iovec *iov, uint32_t count);

int vshim_submit_cmd(vshim_t *v, void *buffer, int ctx_id, int ndw);

int vshim_resource_create_blob(vshim_t *v, uint32_t resource, uint32_t ctx_id, uint32_t blob_mem,
                               uint32_t blob_flags, uint64_t blob_id, uint64_t size,
                               const struct iovec *iovecs, uint32_t count);
int vshim_resource_map(vshim_t *v, uint32_t resource, void **map, uint64_t *size);
int vshim_resource_unmap(vshim_t *v, uint32_t resource);
int vshim_resource_get_map_info(vshim_t *v, uint32_t resource, uint32_t *map_info);

/* Global fence (ctx 0). fence_id is truncated to int by virglrenderer. */
int vshim_create_fence(vshim_t *v, uint64_t fence_id);
int vshim_context_create_fence(vshim_t *v, uint32_t ctx_id, uint32_t ring_idx, uint64_t fence_id);
void vshim_poll(vshim_t *v);
/* The fence channel (a pipe read end on macOS) of a context, or -1 when the renderer has none. */
int vshim_context_poll_fd(vshim_t *v, uint32_t ctx_id);

#endif
