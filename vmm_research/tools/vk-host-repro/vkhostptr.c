/*
 * vkhostptr.c: host-side repro of the guest Venus memory layout (macOS, KosmicKrisp ICD).
 *
 * The Venus worker imports the guest's memory as host pointers (VkImportMemoryHostPointerInfoEXT,
 * VK_EXT_external_memory_host). The guest probe's image therefore sits on imported host memory,
 * while vkhost.c uses ordinary device allocations. This program does the same clear + copy as the
 * guest probe, with the memory import chosen by the first argument:
 *   plain   : ordinary allocations (same as vkhost.c)
 *   image   : image memory imported from a page-aligned host pointer, buffer ordinary
 *   both    : image and buffer memory both imported from host pointers (guest probe layout)
 * Usage: vkhostptr <plain|image|both> [round_trips]
 * Prints every step. A crash in the ICD shows up as a SIGABRT in this process's crash report.
 */
#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define CHECK(call) do { VkResult _r = (call); printf("%s -> %d\n", #call, (int)_r); fflush(stdout); \
    if (_r != VK_SUCCESS) { fprintf(stderr, "FAIL %s -> %d\n", #call, _r); exit(2); } } while (0)

static uint32_t find_mem(VkPhysicalDevice pd, uint32_t bits, VkMemoryPropertyFlags want)
{
    VkPhysicalDeviceMemoryProperties mp;
    vkGetPhysicalDeviceMemoryProperties(pd, &mp);
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
        if ((bits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & want) == want) return i;
    fprintf(stderr, "no memory type\n");
    exit(2);
}

/* Allocates `size` bytes of page-aligned host memory and imports it into `mai`. */
static VkDeviceMemory import_host(VkDevice dev, VkPhysicalDevice pd, VkDeviceSize size,
                                  uint32_t req_bits, void **host_out)
{
    VkPhysicalDeviceExternalMemoryHostPropertiesEXT ehp = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_MEMORY_HOST_PROPERTIES_EXT };
    VkPhysicalDeviceProperties2 p2 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, &ehp };
    vkGetPhysicalDeviceProperties2(pd, &p2);
    size_t align = (size_t)ehp.minImportedHostPointerAlignment;
    if (align < 16384) align = 16384;
    void *host = NULL;
    if (posix_memalign(&host, align, (size_t)size) != 0) { fprintf(stderr, "posix_memalign failed\n"); exit(2); }
    memset(host, 0, (size_t)size);
    printf("host memory %p size=%llu align=%zu minImportAlign=%llu\n", host, (unsigned long long)size, align,
           (unsigned long long)ehp.minImportedHostPointerAlignment);

    VkMemoryHostPointerPropertiesEXT hpp = { VK_STRUCTURE_TYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT };
    PFN_vkGetMemoryHostPointerPropertiesEXT get_hpp =
        (PFN_vkGetMemoryHostPointerPropertiesEXT)vkGetDeviceProcAddr(dev, "vkGetMemoryHostPointerPropertiesEXT");
    if (!get_hpp) { fprintf(stderr, "no vkGetMemoryHostPointerPropertiesEXT\n"); exit(2); }
    CHECK(get_hpp(dev, VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT, host, &hpp));
    printf("host pointer memoryTypeBits=0x%x (requirement 0x%x)\n", hpp.memoryTypeBits, req_bits);
    uint32_t bits = hpp.memoryTypeBits & req_bits;
    if (!bits) { fprintf(stderr, "no common memory type\n"); exit(2); }
    uint32_t type = __builtin_ctz(bits);

    VkImportMemoryHostPointerInfoEXT imp = { VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT };
    imp.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT;
    imp.pHostPointer = host;
    VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO };
    mai.pNext = &imp;
    mai.allocationSize = size;
    mai.memoryTypeIndex = type;
    VkDeviceMemory mem;
    CHECK(vkAllocateMemory(dev, &mai, NULL, &mem));
    *host_out = host;
    return mem;
}

int main(int argc, char **argv)
{
    const char *mode = argc > 1 ? argv[1] : "plain";
    int rounds = argc > 2 ? atoi(argv[2]) : 2;
    int imp_image = !strcmp(mode, "image") || !strcmp(mode, "both") || !strcmp(mode, "imagelinear");
    int linear = !strcmp(mode, "imagelinear");
    int imp_buf = !strcmp(mode, "both");
    printf("mode=%s rounds=%d\n", mode, rounds);

    VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO };
    app.apiVersion = VK_API_VERSION_1_3;
    VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO };
    ici.pApplicationInfo = &app;
    VkInstance inst;
    CHECK(vkCreateInstance(&ici, NULL, &inst));
    uint32_t n = 0;
    CHECK(vkEnumeratePhysicalDevices(inst, &n, NULL));
    VkPhysicalDevice pds[4];
    CHECK(vkEnumeratePhysicalDevices(inst, &n, pds));
    VkPhysicalDevice pd = pds[0];

    uint32_t qn = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(pd, &qn, NULL);
    VkQueueFamilyProperties *qp = calloc(qn, sizeof *qp);
    vkGetPhysicalDeviceQueueFamilyProperties(pd, &qn, qp);
    uint32_t qf = 0;
    for (uint32_t i = 0; i < qn; i++) if (qp[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) { qf = i; break; }

    float prio = 1.0f;
    VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO };
    qci.queueFamilyIndex = qf; qci.queueCount = 1; qci.pQueuePriorities = &prio;
    const char *exts[] = { "VK_EXT_external_memory_host" };
    VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO };
    dci.queueCreateInfoCount = 1; dci.pQueueCreateInfos = &qci;
    if (imp_image || imp_buf) { dci.enabledExtensionCount = 1; dci.ppEnabledExtensionNames = exts; }
    VkDevice dev;
    CHECK(vkCreateDevice(pd, &dci, NULL, &dev));
    VkQueue q;
    vkGetDeviceQueue(dev, qf, 0, &q);

    const uint32_t S = 64;
    VkImageCreateInfo imci = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO };
    imci.imageType = VK_IMAGE_TYPE_2D; imci.format = VK_FORMAT_R8G8B8A8_UNORM;
    imci.extent.width = S; imci.extent.height = S; imci.extent.depth = 1;
    imci.mipLevels = 1; imci.arrayLayers = 1; imci.samples = VK_SAMPLE_COUNT_1_BIT;
    imci.tiling = linear ? VK_IMAGE_TILING_LINEAR : VK_IMAGE_TILING_OPTIMAL;
    imci.usage = VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
    imci.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    VkImage img;
    CHECK(vkCreateImage(dev, &imci, NULL, &img));
    VkMemoryRequirements mr;
    vkGetImageMemoryRequirements(dev, img, &mr);
    printf("image requirements size=%llu align=%llu bits=0x%x\n", (unsigned long long)mr.size,
           (unsigned long long)mr.alignment, mr.memoryTypeBits);
    VkDeviceMemory imem;
    if (imp_image) {
        void *h;
        imem = import_host(dev, pd, mr.size, mr.memoryTypeBits, &h);
    } else {
        VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO };
        mai.allocationSize = mr.size;
        mai.memoryTypeIndex = find_mem(pd, mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        CHECK(vkAllocateMemory(dev, &mai, NULL, &imem));
    }
    CHECK(vkBindImageMemory(dev, img, imem, 0));

    VkDeviceSize bsz = S * S * 4;
    VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO };
    bci.size = bsz; bci.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    bci.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    VkBuffer buf;
    CHECK(vkCreateBuffer(dev, &bci, NULL, &buf));
    vkGetBufferMemoryRequirements(dev, buf, &mr);
    VkDeviceMemory bmem;
    if (imp_buf) {
        void *h;
        bmem = import_host(dev, pd, mr.size, mr.memoryTypeBits, &h);
    } else {
        VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO };
        mai.allocationSize = mr.size;
        mai.memoryTypeIndex = find_mem(pd, mr.memoryTypeBits,
            VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
        CHECK(vkAllocateMemory(dev, &mai, NULL, &bmem));
    }
    CHECK(vkBindBufferMemory(dev, buf, bmem, 0));

    VkCommandPoolCreateInfo pci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
    pci.queueFamilyIndex = qf;
    VkCommandPool pool;
    CHECK(vkCreateCommandPool(dev, &pci, NULL, &pool));
    VkCommandBufferAllocateInfo cbai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO };
    cbai.commandPool = pool; cbai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY; cbai.commandBufferCount = 1;
    VkCommandBuffer cb;
    CHECK(vkAllocateCommandBuffers(dev, &cbai, &cb));

    VkCommandBufferBeginInfo bi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
    bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    CHECK(vkBeginCommandBuffer(cb, &bi));
    VkImageSubresourceRange rng = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
    VkImageMemoryBarrier b0 = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER };
    b0.image = img; b0.subresourceRange = rng; b0.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    b0.newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL; b0.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
    b0.srcQueueFamilyIndex = b0.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &b0);
    VkClearColorValue cc = { .float32 = { 0.25f, 0.5f, 0.75f, 1.0f } };
    printf("recording vkCmdClearColorImage\n"); fflush(stdout);
    vkCmdClearColorImage(cb, img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &cc, 1, &rng);
    printf("vkCmdClearColorImage returned\n"); fflush(stdout);
    VkImageMemoryBarrier b1 = b0;
    b1.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL; b1.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    b1.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT; b1.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &b1);
    VkBufferImageCopy reg = { 0 };
    reg.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT; reg.imageSubresource.layerCount = 1;
    reg.imageExtent.width = S; reg.imageExtent.height = S; reg.imageExtent.depth = 1;
    vkCmdCopyImageToBuffer(cb, img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1, &reg);
    CHECK(vkEndCommandBuffer(cb));

    VkFenceCreateInfo fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
    VkFence fence;
    CHECK(vkCreateFence(dev, &fci, NULL, &fence));
    VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO };
    si.commandBufferCount = 1; si.pCommandBuffers = &cb;
    CHECK(vkQueueSubmit(q, 1, &si, fence));
    VkResult w = vkWaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ULL);
    printf("first wait -> %d\n", (int)w);
    if (w == VK_SUCCESS) {
        void *mapped;
        CHECK(vkMapMemory(dev, bmem, 0, VK_WHOLE_SIZE, 0, &mapped));
        const uint8_t *px = mapped;
        printf("pixel: %u %u %u %u\n", px[0], px[1], px[2], px[3]);
        vkUnmapMemory(dev, bmem);
    }
    for (int i = 0; i < rounds; i++) {
        VkFence f2;
        CHECK(vkCreateFence(dev, &fci, NULL, &f2));
        VkSubmitInfo empty = { VK_STRUCTURE_TYPE_SUBMIT_INFO };
        CHECK(vkQueueSubmit(q, 1, &empty, f2));
        VkResult r = vkWaitForFences(dev, 1, &f2, VK_TRUE, 1000000000ULL);
        printf("round %d wait -> %d\n", i, (int)r);
        vkDestroyFence(dev, f2, NULL);
    }
    printf("done\n");
    return 0;
}
