/*
 * vktrace: a diagnostic Vulkan layer that logs the state of selected calls
 * (images, views, render passes, pipelines, rendering, clears, copies,
 * barriers, submits, fences) to the file named by VKTRACE_LOG, then forwards
 * every call unchanged. Used only to see what the Venus render worker sends
 * to KosmicKrisp before it dies. Not part of the repository.
 */
#define VK_NO_PROTOTYPES 1
#include <vulkan/vulkan.h>
#include <vulkan/vk_layer.h>
#ifndef VK_LAYER_EXPORT
#define VK_LAYER_EXPORT __attribute__((visibility("default")))
#endif
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <fcntl.h>
#include <unistd.h>

static FILE *g_log;
static unsigned long g_seq;
static PFN_vkGetInstanceProcAddr g_next_gipa;
static PFN_vkGetDeviceProcAddr g_next_gdpa;
static VkInstance g_instance;
static VkDevice g_device;

static void L(const char *fmt, ...)
{
   if (!g_log)
      return;
   struct timespec ts;
   clock_gettime(CLOCK_MONOTONIC, &ts);
   fprintf(g_log, "[%lu %ld.%03ld] ", ++g_seq, (long)ts.tv_sec % 100000, ts.tv_nsec / 1000000);
   va_list ap;
   va_start(ap, fmt);
   vfprintf(g_log, fmt, ap);
   va_end(ap);
   fputc('\n', g_log);
   fflush(g_log);
}

/* Next-layer device function, cached per name. */
#define NEXT_SLOTS 128
static struct { const char *name; PFN_vkVoidFunction fn; } g_next_cache[NEXT_SLOTS];
static int g_next_count;

static PFN_vkVoidFunction next_dev(const char *name)
{
   for (int i = 0; i < g_next_count; i++)
      if (strcmp(g_next_cache[i].name, name) == 0)
         return g_next_cache[i].fn;
   PFN_vkVoidFunction fn = g_next_gdpa ? g_next_gdpa(g_device, name) : NULL;
   if (!fn && g_next_gipa)
      fn = g_next_gipa(g_instance, name);
   if (g_next_count < NEXT_SLOTS) {
      g_next_cache[g_next_count].name = name;
      g_next_cache[g_next_count].fn = fn;
      g_next_count++;
   }
   return fn;
}

static const void *find_chain(const void *p, VkStructureType want)
{
   for (const VkBaseInStructure *b = (const VkBaseInStructure *)p; b; b = b->pNext)
      if (b->sType == want)
         return b;
   return NULL;
}

static void log_chain(const char *what, const void *p)
{
   char buf[512];
   size_t off = 0;
   buf[0] = 0;
   for (const VkBaseInStructure *b = (const VkBaseInStructure *)p; b && off < sizeof buf - 32; b = b->pNext)
      off += snprintf(buf + off, sizeof buf - off, "%d ", (int)b->sType);
   L("  %s pNext sTypes: [%s]", what, buf);
}

static void log_flags_str(const char *fmt, unsigned v) { L(fmt, v); }

/* ---------- instance / device ---------- */

static VkResult VKAPI_CALL t_vkCreateInstance(const VkInstanceCreateInfo *ci, const VkAllocationCallbacks *a, VkInstance *out)
{
   VkLayerInstanceCreateInfo *lci = (VkLayerInstanceCreateInfo *)find_chain(ci->pNext, VK_STRUCTURE_TYPE_LOADER_INSTANCE_CREATE_INFO);
   while (lci && !(lci->sType == VK_STRUCTURE_TYPE_LOADER_INSTANCE_CREATE_INFO && lci->function == VK_LAYER_LINK_INFO))
      lci = (VkLayerInstanceCreateInfo *)find_chain(lci->pNext, VK_STRUCTURE_TYPE_LOADER_INSTANCE_CREATE_INFO);
   if (!lci)
      return VK_ERROR_INITIALIZATION_FAILED;
   VkLayerInstanceLink *link = lci->u.pLayerInfo;
   g_next_gipa = link->pfnNextGetInstanceProcAddr;
   lci->u.pLayerInfo = link->pNext;
   PFN_vkCreateInstance next = (PFN_vkCreateInstance)g_next_gipa(NULL, "vkCreateInstance");
   VkResult r = next(ci, a, out);
   if (r == VK_SUCCESS)
      g_instance = *out;
   const char *app = ci->pApplicationInfo ? ci->pApplicationInfo->pApplicationName : "(none)";
   unsigned api = ci->pApplicationInfo ? ci->pApplicationInfo->apiVersion : 0;
   L("vkCreateInstance app='%s' apiVersion=0x%x exts=%u -> %d", app ? app : "(null)", api,
     ci->enabledExtensionCount, (int)r);
   for (uint32_t i = 0; i < ci->enabledExtensionCount; i++)
      L("  instance ext: %s", ci->ppEnabledExtensionNames[i]);
   return r;
}

static VkResult VKAPI_CALL t_vkCreateDevice(VkPhysicalDevice pd, const VkDeviceCreateInfo *ci, const VkAllocationCallbacks *a, VkDevice *out)
{
   VkLayerDeviceCreateInfo *ldci = (VkLayerDeviceCreateInfo *)find_chain(ci->pNext, VK_STRUCTURE_TYPE_LOADER_DEVICE_CREATE_INFO);
   while (ldci && !(ldci->sType == VK_STRUCTURE_TYPE_LOADER_DEVICE_CREATE_INFO && ldci->function == VK_LAYER_LINK_INFO))
      ldci = (VkLayerDeviceCreateInfo *)find_chain(ldci->pNext, VK_STRUCTURE_TYPE_LOADER_DEVICE_CREATE_INFO);
   if (!ldci)
      return VK_ERROR_INITIALIZATION_FAILED;
   VkLayerDeviceLink *link = ldci->u.pLayerInfo;
   g_next_gdpa = link->pfnNextGetDeviceProcAddr;
   g_next_gipa = link->pfnNextGetInstanceProcAddr;
   ldci->u.pLayerInfo = link->pNext;
   PFN_vkCreateDevice next = (PFN_vkCreateDevice)g_next_gipa(g_instance, "vkCreateDevice");
   VkResult r = next(pd, ci, a, out);
   if (r == VK_SUCCESS) {
      g_device = *out;
      g_next_count = 0; /* device changed: drop cached pointers */
   }
   L("vkCreateDevice exts=%u queues=%u -> %d", ci->enabledExtensionCount, ci->queueCreateInfoCount, (int)r);
   for (uint32_t i = 0; i < ci->enabledExtensionCount; i++)
      L("  device ext: %s", ci->ppEnabledExtensionNames[i]);
   return r;
}

/* ---------- resources ---------- */

static VkResult VKAPI_CALL t_vkCreateImage(VkDevice d, const VkImageCreateInfo *ci, const VkAllocationCallbacks *a, VkImage *out)
{
   PFN_vkCreateImage next = (PFN_vkCreateImage)next_dev("vkCreateImage");
   VkResult r = next(d, ci, a, out);
   L("vkCreateImage type=%d format=%d extent=%ux%ux%u mips=%u layers=%u samples=0x%x tiling=%d usage=0x%x flags=0x%x sharing=%d initialLayout=%d -> %d img=%p",
     ci->imageType, ci->format, ci->extent.width, ci->extent.height, ci->extent.depth, ci->mipLevels,
     ci->arrayLayers, ci->samples, ci->tiling, ci->usage, ci->flags, ci->sharingMode, ci->initialLayout,
     (int)r, r == VK_SUCCESS ? (void *)*out : NULL);
   if (ci->pNext)
      log_chain("image", ci->pNext);
   return r;
}

static VkResult VKAPI_CALL t_vkCreateImageView(VkDevice d, const VkImageViewCreateInfo *ci, const VkAllocationCallbacks *a, VkImageView *out)
{
   PFN_vkCreateImageView next = (PFN_vkCreateImageView)next_dev("vkCreateImageView");
   VkResult r = next(d, ci, a, out);
   L("vkCreateImageView image=%p viewType=%d format=%d swizzle=(%d,%d,%d,%d) aspect=0x%x mip=%u/%u layer=%u/%u flags=0x%x -> %d",
     (void *)ci->image, ci->viewType, ci->format, ci->components.r, ci->components.g, ci->components.b, ci->components.a,
     ci->subresourceRange.aspectMask, ci->subresourceRange.baseMipLevel, ci->subresourceRange.levelCount,
     ci->subresourceRange.baseArrayLayer, ci->subresourceRange.layerCount, ci->flags, (int)r);
   return r;
}

static VkResult VKAPI_CALL t_vkCreateBuffer(VkDevice d, const VkBufferCreateInfo *ci, const VkAllocationCallbacks *a, VkBuffer *out)
{
   PFN_vkCreateBuffer next = (PFN_vkCreateBuffer)next_dev("vkCreateBuffer");
   VkResult r = next(d, ci, a, out);
   L("vkCreateBuffer size=%llu usage=0x%x flags=0x%x sharing=%d -> %d", (unsigned long long)ci->size, ci->usage,
     ci->flags, ci->sharingMode, (int)r);
   return r;
}

static VkResult VKAPI_CALL t_vkAllocateMemory(VkDevice d, const VkMemoryAllocateInfo *ai, const VkAllocationCallbacks *a, VkDeviceMemory *out)
{
   PFN_vkAllocateMemory next = (PFN_vkAllocateMemory)next_dev("vkAllocateMemory");
   VkResult r = next(d, ai, a, out);
   L("vkAllocateMemory size=%llu typeIndex=%u -> %d mem=%p", (unsigned long long)ai->allocationSize,
     ai->memoryTypeIndex, (int)r, r == VK_SUCCESS ? (void *)*out : NULL);
   if (ai->pNext)
      log_chain("memory", ai->pNext);
   return r;
}

static VkResult VKAPI_CALL t_vkCreateShaderModule(VkDevice d, const VkShaderModuleCreateInfo *ci, const VkAllocationCallbacks *a, VkShaderModule *out)
{
   PFN_vkCreateShaderModule next = (PFN_vkCreateShaderModule)next_dev("vkCreateShaderModule");
   VkResult r = next(d, ci, a, out);
   L("vkCreateShaderModule codeSize=%zu magic=0x%08x flags=0x%x -> %d module=%p", ci->codeSize,
     ci->codeSize >= 4 ? ci->pCode[0] : 0, ci->flags, (int)r, r == VK_SUCCESS ? (void *)*out : NULL);
   return r;
}

static VkResult VKAPI_CALL t_vkCreateRenderPass(VkDevice d, const VkRenderPassCreateInfo *ci, const VkAllocationCallbacks *a, VkRenderPass *out)
{
   PFN_vkCreateRenderPass next = (PFN_vkCreateRenderPass)next_dev("vkCreateRenderPass");
   VkResult r = next(d, ci, a, out);
   L("vkCreateRenderPass attachments=%u subpasses=%u deps=%u flags=0x%x -> %d rp=%p", ci->attachmentCount,
     ci->subpassCount, ci->dependencyCount, ci->flags, (int)r, r == VK_SUCCESS ? (void *)*out : NULL);
   for (uint32_t i = 0; i < ci->attachmentCount; i++) {
      const VkAttachmentDescription *x = &ci->pAttachments[i];
      L("  att[%u] format=%d samples=0x%x load=%d store=%d stencilLoad=%d stencilStore=%d initial=%d final=%d flags=0x%x",
        i, x->format, x->samples, x->loadOp, x->storeOp, x->stencilLoadOp, x->stencilStoreOp, x->initialLayout,
        x->finalLayout, x->flags);
   }
   for (uint32_t i = 0; i < ci->subpassCount; i++) {
      const VkSubpassDescription *s = &ci->pSubpasses[i];
      L("  subpass[%u] bind=%d inputs=%u colors=%u resolve=%d depth=%d preserve=%u", i, s->pipelineBindPoint,
        s->inputAttachmentCount, s->colorAttachmentCount, s->pResolveAttachments != NULL,
        s->pDepthStencilAttachment != NULL, s->preserveAttachmentCount);
   }
   return r;
}

static VkResult VKAPI_CALL t_vkCreateRenderPass2(VkDevice d, const VkRenderPassCreateInfo2 *ci, const VkAllocationCallbacks *a, VkRenderPass *out)
{
   PFN_vkCreateRenderPass2 next = (PFN_vkCreateRenderPass2)next_dev("vkCreateRenderPass2");
   VkResult r = next(d, ci, a, out);
   L("vkCreateRenderPass2 attachments=%u subpasses=%u deps=%u flags=0x%x -> %d rp=%p", ci->attachmentCount,
     ci->subpassCount, ci->dependencyCount, ci->flags, (int)r, r == VK_SUCCESS ? (void *)*out : NULL);
   for (uint32_t i = 0; i < ci->attachmentCount; i++) {
      const VkAttachmentDescription2 *x = &ci->pAttachments[i];
      L("  att[%u] format=%d samples=0x%x load=%d store=%d stencilLoad=%d stencilStore=%d initial=%d final=%d flags=0x%x",
        i, x->format, x->samples, x->loadOp, x->storeOp, x->stencilLoadOp, x->stencilStoreOp, x->initialLayout,
        x->finalLayout, x->flags);
   }
   for (uint32_t i = 0; i < ci->subpassCount; i++) {
      const VkSubpassDescription2 *s = &ci->pSubpasses[i];
      L("  subpass[%u] bind=%d view=0x%x inputs=%u colors=%u resolve=%d depth=%d preserve=%u", i, s->pipelineBindPoint,
        s->viewMask, s->inputAttachmentCount, s->colorAttachmentCount, s->pResolveAttachments != NULL,
        s->pDepthStencilAttachment != NULL, s->preserveAttachmentCount);
   }
   return r;
}

static VkResult VKAPI_CALL t_vkCreateFramebuffer(VkDevice d, const VkFramebufferCreateInfo *ci, const VkAllocationCallbacks *a, VkFramebuffer *out)
{
   PFN_vkCreateFramebuffer next = (PFN_vkCreateFramebuffer)next_dev("vkCreateFramebuffer");
   VkResult r = next(d, ci, a, out);
   L("vkCreateFramebuffer rp=%p attachments=%u %ux%ux%u flags=0x%x -> %d", (void *)ci->renderPass, ci->attachmentCount,
     ci->width, ci->height, ci->layers, ci->flags, (int)r);
   return r;
}

static void log_stage_list(const char *what, uint32_t n, const VkPipelineShaderStageCreateInfo *st)
{
   for (uint32_t i = 0; i < n; i++)
      L("  %s stage[%u] flags=0x%x stage=0x%x module=%p name=%s", what, i, st[i].flags, st[i].stage,
        (void *)st[i].module, st[i].pName ? st[i].pName : "(null)");
}

static VkResult VKAPI_CALL t_vkCreateGraphicsPipelines(VkDevice d, VkPipelineCache c, uint32_t n, const VkGraphicsPipelineCreateInfo *ci, const VkAllocationCallbacks *a, VkPipeline *out)
{
   PFN_vkCreateGraphicsPipelines next = (PFN_vkCreateGraphicsPipelines)next_dev("vkCreateGraphicsPipelines");
   VkResult r = next(d, c, n, ci, a, out);
   L("vkCreateGraphicsPipelines count=%u -> %d", n, (int)r);
   for (uint32_t i = 0; i < n; i++) {
      const VkGraphicsPipelineCreateInfo *p = &ci[i];
      L(" pipeline[%u] flags=0x%x stages=%u renderPass=%p subpass=%u layout=%p", i, p->flags, p->stageCount,
        (void *)p->renderPass, p->subpass, (void *)p->layout);
      log_stage_list("gfx", p->stageCount, p->pStages);
      if (p->pVertexInputState)
         L("  vertex bindings=%u attributes=%u", p->pVertexInputState->vertexBindingDescriptionCount,
           p->pVertexInputState->vertexAttributeDescriptionCount);
      if (p->pRasterizationState)
         L("  raster discard=%d polygon=%d cull=%d front=%d depthClamp=%d depthBias=%d",
           p->pRasterizationState->rasterizerDiscardEnable, p->pRasterizationState->polygonMode,
           p->pRasterizationState->cullMode, p->pRasterizationState->frontFace,
           p->pRasterizationState->depthClampEnable, p->pRasterizationState->depthBiasEnable);
      if (p->pMultisampleState)
         L("  samples=0x%x sampleShading=%d", p->pMultisampleState->rasterizationSamples,
           p->pMultisampleState->sampleShadingEnable);
      if (p->pDepthStencilState)
         L("  depthTest=%d depthWrite=%d stencilTest=%d", p->pDepthStencilState->depthTestEnable,
           p->pDepthStencilState->depthWriteEnable, p->pDepthStencilState->stencilTestEnable);
      if (p->pColorBlendState) {
         L("  colorBlend attachments=%u logicOp=%d", p->pColorBlendState->attachmentCount,
           p->pColorBlendState->logicOpEnable);
         for (uint32_t b = 0; b < p->pColorBlendState->attachmentCount; b++)
            L("   blend[%u] enable=%u writeMask=0x%x", b, p->pColorBlendState->pAttachments[b].blendEnable,
              p->pColorBlendState->pAttachments[b].colorWriteMask);
      }
      if (p->pDynamicState)
         L("  dynamicStates=%u", p->pDynamicState->dynamicStateCount);
      const VkPipelineRenderingCreateInfo *pr =
         (const VkPipelineRenderingCreateInfo *)find_chain(p->pNext, VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO);
      if (pr) {
         L("  dynamic rendering: view=0x%x colors=%u depth=%d stencil=%d", pr->viewMask, pr->colorAttachmentCount,
           pr->depthAttachmentFormat, pr->stencilAttachmentFormat);
         for (uint32_t k = 0; k < pr->colorAttachmentCount; k++)
            L("   color format[%u]=%d", k, pr->pColorAttachmentFormats[k]);
      }
      if (p->pNext)
         log_chain("pipeline", p->pNext);
   }
   return r;
}

static VkResult VKAPI_CALL t_vkCreateComputePipelines(VkDevice d, VkPipelineCache c, uint32_t n, const VkComputePipelineCreateInfo *ci, const VkAllocationCallbacks *a, VkPipeline *out)
{
   PFN_vkCreateComputePipelines next = (PFN_vkCreateComputePipelines)next_dev("vkCreateComputePipelines");
   VkResult r = next(d, c, n, ci, a, out);
   L("vkCreateComputePipelines count=%u -> %d", n, (int)r);
   for (uint32_t i = 0; i < n; i++)
      L(" compute[%u] stage=0x%x module=%p name=%s", i, ci[i].stage.stage, (void *)ci[i].stage.module,
        ci[i].stage.pName ? ci[i].stage.pName : "(null)");
   return r;
}

/* ---------- commands ---------- */

static void VKAPI_CALL t_vkCmdBeginRenderPass(VkCommandBuffer cb, const VkRenderPassBeginInfo *bi, VkSubpassContents c)
{
   PFN_vkCmdBeginRenderPass next = (PFN_vkCmdBeginRenderPass)next_dev("vkCmdBeginRenderPass");
   L("vkCmdBeginRenderPass cb=%p rp=%p fb=%p area=%d,%d %ux%u clears=%u contents=%d", (void *)cb,
     (void *)bi->renderPass, (void *)bi->framebuffer, bi->renderArea.offset.x, bi->renderArea.offset.y,
     bi->renderArea.extent.width, bi->renderArea.extent.height, bi->clearValueCount, c);
   next(cb, bi, c);
}

static void VKAPI_CALL t_vkCmdBeginRendering(VkCommandBuffer cb, const VkRenderingInfo *ri)
{
   PFN_vkCmdBeginRendering next = (PFN_vkCmdBeginRendering)next_dev("vkCmdBeginRendering");
   L("vkCmdBeginRendering cb=%p area=%d,%d %ux%u layers=%u view=0x%x flags=0x%x colors=%u depth=%p stencil=%p",
     (void *)cb, ri->renderArea.offset.x, ri->renderArea.offset.y, ri->renderArea.extent.width,
     ri->renderArea.extent.height, ri->layerCount, ri->viewMask, ri->flags, ri->colorAttachmentCount,
     (void *)ri->pDepthAttachment, (void *)ri->pStencilAttachment);
   for (uint32_t i = 0; i < ri->colorAttachmentCount; i++) {
      const VkRenderingAttachmentInfo *x = &ri->pColorAttachments[i];
      if (!x->imageView) {
         L("  color[%u] null view", i);
         continue;
      }
      L("  color[%u] view=%p layout=%d resolveMode=0x%x load=%d store=%d clear=(%g,%g,%g,%g)", i,
        (void *)x->imageView, x->imageLayout, x->resolveMode, x->loadOp, x->storeOp, x->clearValue.color.float32[0],
        x->clearValue.color.float32[1], x->clearValue.color.float32[2], x->clearValue.color.float32[3]);
   }
   if (ri->pDepthAttachment)
      L("  depth view=%p layout=%d load=%d store=%d", (void *)ri->pDepthAttachment->imageView,
        ri->pDepthAttachment->imageLayout, ri->pDepthAttachment->loadOp, ri->pDepthAttachment->storeOp);
   if (ri->pStencilAttachment)
      L("  stencil view=%p layout=%d load=%d store=%d", (void *)ri->pStencilAttachment->imageView,
        ri->pStencilAttachment->imageLayout, ri->pStencilAttachment->loadOp, ri->pStencilAttachment->storeOp);
   next(cb, ri);
}

static void VKAPI_CALL t_vkCmdEndRenderPass(VkCommandBuffer cb)
{
   PFN_vkCmdEndRenderPass next = (PFN_vkCmdEndRenderPass)next_dev("vkCmdEndRenderPass");
   L("vkCmdEndRenderPass cb=%p", (void *)cb);
   next(cb);
}

static void VKAPI_CALL t_vkCmdEndRendering(VkCommandBuffer cb)
{
   PFN_vkCmdEndRendering next = (PFN_vkCmdEndRendering)next_dev("vkCmdEndRendering");
   L("vkCmdEndRendering cb=%p", (void *)cb);
   next(cb);
}

static void VKAPI_CALL t_vkCmdBindPipeline(VkCommandBuffer cb, VkPipelineBindPoint bp, VkPipeline p)
{
   PFN_vkCmdBindPipeline next = (PFN_vkCmdBindPipeline)next_dev("vkCmdBindPipeline");
   L("vkCmdBindPipeline cb=%p bind=%d pipeline=%p", (void *)cb, bp, (void *)p);
   next(cb, bp, p);
}

static void VKAPI_CALL t_vkCmdClearColorImage(VkCommandBuffer cb, VkImage img, VkImageLayout layout, const VkClearColorValue *col, uint32_t n, const VkImageSubresourceRange *rg)
{
   PFN_vkCmdClearColorImage next = (PFN_vkCmdClearColorImage)next_dev("vkCmdClearColorImage");
   L("vkCmdClearColorImage cb=%p image=%p layout=%d color=(%g,%g,%g,%g) ranges=%u aspect=0x%x mip=%u/%u layer=%u/%u",
     (void *)cb, (void *)img, layout, col->float32[0], col->float32[1], col->float32[2], col->float32[3], n,
     n ? rg[0].aspectMask : 0, n ? rg[0].baseMipLevel : 0, n ? rg[0].levelCount : 0, n ? rg[0].baseArrayLayer : 0,
     n ? rg[0].layerCount : 0);
   next(cb, img, layout, col, n, rg);
}

static void VKAPI_CALL t_vkCmdClearDepthStencilImage(VkCommandBuffer cb, VkImage img, VkImageLayout layout, const VkClearDepthStencilValue *v, uint32_t n, const VkImageSubresourceRange *rg)
{
   PFN_vkCmdClearDepthStencilImage next = (PFN_vkCmdClearDepthStencilImage)next_dev("vkCmdClearDepthStencilImage");
   L("vkCmdClearDepthStencilImage cb=%p image=%p layout=%d depth=%g stencil=%u ranges=%u", (void *)cb, (void *)img,
     layout, v->depth, v->stencil, n);
   next(cb, img, layout, v, n, rg);
}

static void VKAPI_CALL t_vkCmdCopyImageToBuffer(VkCommandBuffer cb, VkImage img, VkImageLayout layout, VkBuffer buf, uint32_t n, const VkBufferImageCopy *rg)
{
   PFN_vkCmdCopyImageToBuffer next = (PFN_vkCmdCopyImageToBuffer)next_dev("vkCmdCopyImageToBuffer");
   L("vkCmdCopyImageToBuffer cb=%p image=%p layout=%d buffer=%p regions=%u extent=%ux%ux%u", (void *)cb,
     (void *)img, layout, (void *)buf, n, n ? rg[0].imageExtent.width : 0, n ? rg[0].imageExtent.height : 0,
     n ? rg[0].imageExtent.depth : 0);
   next(cb, img, layout, buf, n, rg);
}

static void VKAPI_CALL t_vkCmdCopyBufferToImage(VkCommandBuffer cb, VkBuffer buf, VkImage img, VkImageLayout layout, uint32_t n, const VkBufferImageCopy *rg)
{
   PFN_vkCmdCopyBufferToImage next = (PFN_vkCmdCopyBufferToImage)next_dev("vkCmdCopyBufferToImage");
   L("vkCmdCopyBufferToImage cb=%p buffer=%p image=%p layout=%d regions=%u", (void *)cb, (void *)buf, (void *)img,
     layout, n);
   next(cb, buf, img, layout, n, rg);
}

static void VKAPI_CALL t_vkCmdCopyImage(VkCommandBuffer cb, VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl, uint32_t n, const VkImageCopy *rg)
{
   PFN_vkCmdCopyImage next = (PFN_vkCmdCopyImage)next_dev("vkCmdCopyImage");
   L("vkCmdCopyImage cb=%p src=%p (%d) dst=%p (%d) regions=%u", (void *)cb, (void *)src, sl, (void *)dst, dl, n);
   next(cb, src, sl, dst, dl, n, rg);
}

static void VKAPI_CALL t_vkCmdBlitImage(VkCommandBuffer cb, VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl, uint32_t n, const VkImageBlit *rg, VkFilter f)
{
   PFN_vkCmdBlitImage next = (PFN_vkCmdBlitImage)next_dev("vkCmdBlitImage");
   L("vkCmdBlitImage cb=%p src=%p (%d) dst=%p (%d) regions=%u filter=%d", (void *)cb, (void *)src, sl, (void *)dst,
     dl, n, f);
   next(cb, src, sl, dst, dl, n, rg, f);
}

static void VKAPI_CALL t_vkCmdPipelineBarrier(VkCommandBuffer cb, VkPipelineStageFlags s, VkPipelineStageFlags d,
                                              VkDependencyFlags df, uint32_t mc, const VkMemoryBarrier *m,
                                              uint32_t bc, const VkBufferMemoryBarrier *b, uint32_t ic,
                                              const VkImageMemoryBarrier *im)
{
   PFN_vkCmdPipelineBarrier next = (PFN_vkCmdPipelineBarrier)next_dev("vkCmdPipelineBarrier");
   L("vkCmdPipelineBarrier cb=%p src=0x%x dst=0x%x flags=0x%x mem=%u buf=%u img=%u", (void *)cb, s, d, df, mc, bc, ic);
   for (uint32_t i = 0; i < ic; i++)
      L("  img[%u] image=%p old=%d new=%d srcAcc=0x%x dstAcc=0x%x aspect=0x%x qf=%u/%u", i, (void *)im[i].image,
        im[i].oldLayout, im[i].newLayout, im[i].srcAccessMask, im[i].dstAccessMask,
        im[i].subresourceRange.aspectMask, im[i].srcQueueFamilyIndex, im[i].dstQueueFamilyIndex);
   next(cb, s, d, df, mc, m, bc, b, ic, im);
}

static void VKAPI_CALL t_vkCmdDraw(VkCommandBuffer cb, uint32_t vc, uint32_t ic, uint32_t fv, uint32_t fi)
{
   PFN_vkCmdDraw next = (PFN_vkCmdDraw)next_dev("vkCmdDraw");
   L("vkCmdDraw cb=%p vertices=%u instances=%u first=%u/%u", (void *)cb, vc, ic, fv, fi);
   next(cb, vc, ic, fv, fi);
}

static void VKAPI_CALL t_vkCmdDrawIndexed(VkCommandBuffer cb, uint32_t ic, uint32_t inst, uint32_t fi, int32_t vo, uint32_t fin)
{
   PFN_vkCmdDrawIndexed next = (PFN_vkCmdDrawIndexed)next_dev("vkCmdDrawIndexed");
   L("vkCmdDrawIndexed cb=%p indices=%u instances=%u", (void *)cb, ic, inst);
   next(cb, ic, inst, fi, vo, fin);
}

static void VKAPI_CALL t_vkCmdDispatch(VkCommandBuffer cb, uint32_t x, uint32_t y, uint32_t z)
{
   PFN_vkCmdDispatch next = (PFN_vkCmdDispatch)next_dev("vkCmdDispatch");
   L("vkCmdDispatch cb=%p groups=%u,%u,%u", (void *)cb, x, y, z);
   next(cb, x, y, z);
}

static VkResult VKAPI_CALL t_vkQueueSubmit(VkQueue q, uint32_t n, const VkSubmitInfo *si, VkFence f)
{
   PFN_vkQueueSubmit next = (PFN_vkQueueSubmit)next_dev("vkQueueSubmit");
   L("vkQueueSubmit queue=%p submits=%u fence=%p", (void *)q, n, (void *)f);
   for (uint32_t i = 0; i < n; i++)
      L("  submit[%u] waits=%u cbs=%u signals=%u", i, si[i].waitSemaphoreCount, si[i].commandBufferCount,
        si[i].signalSemaphoreCount);
   VkResult r = next(q, n, si, f);
   L("vkQueueSubmit -> %d", (int)r);
   return r;
}

static VkResult VKAPI_CALL t_vkQueueSubmit2(VkQueue q, uint32_t n, const VkSubmitInfo2 *si, VkFence f)
{
   PFN_vkQueueSubmit2 next = (PFN_vkQueueSubmit2)next_dev("vkQueueSubmit2");
   L("vkQueueSubmit2 queue=%p submits=%u fence=%p", (void *)q, n, (void *)f);
   VkResult r = next(q, n, si, f);
   L("vkQueueSubmit2 -> %d", (int)r);
   return r;
}

static VkResult VKAPI_CALL t_vkWaitForFences(VkDevice d, uint32_t n, const VkFence *f, VkBool32 all, uint64_t to)
{
   PFN_vkWaitForFences next = (PFN_vkWaitForFences)next_dev("vkWaitForFences");
   L("vkWaitForFences count=%u timeout=%llu", n, (unsigned long long)to);
   VkResult r = next(d, n, f, all, to);
   L("vkWaitForFences -> %d", (int)r);
   return r;
}

static VkResult VKAPI_CALL t_vkGetFenceStatus(VkDevice d, VkFence f)
{
   PFN_vkGetFenceStatus next = (PFN_vkGetFenceStatus)next_dev("vkGetFenceStatus");
   VkResult r = next(d, f);
   L("vkGetFenceStatus fence=%p -> %d", (void *)f, (int)r);
   return r;
}

/* ---------- dispatch ---------- */

typedef struct { const char *name; PFN_vkVoidFunction fn; } Entry;

#define E(x) { #x, (PFN_vkVoidFunction)t_##x }
static const Entry g_entries[] = {
   E(vkCreateInstance), E(vkCreateDevice), E(vkCreateImage), E(vkCreateImageView), E(vkCreateBuffer),
   E(vkAllocateMemory), E(vkCreateShaderModule), E(vkCreateRenderPass), E(vkCreateRenderPass2),
   E(vkCreateFramebuffer), E(vkCreateGraphicsPipelines), E(vkCreateComputePipelines),
   E(vkCmdBeginRenderPass), E(vkCmdBeginRendering), E(vkCmdEndRenderPass), E(vkCmdEndRendering),
   E(vkCmdBindPipeline), E(vkCmdClearColorImage), E(vkCmdClearDepthStencilImage),
   E(vkCmdCopyImageToBuffer), E(vkCmdCopyBufferToImage), E(vkCmdCopyImage), E(vkCmdBlitImage),
   E(vkCmdPipelineBarrier), E(vkCmdDraw), E(vkCmdDrawIndexed), E(vkCmdDispatch), E(vkQueueSubmit),
   E(vkQueueSubmit2), E(vkWaitForFences), E(vkGetFenceStatus),
};
#undef E

static PFN_vkVoidFunction lookup(const char *name)
{
   for (size_t i = 0; i < sizeof g_entries / sizeof g_entries[0]; i++)
      if (strcmp(g_entries[i].name, name) == 0)
         return g_entries[i].fn;
   return NULL;
}

VK_LAYER_EXPORT VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vktrace_vkGetDeviceProcAddr(VkDevice dev, const char *name)
{
   PFN_vkVoidFunction f = lookup(name);
   if (f)
      return f;
   return g_next_gdpa ? g_next_gdpa(dev, name) : NULL;
}

VK_LAYER_EXPORT VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vktrace_vkGetInstanceProcAddr(VkInstance inst, const char *name)
{
   if (strcmp(name, "vkGetInstanceProcAddr") == 0)
      return (PFN_vkVoidFunction)vktrace_vkGetInstanceProcAddr;
   if (strcmp(name, "vkGetDeviceProcAddr") == 0)
      return (PFN_vkVoidFunction)vktrace_vkGetDeviceProcAddr;
   PFN_vkVoidFunction f = lookup(name);
   if (f)
      return f;
   return g_next_gipa ? g_next_gipa(inst, name) : NULL;
}

VK_LAYER_EXPORT VKAPI_ATTR VkResult VKAPI_CALL vkNegotiateLoaderLayerInterfaceVersion(VkNegotiateLayerInterface *v)
{
   if (!g_log) {
      const char *path = getenv("VKTRACE_LOG");
      g_log = fopen(path ? path : "/tmp/vktrace.log", "a");
      if (g_log)
         L("vktrace layer loaded pid=%d", (int)getpid());
   }
   if (v->loaderLayerInterfaceVersion > 2)
      v->loaderLayerInterfaceVersion = 2;
   v->pfnGetInstanceProcAddr = vktrace_vkGetInstanceProcAddr;
   v->pfnGetDeviceProcAddr = vktrace_vkGetDeviceProcAddr;
   v->pfnGetPhysicalDeviceProcAddr = NULL;
   return VK_SUCCESS;
}
