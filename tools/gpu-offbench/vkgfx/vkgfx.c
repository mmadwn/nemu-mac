#include <vulkan/vulkan.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "vert_spv.h"
#include "frag_spv.h"

#define VK_CHECK(x) do { VkResult r_ = (x); if (r_ != VK_SUCCESS) { \
  fprintf(stderr, "vk fail %d line %d\n", (int)r_, __LINE__); return 1; } } while (0)

static double now_s(void) {
  struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec + ts.tv_nsec / 1e9;
}

static VkShaderModule module(VkDevice dev, const uint32_t *code, unsigned len) {
  VkShaderModuleCreateInfo ci; memset(&ci, 0, sizeof(ci));
  ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
  ci.codeSize = len; ci.pCode = code;
  VkShaderModule m; vkCreateShaderModule(dev, &ci, NULL, &m);
  return m;
}

int main(int argc, char **argv) {
  int seconds = argc > 1 ? atoi(argv[1]) : 30;
  int draws = argc > 2 ? atoi(argv[2]) : 32;
  const uint32_t W = 1024, H = 1024;

  VkApplicationInfo app; memset(&app, 0, sizeof(app));
  app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
  app.pApplicationName = "nemu-vkgfx";
  app.apiVersion = VK_API_VERSION_1_1;
  VkInstanceCreateInfo ici; memset(&ici, 0, sizeof(ici));
  ici.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
  ici.pApplicationInfo = &app;
  VkInstance inst;
  VK_CHECK(vkCreateInstance(&ici, NULL, &inst));

  uint32_t n = 0;
  VK_CHECK(vkEnumeratePhysicalDevices(inst, &n, NULL));
  if (!n) { fprintf(stderr, "no device\n"); return 2; }
  VkPhysicalDevice *pds = malloc(n * sizeof(*pds));
  vkEnumeratePhysicalDevices(inst, &n, pds);
  VkPhysicalDevice pd = pds[0];
  VkPhysicalDeviceProperties props;
  vkGetPhysicalDeviceProperties(pd, &props);
  printf("device=%s api=%u.%u.%u\n", props.deviceName,
         VK_VERSION_MAJOR(props.apiVersion), VK_VERSION_MINOR(props.apiVersion),
         VK_VERSION_PATCH(props.apiVersion));
  fflush(stdout);

  uint32_t qn = 0;
  vkGetPhysicalDeviceQueueFamilyProperties(pd, &qn, NULL);
  VkQueueFamilyProperties *qp = malloc(qn * sizeof(*qp));
  vkGetPhysicalDeviceQueueFamilyProperties(pd, &qn, qp);
  int qf = -1;
  for (uint32_t i = 0; i < qn; i++)
    if (qp[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) { qf = (int)i; break; }
  if (qf < 0) { fprintf(stderr, "no graphics queue\n"); return 3; }

  float prio = 1.0f;
  VkDeviceQueueCreateInfo qci; memset(&qci, 0, sizeof(qci));
  qci.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
  qci.queueFamilyIndex = (uint32_t)qf; qci.queueCount = 1; qci.pQueuePriorities = &prio;
  VkDeviceCreateInfo dci; memset(&dci, 0, sizeof(dci));
  dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
  dci.queueCreateInfoCount = 1; dci.pQueueCreateInfos = &qci;
  VkDevice dev;
  VK_CHECK(vkCreateDevice(pd, &dci, NULL, &dev));
  VkQueue queue; vkGetDeviceQueue(dev, (uint32_t)qf, 0, &queue);

  VkImageCreateInfo ic; memset(&ic, 0, sizeof(ic));
  ic.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
  ic.imageType = VK_IMAGE_TYPE_2D;
  ic.format = VK_FORMAT_R8G8B8A8_UNORM;
  ic.extent.width = W; ic.extent.height = H; ic.extent.depth = 1;
  ic.mipLevels = 1; ic.arrayLayers = 1;
  ic.samples = VK_SAMPLE_COUNT_1_BIT;
  ic.tiling = VK_IMAGE_TILING_OPTIMAL;
  ic.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
  ic.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
  VkImage img;
  VK_CHECK(vkCreateImage(dev, &ic, NULL, &img));
  VkMemoryRequirements mr;
  vkGetImageMemoryRequirements(dev, img, &mr);
  VkPhysicalDeviceMemoryProperties mp;
  vkGetPhysicalDeviceMemoryProperties(pd, &mp);
  uint32_t mt = 0;
  for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
    if ((mr.memoryTypeBits & (1u << i)) &&
        (mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)) { mt = i; break; }
  }
  VkMemoryAllocateInfo mai; memset(&mai, 0, sizeof(mai));
  mai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
  mai.allocationSize = mr.size; mai.memoryTypeIndex = mt;
  VkDeviceMemory mem;
  VK_CHECK(vkAllocateMemory(dev, &mai, NULL, &mem));
  VK_CHECK(vkBindImageMemory(dev, img, mem, 0));

  VkImageViewCreateInfo vci; memset(&vci, 0, sizeof(vci));
  vci.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
  vci.image = img; vci.viewType = VK_IMAGE_VIEW_TYPE_2D;
  vci.format = VK_FORMAT_R8G8B8A8_UNORM;
  vci.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
  vci.subresourceRange.levelCount = 1;
  vci.subresourceRange.layerCount = 1;
  VkImageView view;
  VK_CHECK(vkCreateImageView(dev, &vci, NULL, &view));

  VkAttachmentDescription att; memset(&att, 0, sizeof(att));
  att.format = VK_FORMAT_R8G8B8A8_UNORM;
  att.samples = VK_SAMPLE_COUNT_1_BIT;
  att.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
  att.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
  att.stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
  att.stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
  att.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
  att.finalLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
  VkAttachmentReference ref = { 0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
  VkSubpassDescription sp; memset(&sp, 0, sizeof(sp));
  sp.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
  sp.colorAttachmentCount = 1; sp.pColorAttachments = &ref;
  VkRenderPassCreateInfo rpci; memset(&rpci, 0, sizeof(rpci));
  rpci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
  rpci.attachmentCount = 1; rpci.pAttachments = &att;
  rpci.subpassCount = 1; rpci.pSubpasses = &sp;
  VkRenderPass rp;
  VK_CHECK(vkCreateRenderPass(dev, &rpci, NULL, &rp));

  VkFramebufferCreateInfo fci; memset(&fci, 0, sizeof(fci));
  fci.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
  fci.renderPass = rp; fci.attachmentCount = 1; fci.pAttachments = &view;
  fci.width = W; fci.height = H; fci.layers = 1;
  VkFramebuffer fb;
  VK_CHECK(vkCreateFramebuffer(dev, &fci, NULL, &fb));

  VkShaderModule vs = module(dev, vert_spv, vert_spv_len);
  VkShaderModule fs = module(dev, frag_spv, frag_spv_len);
  VkPipelineShaderStageCreateInfo stages[2];
  memset(stages, 0, sizeof(stages));
  stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
  stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT; stages[0].module = vs; stages[0].pName = "main";
  stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
  stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT; stages[1].module = fs; stages[1].pName = "main";

  VkPipelineVertexInputStateCreateInfo vi; memset(&vi, 0, sizeof(vi));
  vi.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
  VkPipelineInputAssemblyStateCreateInfo ia; memset(&ia, 0, sizeof(ia));
  ia.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
  ia.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
  VkViewport vp = { 0, 0, (float)W, (float)H, 0.0f, 1.0f };
  VkRect2D sc = { { 0, 0 }, { W, H } };
  VkPipelineViewportStateCreateInfo vps; memset(&vps, 0, sizeof(vps));
  vps.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
  vps.viewportCount = 1; vps.pViewports = &vp;
  vps.scissorCount = 1; vps.pScissors = &sc;
  VkPipelineRasterizationStateCreateInfo rs; memset(&rs, 0, sizeof(rs));
  rs.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
  rs.polygonMode = VK_POLYGON_MODE_FILL;
  rs.cullMode = VK_CULL_MODE_NONE;
  rs.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
  rs.lineWidth = 1.0f;
  VkPipelineMultisampleStateCreateInfo ms; memset(&ms, 0, sizeof(ms));
  ms.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
  ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
  VkPipelineColorBlendAttachmentState cba; memset(&cba, 0, sizeof(cba));
  cba.colorWriteMask = 0xf;
  VkPipelineColorBlendStateCreateInfo cb; memset(&cb, 0, sizeof(cb));
  cb.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
  cb.attachmentCount = 1; cb.pAttachments = &cba;
  VkPushConstantRange pcr;
  pcr.stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT;
  pcr.offset = 0; pcr.size = sizeof(float);
  VkPipelineLayoutCreateInfo plci; memset(&plci, 0, sizeof(plci));
  plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
  plci.pushConstantRangeCount = 1; plci.pPushConstantRanges = &pcr;
  VkPipelineLayout pl;
  VK_CHECK(vkCreatePipelineLayout(dev, &plci, NULL, &pl));
  VkGraphicsPipelineCreateInfo gp; memset(&gp, 0, sizeof(gp));
  gp.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
  gp.stageCount = 2; gp.pStages = stages;
  gp.pVertexInputState = &vi; gp.pInputAssemblyState = &ia;
  gp.pViewportState = &vps; gp.pRasterizationState = &rs;
  gp.pMultisampleState = &ms; gp.pColorBlendState = &cb;
  gp.layout = pl; gp.renderPass = rp; gp.subpass = 0;
  VkPipeline pipe;
  VK_CHECK(vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &gp, NULL, &pipe));

  VkCommandPoolCreateInfo cpi; memset(&cpi, 0, sizeof(cpi));
  cpi.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
  cpi.queueFamilyIndex = (uint32_t)qf;
  VkCommandPool cp;
  VK_CHECK(vkCreateCommandPool(dev, &cpi, NULL, &cp));
  VkCommandBufferAllocateInfo cbi; memset(&cbi, 0, sizeof(cbi));
  cbi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
  cbi.commandPool = cp; cbi.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY; cbi.commandBufferCount = 1;
  VkCommandBuffer cmd;
  VK_CHECK(vkAllocateCommandBuffers(dev, &cbi, &cmd));
  VkCommandBufferBeginInfo cbbi; memset(&cbbi, 0, sizeof(cbbi));
  cbbi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
  cbbi.flags = VK_COMMAND_BUFFER_USAGE_SIMULTANEOUS_USE_BIT;
  VK_CHECK(vkBeginCommandBuffer(cmd, &cbbi));
  VkClearValue clear; memset(&clear, 0, sizeof(clear));
  VkRenderPassBeginInfo rbi; memset(&rbi, 0, sizeof(rbi));
  rbi.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO;
  rbi.renderPass = rp; rbi.framebuffer = fb;
  rbi.renderArea = sc; rbi.clearValueCount = 1; rbi.pClearValues = &clear;
  vkCmdBeginRenderPass(cmd, &rbi, VK_SUBPASS_CONTENTS_INLINE);
  vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipe);
  for (int i = 0; i < draws; i++) {
    float seed = (float)i * 0.001f;
    vkCmdPushConstants(cmd, pl, VK_SHADER_STAGE_FRAGMENT_BIT, 0, sizeof(seed), &seed);
    vkCmdDraw(cmd, 3, 1, 0, 0);
  }
  vkCmdEndRenderPass(cmd);
  VK_CHECK(vkEndCommandBuffer(cmd));

  VkFenceCreateInfo fci2; memset(&fci2, 0, sizeof(fci2));
  fci2.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
  VkFence fence;
  VK_CHECK(vkCreateFence(dev, &fci2, NULL, &fence));
  VkSubmitInfo si; memset(&si, 0, sizeof(si));
  si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
  si.commandBufferCount = 1; si.pCommandBuffers = &cmd;

  double t0 = now_s(), last = t0;
  unsigned long long frames = 0;
  const double pixels_per_frame = (double)W * H * draws;
  while (now_s() - t0 < seconds) {
    VK_CHECK(vkResetFences(dev, 1, &fence));
    VK_CHECK(vkQueueSubmit(queue, 1, &si, fence));
    VK_CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, UINT64_MAX));
    frames++;
    double t = now_s();
    if (t - last >= 1.0) {
      printf("t=%.0fs frames=%llu mpix_s=%.0f\n", t - t0, frames,
             frames * pixels_per_frame / (t - t0) / 1e6);
      fflush(stdout);
      last = t;
    }
  }
  double dur = now_s() - t0;
  printf("DONE %.1fs frames=%llu draws=%d mpix_s=%.0f frames_s=%.1f\n",
         dur, frames, draws, frames * pixels_per_frame / dur / 1e6, frames / dur);

  /* Read back one pixel: proves the fragment shader actually ran. */
  VkBufferCreateInfo rb; memset(&rb, 0, sizeof(rb));
  rb.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
  rb.size = 4; rb.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
  VkBuffer rbuf;
  VK_CHECK(vkCreateBuffer(dev, &rb, NULL, &rbuf));
  VkMemoryRequirements rmr;
  vkGetBufferMemoryRequirements(dev, rbuf, &rmr);
  uint32_t rmt = 0;
  for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
    VkMemoryPropertyFlags f = mp.memoryTypes[i].propertyFlags;
    if ((rmr.memoryTypeBits & (1u << i)) && (f & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) &&
        (f & VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)) { rmt = i; break; }
  }
  VkMemoryAllocateInfo rma; memset(&rma, 0, sizeof(rma));
  rma.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
  rma.allocationSize = rmr.size; rma.memoryTypeIndex = rmt;
  VkDeviceMemory rmem;
  VK_CHECK(vkAllocateMemory(dev, &rma, NULL, &rmem));
  VK_CHECK(vkBindBufferMemory(dev, rbuf, rmem, 0));
  VK_CHECK(vkResetCommandPool(dev, cp, 0));
  VkCommandBufferBeginInfo rb2; memset(&rb2, 0, sizeof(rb2));
  rb2.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
  VK_CHECK(vkBeginCommandBuffer(cmd, &rb2));
  VkImageMemoryBarrier ib; memset(&ib, 0, sizeof(ib));
  ib.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
  ib.oldLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
  ib.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
  ib.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
  ib.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
  ib.image = img;
  ib.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
  ib.subresourceRange.levelCount = 1;
  ib.subresourceRange.layerCount = 1;
  ib.srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
  ib.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
  vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                       VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &ib);
  VkBufferImageCopy bc; memset(&bc, 0, sizeof(bc));
  bc.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
  bc.imageSubresource.layerCount = 1;
  bc.imageExtent.width = 1; bc.imageExtent.height = 1; bc.imageExtent.depth = 1;
  vkCmdCopyImageToBuffer(cmd, img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, rbuf, 1, &bc);
  VK_CHECK(vkEndCommandBuffer(cmd));
  VkSubmitInfo si2; memset(&si2, 0, sizeof(si2));
  si2.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
  si2.commandBufferCount = 1; si2.pCommandBuffers = &cmd;
  VK_CHECK(vkResetFences(dev, 1, &fence));
  VK_CHECK(vkQueueSubmit(queue, 1, &si2, fence));
  VK_CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, UINT64_MAX));
  void *rdata = NULL;
  VK_CHECK(vkMapMemory(dev, rmem, 0, 4, 0, &rdata));
  unsigned char px[4]; memcpy(px, rdata, 4);
  printf("readback px=%u,%u,%u,%u\n", px[0], px[1], px[2], px[3]);
  vkUnmapMemory(dev, rmem);
  return 0;
}
