/*
 * vkprobe.c: a Vulkan probe for the Secant Windows guest (Venus path check).
 *
 * Loads vulkan-1.dll at run time (no import library) and writes a text report:
 *   - the loader version and the instance creation result;
 *   - for each physical device: names, driver, IDs, API and driver versions, type, memory heaps
 *     and types, queue families and device extensions;
 *   - on the first device: a 64x64 R8G8B8A8_UNORM clear, copied to a host-visible buffer and read
 *     back (expected 64,128,191,255 within +-1), plus 1,000 empty submit and fence-wait round trips.
 * Every VkResult is logged. A failure is reported and the probe carries on where it can; it does
 * not crash on a missing pointer.
 *
 * Build: build.sh (x64 PE, mingw-w64, the same toolchain as d3d11bench).
 * Usage: vkprobe.exe --out <report.txt>   (the report is also printed to the console)
 */

#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>

#include <windows.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define ROUND_TRIPS 1000
#define IMAGE_SIZE 64
#define PIXEL_TOLERANCE 1

static FILE *g_out = NULL;
static LARGE_INTEGER g_freq;
/* Set when a fence timed out: the device teardown is then skipped, to see whether it is the crash site. */
static int g_skip_teardown = 0;

/* Writes a line to the console and, when it opened, to the report file. */
static void logf_(const char *fmt, ...)
{
    char buf[4096];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    fputs(buf, stdout);
    fflush(stdout);
    if (g_out) {
        fputs(buf, g_out);
        fflush(g_out);
    }
}

static const char *res_name(VkResult r)
{
    switch (r) {
    case VK_SUCCESS: return "VK_SUCCESS";
    case VK_NOT_READY: return "VK_NOT_READY";
    case VK_TIMEOUT: return "VK_TIMEOUT";
    case VK_INCOMPLETE: return "VK_INCOMPLETE";
    case VK_ERROR_OUT_OF_HOST_MEMORY: return "VK_ERROR_OUT_OF_HOST_MEMORY";
    case VK_ERROR_OUT_OF_DEVICE_MEMORY: return "VK_ERROR_OUT_OF_DEVICE_MEMORY";
    case VK_ERROR_INITIALIZATION_FAILED: return "VK_ERROR_INITIALIZATION_FAILED";
    case VK_ERROR_DEVICE_LOST: return "VK_ERROR_DEVICE_LOST";
    case VK_ERROR_MEMORY_MAP_FAILED: return "VK_ERROR_MEMORY_MAP_FAILED";
    case VK_ERROR_LAYER_NOT_PRESENT: return "VK_ERROR_LAYER_NOT_PRESENT";
    case VK_ERROR_EXTENSION_NOT_PRESENT: return "VK_ERROR_EXTENSION_NOT_PRESENT";
    case VK_ERROR_FEATURE_NOT_PRESENT: return "VK_ERROR_FEATURE_NOT_PRESENT";
    case VK_ERROR_INCOMPATIBLE_DRIVER: return "VK_ERROR_INCOMPATIBLE_DRIVER";
    case VK_ERROR_TOO_MANY_OBJECTS: return "VK_ERROR_TOO_MANY_OBJECTS";
    case VK_ERROR_FORMAT_NOT_SUPPORTED: return "VK_ERROR_FORMAT_NOT_SUPPORTED";
    default: return "VK_<other>";
    }
}

/* Logs one call's result and returns whether it succeeded. */
static int ok(const char *what, VkResult r)
{
    logf_("%s -> %d %s\n", what, (int)r, res_name(r));
    return r == VK_SUCCESS;
}

static double now_us(void)
{
    LARGE_INTEGER c;
    QueryPerformanceCounter(&c);
    return (double)c.QuadPart * 1e6 / (double)g_freq.QuadPart;
}

static int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static const char *device_type_name(VkPhysicalDeviceType t)
{
    switch (t) {
    case VK_PHYSICAL_DEVICE_TYPE_OTHER: return "OTHER";
    case VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU: return "INTEGRATED_GPU";
    case VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU: return "DISCRETE_GPU";
    case VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU: return "VIRTUAL_GPU";
    case VK_PHYSICAL_DEVICE_TYPE_CPU: return "CPU";
    default: return "<unknown>";
    }
}

/* The memory type index with every bit of `want`, among the types allowed by `bits`; -1 if none. */
static int pick_memory_type(const VkPhysicalDeviceMemoryProperties *mp, uint32_t bits, VkMemoryPropertyFlags want)
{
    uint32_t i;
    for (i = 0; i < mp->memoryTypeCount; i++) {
        if ((bits & (1u << i)) && (mp->memoryTypes[i].propertyFlags & want) == want) {
            return (int)i;
        }
    }
    return -1;
}

/* Device-level entry points, loaded with vkGetDeviceProcAddr. */
typedef struct DeviceFns {
    PFN_vkGetDeviceQueue vkGetDeviceQueue;
    PFN_vkDestroyDevice vkDestroyDevice;
    PFN_vkDeviceWaitIdle vkDeviceWaitIdle;
    PFN_vkCreateCommandPool vkCreateCommandPool;
    PFN_vkDestroyCommandPool vkDestroyCommandPool;
    PFN_vkAllocateCommandBuffers vkAllocateCommandBuffers;
    PFN_vkBeginCommandBuffer vkBeginCommandBuffer;
    PFN_vkEndCommandBuffer vkEndCommandBuffer;
    PFN_vkCmdPipelineBarrier vkCmdPipelineBarrier;
    PFN_vkCmdClearColorImage vkCmdClearColorImage;
    PFN_vkCmdCopyImageToBuffer vkCmdCopyImageToBuffer;
    PFN_vkCreateImage vkCreateImage;
    PFN_vkDestroyImage vkDestroyImage;
    PFN_vkGetImageMemoryRequirements vkGetImageMemoryRequirements;
    PFN_vkBindImageMemory vkBindImageMemory;
    PFN_vkCreateBuffer vkCreateBuffer;
    PFN_vkDestroyBuffer vkDestroyBuffer;
    PFN_vkGetBufferMemoryRequirements vkGetBufferMemoryRequirements;
    PFN_vkBindBufferMemory vkBindBufferMemory;
    PFN_vkAllocateMemory vkAllocateMemory;
    PFN_vkFreeMemory vkFreeMemory;
    PFN_vkMapMemory vkMapMemory;
    PFN_vkUnmapMemory vkUnmapMemory;
    PFN_vkCreateFence vkCreateFence;
    PFN_vkDestroyFence vkDestroyFence;
    PFN_vkResetFences vkResetFences;
    PFN_vkWaitForFences vkWaitForFences;
    PFN_vkQueueSubmit vkQueueSubmit;
    PFN_vkQueueWaitIdle vkQueueWaitIdle;
    PFN_vkGetFenceStatus vkGetFenceStatus;
} DeviceFns;

static int load_device_fns(PFN_vkGetDeviceProcAddr gdpa, VkDevice dev, DeviceFns *d)
{
    int missing = 0;
#define LOAD_DEV(name)                                                         \
    do {                                                                       \
        d->name = (PFN_##name)gdpa(dev, #name);                                \
        if (!d->name) {                                                        \
            logf_("missing device function %s\n", #name);                     \
            missing++;                                                         \
        }                                                                      \
    } while (0)
    LOAD_DEV(vkGetDeviceQueue);
    LOAD_DEV(vkDestroyDevice);
    LOAD_DEV(vkDeviceWaitIdle);
    LOAD_DEV(vkCreateCommandPool);
    LOAD_DEV(vkDestroyCommandPool);
    LOAD_DEV(vkAllocateCommandBuffers);
    LOAD_DEV(vkBeginCommandBuffer);
    LOAD_DEV(vkEndCommandBuffer);
    LOAD_DEV(vkCmdPipelineBarrier);
    LOAD_DEV(vkCmdClearColorImage);
    LOAD_DEV(vkCmdCopyImageToBuffer);
    LOAD_DEV(vkCreateImage);
    LOAD_DEV(vkDestroyImage);
    LOAD_DEV(vkGetImageMemoryRequirements);
    LOAD_DEV(vkBindImageMemory);
    LOAD_DEV(vkCreateBuffer);
    LOAD_DEV(vkDestroyBuffer);
    LOAD_DEV(vkGetBufferMemoryRequirements);
    LOAD_DEV(vkBindBufferMemory);
    LOAD_DEV(vkAllocateMemory);
    LOAD_DEV(vkFreeMemory);
    LOAD_DEV(vkMapMemory);
    LOAD_DEV(vkUnmapMemory);
    LOAD_DEV(vkCreateFence);
    LOAD_DEV(vkDestroyFence);
    LOAD_DEV(vkResetFences);
    LOAD_DEV(vkWaitForFences);
    LOAD_DEV(vkQueueSubmit);
    LOAD_DEV(vkQueueWaitIdle);
    LOAD_DEV(vkGetFenceStatus);
#undef LOAD_DEV
    return missing == 0;
}

/* The clear, copy and read-back check on the first device. Returns 1 when the pixels match. */
static int run_pixel_test(DeviceFns *d, VkDevice dev, VkQueue queue, uint32_t family,
                          const VkPhysicalDeviceMemoryProperties *mp)
{
    const VkFormat format = VK_FORMAT_R8G8B8A8_UNORM;
    const VkDeviceSize buf_size = (VkDeviceSize)IMAGE_SIZE * IMAGE_SIZE * 4;
    VkImage image = VK_NULL_HANDLE;
    VkBuffer buffer = VK_NULL_HANDLE;
    VkDeviceMemory image_mem = VK_NULL_HANDLE, buffer_mem = VK_NULL_HANDLE;
    VkCommandPool pool = VK_NULL_HANDLE;
    VkCommandBuffer cb = VK_NULL_HANDLE;
    VkFence fence = VK_NULL_HANDLE;
    VkResult r;
    int passed = 0, mem_index;
    VkMemoryRequirements req;
    VkImageCreateInfo ici;
    VkBufferCreateInfo bci;
    VkCommandPoolCreateInfo cpci;
    VkCommandBufferAllocateInfo cbai;
    VkCommandBufferBeginInfo cbbi;
    VkFenceCreateInfo fci;
    VkMemoryAllocateInfo mai;
    VkImageSubresourceRange range;
    VkImageMemoryBarrier img_barrier;
    VkBufferMemoryBarrier buf_barrier;
    VkClearColorValue clear;
    VkBufferImageCopy region;
    VkSubmitInfo si;
    VkSubmitInfo empty;
    void *mapped = NULL;
    double *times = NULL;
    int i, errors = 0;
    int rounds = ROUND_TRIPS;
    double t0, t1, first_us;
    unsigned char *px;
    int mismatches = 0;
    const int expect[4] = { 64, 128, 191, 255 };
    int c;

    /* Image. */
    memset(&ici, 0, sizeof ici);
    ici.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
    ici.imageType = VK_IMAGE_TYPE_2D;
    ici.format = format;
    ici.extent.width = IMAGE_SIZE;
    ici.extent.height = IMAGE_SIZE;
    ici.extent.depth = 1;
    ici.mipLevels = 1;
    ici.arrayLayers = 1;
    ici.samples = VK_SAMPLE_COUNT_1_BIT;
    ici.tiling = VK_IMAGE_TILING_OPTIMAL;
    ici.usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    ici.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    ici.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    if (!ok("vkCreateImage", d->vkCreateImage(dev, &ici, NULL, &image))) goto out;

    d->vkGetImageMemoryRequirements(dev, image, &req);
    logf_("image requirements: size=%llu alignment=%llu memoryTypeBits=0x%x\n",
          (unsigned long long)req.size, (unsigned long long)req.alignment, (unsigned)req.memoryTypeBits);
    mem_index = pick_memory_type(mp, req.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    if (mem_index < 0) mem_index = pick_memory_type(mp, req.memoryTypeBits, 0);
    if (mem_index < 0) {
        logf_("no memory type for the image\n");
        goto out;
    }
    memset(&mai, 0, sizeof mai);
    mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    mai.allocationSize = req.size;
    mai.memoryTypeIndex = (uint32_t)mem_index;
    if (!ok("vkAllocateMemory(image)", d->vkAllocateMemory(dev, &mai, NULL, &image_mem))) goto out;
    if (!ok("vkBindImageMemory", d->vkBindImageMemory(dev, image, image_mem, 0))) goto out;

    /* Host-visible buffer for the read-back. */
    memset(&bci, 0, sizeof bci);
    bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
    bci.size = buf_size;
    bci.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    if (!ok("vkCreateBuffer", d->vkCreateBuffer(dev, &bci, NULL, &buffer))) goto out;
    d->vkGetBufferMemoryRequirements(dev, buffer, &req);
    logf_("buffer requirements: size=%llu alignment=%llu memoryTypeBits=0x%x\n",
          (unsigned long long)req.size, (unsigned long long)req.alignment, (unsigned)req.memoryTypeBits);
    mem_index = pick_memory_type(mp, req.memoryTypeBits,
                                 VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    if (mem_index < 0) mem_index = pick_memory_type(mp, req.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT);
    if (mem_index < 0) {
        logf_("no host-visible memory type for the buffer\n");
        goto out;
    }
    memset(&mai, 0, sizeof mai);
    mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    mai.allocationSize = req.size;
    mai.memoryTypeIndex = (uint32_t)mem_index;
    if (!ok("vkAllocateMemory(buffer)", d->vkAllocateMemory(dev, &mai, NULL, &buffer_mem))) goto out;
    if (!ok("vkBindBufferMemory", d->vkBindBufferMemory(dev, buffer, buffer_mem, 0))) goto out;

    /* Command pool, buffer and fence. */
    memset(&cpci, 0, sizeof cpci);
    cpci.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
    cpci.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
    cpci.queueFamilyIndex = family;
    if (!ok("vkCreateCommandPool", d->vkCreateCommandPool(dev, &cpci, NULL, &pool))) goto out;
    memset(&cbai, 0, sizeof cbai);
    cbai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
    cbai.commandPool = pool;
    cbai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
    cbai.commandBufferCount = 1;
    if (!ok("vkAllocateCommandBuffers", d->vkAllocateCommandBuffers(dev, &cbai, &cb))) goto out;
    memset(&fci, 0, sizeof fci);
    fci.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
    if (!ok("vkCreateFence", d->vkCreateFence(dev, &fci, NULL, &fence))) goto out;

    /* Record: image to TRANSFER_DST, clear, image to TRANSFER_SRC, copy to buffer, buffer to HOST_READ. */
    memset(&range, 0, sizeof range);
    range.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    range.levelCount = 1;
    range.layerCount = 1;

    memset(&cbbi, 0, sizeof cbbi);
    cbbi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
    cbbi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    if (!ok("vkBeginCommandBuffer", d->vkBeginCommandBuffer(cb, &cbbi))) goto out;

    memset(&img_barrier, 0, sizeof img_barrier);
    img_barrier.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    img_barrier.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    img_barrier.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    img_barrier.image = image;
    img_barrier.subresourceRange = range;
    img_barrier.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    img_barrier.newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    img_barrier.srcAccessMask = 0;
    img_barrier.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
    d->vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
                            0, 0, NULL, 0, NULL, 1, &img_barrier);

    clear.float32[0] = 0.25f;
    clear.float32[1] = 0.5f;
    clear.float32[2] = 0.75f;
    clear.float32[3] = 1.0f;
    d->vkCmdClearColorImage(cb, image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &clear, 1, &range);

    img_barrier.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    img_barrier.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    img_barrier.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
    img_barrier.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    d->vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
                            0, 0, NULL, 0, NULL, 1, &img_barrier);

    memset(&region, 0, sizeof region);
    region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    region.imageSubresource.layerCount = 1;
    region.imageExtent.width = IMAGE_SIZE;
    region.imageExtent.height = IMAGE_SIZE;
    region.imageExtent.depth = 1;
    d->vkCmdCopyImageToBuffer(cb, image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buffer, 1, &region);

    memset(&buf_barrier, 0, sizeof buf_barrier);
    buf_barrier.sType = VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER;
    buf_barrier.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    buf_barrier.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    buf_barrier.buffer = buffer;
    buf_barrier.offset = 0;
    buf_barrier.size = VK_WHOLE_SIZE;
    buf_barrier.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
    buf_barrier.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
    d->vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT,
                            0, 0, NULL, 1, &buf_barrier, 0, NULL);

    if (!ok("vkEndCommandBuffer", d->vkEndCommandBuffer(cb))) goto out;

    /* Submit the first work with a fence and time the wait. */
    memset(&si, 0, sizeof si);
    si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.commandBufferCount = 1;
    si.pCommandBuffers = &cb;
    t0 = now_us();
    r = d->vkQueueSubmit(queue, 1, &si, fence);
    if (!ok("vkQueueSubmit(clear+copy)", r)) goto out;
    r = d->vkGetFenceStatus(dev, fence);
    logf_("vkGetFenceStatus(before wait) -> %d %s\n", (int)r, res_name(r));
    logf_("calling vkWaitForFences (timeout 5 s)\n");
    r = d->vkWaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ULL);
    t1 = now_us();
    first_us = t1 - t0;
    if (r == VK_TIMEOUT) {
        logf_("fence did not signal within 5 s: skipping read-back, running 20 round trips (1 s waits), teardown skipped\n");
        g_skip_teardown = 1;
        rounds = 20;
        goto round_trips;
    }
    if (!ok("vkWaitForFences(clear+copy)", r)) goto out;
    logf_("first clear+copy submit and fence wait: %.1f us\n", first_us);

    /* Read the buffer back. */
    r = d->vkMapMemory(dev, buffer_mem, 0, VK_WHOLE_SIZE, 0, &mapped);
    if (!ok("vkMapMemory", r) || !mapped) goto out;
    px = (unsigned char *)mapped;
    for (i = 0; i < IMAGE_SIZE * IMAGE_SIZE; i++) {
        for (c = 0; c < 4; c++) {
            int diff = (int)px[i * 4 + c] - expect[c];
            if (diff < -PIXEL_TOLERANCE || diff > PIXEL_TOLERANCE) {
                mismatches++;
                break;
            }
        }
    }
    logf_("pixel (0,0) = %u,%u,%u,%u  pixel (63,63) = %u,%u,%u,%u  expected 64,128,191,255 +-%d\n",
          px[0], px[1], px[2], px[3],
          px[(63 * IMAGE_SIZE + 63) * 4 + 0], px[(63 * IMAGE_SIZE + 63) * 4 + 1],
          px[(63 * IMAGE_SIZE + 63) * 4 + 2], px[(63 * IMAGE_SIZE + 63) * 4 + 3],
          PIXEL_TOLERANCE);
    logf_("pixel check: %d mismatching pixel(s) of %d\n", mismatches, IMAGE_SIZE * IMAGE_SIZE);
    passed = mismatches == 0;
    d->vkUnmapMemory(dev, buffer_mem);
    logf_("PIXEL_TEST %s\n", passed ? "PASS" : "FAIL");

    /* Round trips: an empty submit with a fence, waited on, then reset. */
round_trips:
    times = (double *)calloc(ROUND_TRIPS, sizeof *times);
    if (!times) {
        logf_("round trips: out of host memory\n");
        goto out;
    }
    memset(&empty, 0, sizeof empty);
    empty.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    /* A fresh fence: the first one may still be pending after a timeout, and must not be reused. */
    if (fence) d->vkDestroyFence(dev, fence, NULL);
    fence = VK_NULL_HANDLE;
    if (!ok("vkCreateFence(round trips)", d->vkCreateFence(dev, &fci, NULL, &fence))) goto out;
    for (i = 0; i < rounds; i++) {
        VkResult rs, rw, rr;
        double a, b;
        a = now_us();
        rs = d->vkQueueSubmit(queue, 1, &empty, fence);
        rw = d->vkWaitForFences(dev, 1, &fence, VK_TRUE, 1000000000ULL);
        b = now_us();
        rr = d->vkResetFences(dev, 1, &fence);
        if (rs != VK_SUCCESS || rw != VK_SUCCESS || rr != VK_SUCCESS) {
            if (errors < 5) {
                logf_("round trip %d: submit=%d(%s) wait=%d(%s) reset=%d(%s)\n", i,
                      (int)rs, res_name(rs), (int)rw, res_name(rw), (int)rr, res_name(rr));
            }
            errors++;
        }
        times[i] = b - a;
    }
    qsort(times, rounds, sizeof *times, cmp_double);
    logf_("round trips: count=%d errors=%d median=%.1f us p90=%.1f us min=%.1f us max=%.1f us\n",
          rounds, errors, times[rounds / 2], times[(rounds * 9) / 10],
          times[0], times[rounds - 1]);
    free(times);

out:
    /* Cleanup is left to process exit; the probe is short-lived. */
    if (fence) d->vkDestroyFence(dev, fence, NULL);
    return passed;
}

int wmain(int argc, wchar_t **argv)
{
    const wchar_t *out_path = L"vkprobe-report.txt";
    HMODULE lib;
    WCHAR module_path[MAX_PATH];
    PFN_vkGetInstanceProcAddr gipa;
    PFN_vkEnumerateInstanceVersion enum_version;
    PFN_vkCreateInstance create_instance;
    PFN_vkEnumeratePhysicalDevices enum_pds;
    PFN_vkGetPhysicalDeviceProperties get_props;
    PFN_vkGetPhysicalDeviceProperties2 get_props2;
    PFN_vkGetPhysicalDeviceMemoryProperties get_mem_props;
    PFN_vkGetPhysicalDeviceQueueFamilyProperties get_queue_props;
    PFN_vkEnumerateDeviceExtensionProperties enum_dev_ext;
    PFN_vkCreateDevice create_device;
    PFN_vkGetDeviceProcAddr gdpa;
    PFN_vkDestroyInstance destroy_instance;
    uint32_t loader_version = VK_API_VERSION_1_0;
    uint32_t use_version;
    VkInstance inst = VK_NULL_HANDLE;
    VkPhysicalDevice *pds = NULL;
    uint32_t pd_count = 0, i, j;
    VkResult r;
    VkDevice dev = VK_NULL_HANDLE;
    VkQueue queue = VK_NULL_HANDLE;
    uint32_t gfam = UINT32_MAX;
    VkPhysicalDeviceMemoryProperties mp0;
    int pixel_ok = 0;
    DeviceFns dfns;

    memset(&mp0, 0, sizeof mp0);
    QueryPerformanceFrequency(&g_freq);
    for (i = 1; i < (uint32_t)argc; i++) {
        if (wcscmp(argv[i], L"--out") == 0 && i + 1 < (uint32_t)argc) out_path = argv[++i];
    }
    g_out = _wfopen(out_path, L"w");
    logf_("vkprobe report\n");
    logf_("out=%ls file=%s\n", out_path, g_out ? "open" : "NOT OPEN (console only)");

    lib = LoadLibraryW(L"vulkan-1.dll");
    if (!lib) {
        logf_("loader: LoadLibraryW(vulkan-1.dll) failed, GetLastError=%lu\n", GetLastError());
        logf_("PROBE_END no-loader\n");
        if (g_out) fclose(g_out);
        return 2;
    }
    if (GetModuleFileNameW(lib, module_path, MAX_PATH)) {
        logf_("loader: %ls\n", module_path);
    }
    gipa = (PFN_vkGetInstanceProcAddr)GetProcAddress(lib, "vkGetInstanceProcAddr");
    if (!gipa) {
        logf_("loader: vkGetInstanceProcAddr not exported\n");
        logf_("PROBE_END no-gipa\n");
        if (g_out) fclose(g_out);
        return 2;
    }

    enum_version = (PFN_vkEnumerateInstanceVersion)gipa(NULL, "vkEnumerateInstanceVersion");
    if (enum_version) {
        r = enum_version(&loader_version);
        ok("vkEnumerateInstanceVersion", r);
        if (r != VK_SUCCESS) loader_version = VK_API_VERSION_1_0;
        logf_("loader version: %u.%u.%u\n", VK_API_VERSION_MAJOR(loader_version),
              VK_API_VERSION_MINOR(loader_version), VK_API_VERSION_PATCH(loader_version));
    } else {
        logf_("loader version: vkEnumerateInstanceVersion missing, assuming 1.0\n");
    }

    create_instance = (PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance");
    if (!create_instance) {
        logf_("vkCreateInstance missing\n");
        logf_("PROBE_END no-create-instance\n");
        if (g_out) fclose(g_out);
        return 2;
    }
    use_version = loader_version < VK_API_VERSION_1_3 ? loader_version : VK_API_VERSION_1_3;
    {
        VkApplicationInfo app;
        VkInstanceCreateInfo ici;
        memset(&app, 0, sizeof app);
        app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
        app.pApplicationName = "vkprobe";
        app.applicationVersion = 1;
        app.pEngineName = "none";
        app.engineVersion = 1;
        app.apiVersion = use_version;
        memset(&ici, 0, sizeof ici);
        ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
        ici.pApplicationInfo = &app;
        logf_("requesting instance apiVersion %u.%u\n", VK_API_VERSION_MAJOR(use_version),
              VK_API_VERSION_MINOR(use_version));
        r = create_instance(&ici, NULL, &inst);
        ok("vkCreateInstance", r);
    }
    if (r != VK_SUCCESS || inst == VK_NULL_HANDLE) {
        logf_("PROBE_END instance-failed\n");
        if (g_out) fclose(g_out);
        return 2;
    }

    enum_pds = (PFN_vkEnumeratePhysicalDevices)gipa(inst, "vkEnumeratePhysicalDevices");
    get_props = (PFN_vkGetPhysicalDeviceProperties)gipa(inst, "vkGetPhysicalDeviceProperties");
    get_props2 = (PFN_vkGetPhysicalDeviceProperties2)gipa(inst, "vkGetPhysicalDeviceProperties2");
    get_mem_props = (PFN_vkGetPhysicalDeviceMemoryProperties)gipa(inst, "vkGetPhysicalDeviceMemoryProperties");
    get_queue_props = (PFN_vkGetPhysicalDeviceQueueFamilyProperties)gipa(inst, "vkGetPhysicalDeviceQueueFamilyProperties");
    enum_dev_ext = (PFN_vkEnumerateDeviceExtensionProperties)gipa(inst, "vkEnumerateDeviceExtensionProperties");
    create_device = (PFN_vkCreateDevice)gipa(inst, "vkCreateDevice");
    gdpa = (PFN_vkGetDeviceProcAddr)gipa(inst, "vkGetDeviceProcAddr");
    destroy_instance = (PFN_vkDestroyInstance)gipa(inst, "vkDestroyInstance");
    if (!enum_pds || !get_mem_props || !get_queue_props || !create_device || !gdpa) {
        logf_("instance functions missing (enum=%p memprops=%p queueprops=%p createdev=%p gdpa=%p)\n",
              (void *)enum_pds, (void *)get_mem_props, (void *)get_queue_props,
              (void *)create_device, (void *)gdpa);
    }
    if (!enum_pds || !get_props) {
        logf_("PROBE_END no-enumerate\n");
        if (g_out) fclose(g_out);
        return 2;
    }

    r = enum_pds(inst, &pd_count, NULL);
    logf_("vkEnumeratePhysicalDevices(count) -> %d %s count=%u\n", (int)r, res_name(r), pd_count);
    if (r != VK_SUCCESS || pd_count == 0) {
        logf_("PROBE_END no-devices\n");
        if (g_out) fclose(g_out);
        return 2;
    }
    pds = (VkPhysicalDevice *)calloc(pd_count, sizeof *pds);
    if (!pds) {
        logf_("out of host memory for the device list\n");
        logf_("PROBE_END oom\n");
        if (g_out) fclose(g_out);
        return 2;
    }
    r = enum_pds(inst, &pd_count, pds);
    ok("vkEnumeratePhysicalDevices(list)", r);

    for (i = 0; i < pd_count; i++) {
        VkPhysicalDeviceDriverProperties drv;
        VkPhysicalDeviceProperties2 p2;
        VkPhysicalDeviceMemoryProperties mp;
        uint32_t qcount = 0;
        VkQueueFamilyProperties *qprops = NULL;
        uint32_t ext_count = 0;
        VkExtensionProperties *exts = NULL;
        const VkPhysicalDeviceProperties *p;
        char conf[64];

        memset(&drv, 0, sizeof drv);
        drv.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES;
        memset(&p2, 0, sizeof p2);
        p2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2;
        p2.pNext = &drv;
        if (get_props2) {
            get_props2(pds[i], &p2);
        } else if (get_props) {
            get_props(pds[i], &p2.properties);
            logf_("note: vkGetPhysicalDeviceProperties2 missing, driver properties unavailable\n");
        }
        p = &p2.properties;
        logf_("\n== device %u ==\n", i);
        logf_("deviceName: %s\n", p->deviceName);
        logf_("vendorID: 0x%04x deviceID: 0x%04x\n", (unsigned)p->vendorID, (unsigned)p->deviceID);
        logf_("deviceType: %d %s\n", (int)p->deviceType, device_type_name(p->deviceType));
        logf_("apiVersion: %u.%u.%u (raw 0x%08x)\n", VK_API_VERSION_MAJOR(p->apiVersion),
              VK_API_VERSION_MINOR(p->apiVersion), VK_API_VERSION_PATCH(p->apiVersion), (unsigned)p->apiVersion);
        logf_("driverVersion: 0x%08x (raw)\n", (unsigned)p->driverVersion);
        if (drv.sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES && drv.driverName[0] != '\0') {
            snprintf(conf, sizeof conf, "%u.%u.%u.%u", drv.conformanceVersion.major, drv.conformanceVersion.minor,
                     drv.conformanceVersion.subminor, drv.conformanceVersion.patch);
            logf_("driverID: %d\n", (int)drv.driverID);
            logf_("driverName: %s\n", drv.driverName);
            logf_("driverInfo: %s\n", drv.driverInfo);
            logf_("conformanceVersion: %s\n", conf);
        } else {
            logf_("driverName: <not reported>\n");
        }

        if (get_mem_props) {
            get_mem_props(pds[i], &mp);
            logf_("memory heaps: %u\n", mp.memoryHeapCount);
            for (j = 0; j < mp.memoryHeapCount; j++) {
                logf_("  heap %u: %llu MiB flags=0x%x%s\n", j,
                      (unsigned long long)(mp.memoryHeaps[j].size / (1024 * 1024)),
                      (unsigned)mp.memoryHeaps[j].flags,
                      (mp.memoryHeaps[j].flags & VK_MEMORY_HEAP_DEVICE_LOCAL_BIT) ? " (device-local)" : "");
            }
            logf_("memory types: %u\n", mp.memoryTypeCount);
            for (j = 0; j < mp.memoryTypeCount; j++) {
                logf_("  type %u: heap %u propertyFlags=0x%x\n", j, mp.memoryTypes[j].heapIndex,
                      (unsigned)mp.memoryTypes[j].propertyFlags);
            }
            if (i == 0) mp0 = mp;
        }

        if (get_queue_props) {
            get_queue_props(pds[i], &qcount, NULL);
            qprops = (VkQueueFamilyProperties *)calloc(qcount ? qcount : 1, sizeof *qprops);
            if (qprops) {
                get_queue_props(pds[i], &qcount, qprops);
                for (j = 0; j < qcount; j++) {
                    logf_("queue family %u: flags=0x%x count=%u\n", j, (unsigned)qprops[j].queueFlags,
                          qprops[j].queueCount);
                    if (i == 0 && gfam == UINT32_MAX && (qprops[j].queueFlags & VK_QUEUE_GRAPHICS_BIT)) {
                        gfam = j;
                    }
                }
                free(qprops);
            }
        }

        if (enum_dev_ext) {
            r = enum_dev_ext(pds[i], NULL, &ext_count, NULL);
            if (r == VK_SUCCESS && ext_count > 0) {
                exts = (VkExtensionProperties *)calloc(ext_count, sizeof *exts);
                if (exts) {
                    r = enum_dev_ext(pds[i], NULL, &ext_count, exts);
                    logf_("device extensions: %u (result %d %s)\n", ext_count, (int)r, res_name(r));
                    for (j = 0; j < ext_count; j++) {
                        logf_("  %s\n", exts[j].extensionName);
                    }
                    free(exts);
                }
            } else {
                logf_("device extensions: %u (result %d %s)\n", ext_count, (int)r, res_name(r));
            }
        }
    }

    /* The pixel test and the round trips run on the first device only. */
    if (gfam == UINT32_MAX) {
        logf_("first device has no graphics queue family; test skipped\n");
    } else if (!get_mem_props || !create_device || !gdpa) {
        logf_("device functions missing; test skipped\n");
    } else {
        VkDeviceQueueCreateInfo qci;
        VkDeviceCreateInfo dci;
        float prio = 1.0f;
        memset(&qci, 0, sizeof qci);
        qci.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
        qci.queueFamilyIndex = gfam;
        qci.queueCount = 1;
        qci.pQueuePriorities = &prio;
        memset(&dci, 0, sizeof dci);
        dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
        dci.queueCreateInfoCount = 1;
        dci.pQueueCreateInfos = &qci;
        r = create_device(pds[0], &dci, NULL, &dev);
        ok("vkCreateDevice", r);
        if (r == VK_SUCCESS && dev != VK_NULL_HANDLE) {
            memset(&dfns, 0, sizeof dfns);
            if (load_device_fns(gdpa, dev, &dfns)) {
                dfns.vkGetDeviceQueue(dev, gfam, 0, &queue);
                logf_("queue: family %u index 0 handle=%p\n", gfam, (void *)queue);
                pixel_ok = run_pixel_test(&dfns, dev, queue, gfam, &mp0);
                if (g_skip_teardown) {
                    logf_("teardown skipped after the fence timeout (vkDeviceWaitIdle, vkDestroyDevice not called)\n");
                } else {
                    dfns.vkDeviceWaitIdle(dev);
                }
            } else {
                logf_("device functions incomplete; test skipped\n");
            }
            if (dfns.vkDestroyDevice && !g_skip_teardown) dfns.vkDestroyDevice(dev, NULL);
        }
    }

    logf_("\nSUMMARY devices=%u pixel_test=%s\n", pd_count, pixel_ok ? "PASS" : "FAIL-or-skipped");
    free(pds);
    if (destroy_instance) destroy_instance(inst, NULL);
    logf_("PROBE_END\n");
    if (g_out) fclose(g_out);
    return 0;
}
