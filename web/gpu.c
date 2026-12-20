// SDL3's GPU calls, as Schevana makes them, on the browser's WebGPU.
//
// WebGPU's objects live on the page's main thread, and Schevana calls
// from its own threads. So a call here only writes words into a stream:
// the device's (objects made) and each command buffer's own. The page's
// side (library.js, web_gpu_run) runs both streams at a submit, while
// the calling thread waits. An object is a number both sides know.
//
// Each op is a header word, (words << 8) | op, then its words. The ops'
// numbers are library.js's too.

#include <SDL3/SDL.h>
#include <emscripten.h>
#include <emscripten/threading.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "web.h"

enum {
  OP_SHADER = 1, OP_PIPELINE, OP_COMPUTE, OP_BUFFER, OP_TEXTURE,
  OP_RELEASE = 7,
  OP_UPLOAD_BUFFER = 10, OP_UPLOAD_TEXTURE, OP_DOWNLOAD_BUFFER,
  OP_DOWNLOAD_TEXTURE, OP_BEGIN_RENDER, OP_END_RENDER, OP_BIND_PIPELINE,
  OP_BIND_STORAGE, OP_BIND_TEXTURES, OP_PUSH_UNIFORM, OP_SCISSOR, OP_DRAW,
  OP_BEGIN_COMPUTE, OP_END_COMPUTE, OP_BIND_COMPUTE, OP_DISPATCH, OP_MIPMAPS
};

enum { STAGE_VERTEX, STAGE_FRAGMENT, STAGE_COMPUTE };

typedef struct {
  uint32_t *w;
  size_t n, cap, start;
} Stream;

static void stream_room(Stream *s, size_t more) {
  if (s->n + more > s->cap) {
    size_t cap = s->cap ? s->cap : 1024;
    while (cap < s->n + more) cap *= 2;
    s->w = realloc(s->w, cap * sizeof(uint32_t));
    s->cap = cap;
  }
}

static void op_begin(Stream *s, uint32_t op) {
  stream_room(s, 1);
  s->start = s->n;
  s->w[s->n++] = op;
}

static void op_end(Stream *s) {
  s->w[s->start] |= (uint32_t)(s->n - s->start) << 8;
}

static void put(Stream *s, uint32_t x) {
  stream_room(s, 1);
  s->w[s->n++] = x;
}

static void put_float(Stream *s, float f) {
  uint32_t x;
  memcpy(&x, &f, 4);
  put(s, x);
}

static void put_address(Stream *s, const void *p) {
  uint64_t a = (uint64_t)(uintptr_t)p;
  put(s, (uint32_t)a);
  put(s, (uint32_t)(a >> 32));
}

static void put_bytes(Stream *s, const void *p, size_t n) {
  size_t words = (n + 3) / 4;
  put(s, (uint32_t)n);
  stream_room(s, words);
  s->w[s->n + words - 1] = 0;
  memcpy(s->w + s->n, p, n);
  s->n += words;
}

struct SDL_GPUDevice { int unused; };
struct SDL_GPUShader { uint32_t id; };
struct SDL_GPUGraphicsPipeline { uint32_t id; };
struct SDL_GPUComputePipeline { uint32_t id; };
struct SDL_GPUSampler { uint32_t id; };
struct SDL_GPUBuffer { uint32_t id; };
struct SDL_GPUTexture { uint32_t id; uint32_t w, h, format; };
// A transfer buffer's downloads land in its memory when the page has
// them, after the submit: released before then, as SDL allows, its memory
// is freed only once the last has landed (pending, which the page counts
// down).
struct SDL_GPUTransferBuffer {
  _Atomic int32_t pending;
  bool released;
  uint32_t size;
  uint8_t *memory;
  SDL_GPUTransferBuffer *next;
};
// The page sets done once the GPU has finished, whenever that is: a fence
// released before then, as SDL allows, is freed only once it is done.
struct SDL_GPUFence {
  _Atomic uint32_t done;
  SDL_GPUFence *next;
};
struct SDL_GPURenderPass { SDL_GPUCommandBuffer *cb; };
struct SDL_GPUComputePass { SDL_GPUCommandBuffer *cb; };
struct SDL_GPUCopyPass { SDL_GPUCommandBuffer *cb; };
struct SDL_GPUCommandBuffer {
  Stream s;
  SDL_GPUCommandBuffer *next;
  struct SDL_GPURenderPass render;
  struct SDL_GPUComputePass compute;
  struct SDL_GPUCopyPass copy;
};

static struct SDL_GPUDevice the_device;
// The canvas's texture of the moment: number 1 on the page's side.
static struct SDL_GPUTexture swapchain = {
    1, 0, 0, SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM};

static pthread_mutex_t device_lock = PTHREAD_MUTEX_INITIALIZER;
static Stream made, released;
static _Atomic uint32_t next_id = 2;
static SDL_GPUCommandBuffer *spare;
static SDL_GPUTransferBuffer *releasing;
static SDL_GPUFence *releasing_fences;

static void free_released(void);

static uint32_t new_id(void) { return atomic_fetch_add(&next_id, 1); }

static uint32_t id_of_texture(SDL_GPUTexture *t) { return t ? t->id : 0; }

void web_gpu_run(const uint32_t *made_w, size_t made_n, const uint32_t *cmd_w,
                 size_t cmd_n, const uint32_t *released_w, size_t released_n,
                 _Atomic uint32_t *fence);

static void release(uint32_t id) {
  pthread_mutex_lock(&device_lock);
  op_begin(&released, OP_RELEASE);
  put(&released, id);
  op_end(&released);
  pthread_mutex_unlock(&device_lock);
}

// Runs what the device's stream holds, then the command buffer's (or
// none), then the releases, on the page's thread; the fence, if any, is
// set once the GPU has done that work and every download has landed.
static void run(SDL_GPUCommandBuffer *cb, SDL_GPUFence *fence) {
  pthread_mutex_lock(&device_lock);
  web_gpu_run(made.w, made.n, cb ? cb->s.w : NULL, cb ? cb->s.n : 0,
              released.w, released.n, fence ? &fence->done : NULL);
  made.n = 0;
  released.n = 0;
  free_released();
  pthread_mutex_unlock(&device_lock);
}

static void wait_fence(SDL_GPUFence *f) {
  while (!atomic_load(&f->done))
    emscripten_futex_wait((void *)&f->done, 0, 50);
}

SDL_GPUDevice *SDL_CreateGPUDevice(SDL_GPUShaderFormat formats, bool debug,
                                   const char *name) {
  return &the_device;
}

const char *SDL_GetGPUDeviceDriver(SDL_GPUDevice *device) { return "webgpu"; }

bool SDL_ClaimWindowForGPUDevice(SDL_GPUDevice *device, SDL_Window *window) {
  return true;
}

void SDL_ReleaseWindowFromGPUDevice(SDL_GPUDevice *device,
                                    SDL_Window *window) {}

SDL_GPUTextureFormat SDL_GetGPUSwapchainTextureFormat(SDL_GPUDevice *device,
                                                      SDL_Window *window) {
  return SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
}

bool SDL_WindowSupportsGPUPresentMode(SDL_GPUDevice *device,
                                      SDL_Window *window,
                                      SDL_GPUPresentMode mode) {
  return mode == SDL_GPU_PRESENTMODE_VSYNC;
}

bool SDL_SetGPUAllowedFramesInFlight(SDL_GPUDevice *device, Uint32 n) {
  return true;
}

bool SDL_SetGPUSwapchainParameters(SDL_GPUDevice *device, SDL_Window *window,
                                   SDL_GPUSwapchainComposition composition,
                                   SDL_GPUPresentMode mode) {
  return mode == SDL_GPU_PRESENTMODE_VSYNC;
}

SDL_GPUShader *SDL_CreateGPUShader(SDL_GPUDevice *device,
                                   const SDL_GPUShaderCreateInfo *info) {
  SDL_GPUShader *s = malloc(sizeof *s);
  s->id = new_id();
  pthread_mutex_lock(&device_lock);
  op_begin(&made, OP_SHADER);
  put(&made, s->id);
  put(&made, info->stage == SDL_GPU_SHADERSTAGE_VERTEX ? STAGE_VERTEX
                                                       : STAGE_FRAGMENT);
  put(&made, info->num_uniform_buffers);
  put(&made, info->num_storage_buffers);
  put(&made, info->num_samplers);
  put_bytes(&made, info->code, info->code_size);
  op_end(&made);
  pthread_mutex_unlock(&device_lock);
  return s;
}

void SDL_ReleaseGPUShader(SDL_GPUDevice *device, SDL_GPUShader *s) {
  release(s->id);
  free(s);
}

SDL_GPUGraphicsPipeline *SDL_CreateGPUGraphicsPipeline(
    SDL_GPUDevice *device, const SDL_GPUGraphicsPipelineCreateInfo *info) {
  SDL_GPUGraphicsPipeline *p = malloc(sizeof *p);
  const SDL_GPUColorTargetDescription *t =
      info->target_info.color_target_descriptions;
  const SDL_GPUColorTargetBlendState *b = &t->blend_state;
  p->id = new_id();
  pthread_mutex_lock(&device_lock);
  op_begin(&made, OP_PIPELINE);
  put(&made, p->id);
  put(&made, info->vertex_shader->id);
  put(&made, info->fragment_shader->id);
  put(&made, info->primitive_type);
  put(&made, t->format);
  put(&made, b->enable_blend);
  put(&made, b->src_color_blendfactor);
  put(&made, b->dst_color_blendfactor);
  put(&made, b->color_blend_op);
  put(&made, b->src_alpha_blendfactor);
  put(&made, b->dst_alpha_blendfactor);
  put(&made, b->alpha_blend_op);
  put(&made, b->enable_color_write_mask ? b->color_write_mask : 0xF);
  op_end(&made);
  pthread_mutex_unlock(&device_lock);
  return p;
}

void SDL_ReleaseGPUGraphicsPipeline(SDL_GPUDevice *device,
                                    SDL_GPUGraphicsPipeline *p) {
  release(p->id);
  free(p);
}

SDL_GPUComputePipeline *SDL_CreateGPUComputePipeline(
    SDL_GPUDevice *device, const SDL_GPUComputePipelineCreateInfo *info) {
  SDL_GPUComputePipeline *p = malloc(sizeof *p);
  p->id = new_id();
  pthread_mutex_lock(&device_lock);
  op_begin(&made, OP_COMPUTE);
  put(&made, p->id);
  put(&made, info->num_uniform_buffers);
  put(&made, info->num_readonly_storage_buffers);
  put(&made, info->num_readwrite_storage_buffers);
  put(&made, info->num_samplers);
  put_bytes(&made, info->code, info->code_size);
  op_end(&made);
  pthread_mutex_unlock(&device_lock);
  return p;
}

void SDL_ReleaseGPUComputePipeline(SDL_GPUDevice *device,
                                   SDL_GPUComputePipeline *p) {
  release(p->id);
  free(p);
}

SDL_GPUBuffer *SDL_CreateGPUBuffer(SDL_GPUDevice *device,
                                   const SDL_GPUBufferCreateInfo *info) {
  SDL_GPUBuffer *b = malloc(sizeof *b);
  b->id = new_id();
  pthread_mutex_lock(&device_lock);
  op_begin(&made, OP_BUFFER);
  put(&made, b->id);
  put(&made, info->size);
  op_end(&made);
  pthread_mutex_unlock(&device_lock);
  return b;
}

void SDL_ReleaseGPUBuffer(SDL_GPUDevice *device, SDL_GPUBuffer *b) {
  release(b->id);
  free(b);
}

SDL_GPUTexture *SDL_CreateGPUTexture(SDL_GPUDevice *device,
                                     const SDL_GPUTextureCreateInfo *info) {
  SDL_GPUTexture *t = malloc(sizeof *t);
  t->id = new_id();
  t->w = info->width;
  t->h = info->height;
  t->format = info->format;
  pthread_mutex_lock(&device_lock);
  op_begin(&made, OP_TEXTURE);
  put(&made, t->id);
  put(&made, info->format);
  put(&made, info->usage);
  put(&made, info->width);
  put(&made, info->height);
  put(&made, info->num_levels ? info->num_levels : 1);
  op_end(&made);
  pthread_mutex_unlock(&device_lock);
  return t;
}

void SDL_ReleaseGPUTexture(SDL_GPUDevice *device, SDL_GPUTexture *t) {
  release(t->id);
  free(t);
}

// Schevana's shaders fetch texels by their coordinates, which needs no
// sampler; mipmaps are made with one of the page's own.
SDL_GPUSampler *SDL_CreateGPUSampler(SDL_GPUDevice *device,
                                     const SDL_GPUSamplerCreateInfo *info) {
  SDL_GPUSampler *s = malloc(sizeof *s);
  s->id = 0;
  return s;
}

SDL_GPUTransferBuffer *SDL_CreateGPUTransferBuffer(
    SDL_GPUDevice *device, const SDL_GPUTransferBufferCreateInfo *info) {
  SDL_GPUTransferBuffer *t = malloc(sizeof *t);
  atomic_store(&t->pending, 0);
  t->released = false;
  t->next = NULL;
  t->size = info->size;
  t->memory = calloc(1, info->size ? info->size : 1);
  return t;
}

static void free_released(void) {
  SDL_GPUFence **f = &releasing_fences;
  while (*f) {
    SDL_GPUFence *fence = *f;
    if (atomic_load(&fence->done)) {
      *f = fence->next;
      free(fence);
    } else {
      f = &fence->next;
    }
  }
  SDL_GPUTransferBuffer **at = &releasing;
  while (*at) {
    SDL_GPUTransferBuffer *t = *at;
    if (atomic_load(&t->pending) == 0) {
      *at = t->next;
      free(t->memory);
      free(t);
    } else {
      at = &t->next;
    }
  }
}

void SDL_ReleaseGPUTransferBuffer(SDL_GPUDevice *device,
                                  SDL_GPUTransferBuffer *t) {
  pthread_mutex_lock(&device_lock);
  t->released = true;
  t->next = releasing;
  releasing = t;
  free_released();
  pthread_mutex_unlock(&device_lock);
}

// A transfer buffer is plain memory here: an upload takes its bytes as it
// is recorded, so cycling has nothing to keep apart.
void *SDL_MapGPUTransferBuffer(SDL_GPUDevice *device, SDL_GPUTransferBuffer *t,
                               bool cycle) {
  return t->memory;
}

void SDL_UnmapGPUTransferBuffer(SDL_GPUDevice *device,
                                SDL_GPUTransferBuffer *t) {}

SDL_GPUCommandBuffer *SDL_AcquireGPUCommandBuffer(SDL_GPUDevice *device) {
  SDL_GPUCommandBuffer *cb;
  pthread_mutex_lock(&device_lock);
  cb = spare;
  if (cb) spare = cb->next;
  pthread_mutex_unlock(&device_lock);
  if (!cb) cb = calloc(1, sizeof *cb);
  cb->s.n = 0;
  cb->render.cb = cb->compute.cb = cb->copy.cb = cb;
  return cb;
}

static void command_buffer_done(SDL_GPUCommandBuffer *cb) {
  pthread_mutex_lock(&device_lock);
  cb->next = spare;
  spare = cb;
  pthread_mutex_unlock(&device_lock);
}

// One canvas texture a refresh: waits for the page's next animation frame,
// or gives no texture when none comes (a hidden tab), as SDL does for a
// minimized window. Nor is there one while the GPU hasn't finished the last
// frame: a slow GPU (a software one) would otherwise queue frames in the
// browser's GPU process, which the browser's own window needs too.
bool SDL_AcquireGPUSwapchainTexture(SDL_GPUCommandBuffer *cb,
                                    SDL_Window *window,
                                    SDL_GPUTexture **texture, Uint32 *w,
                                    Uint32 *h) {
  static uint32_t last;
  uint32_t busy = atomic_load(&web_state.frames_busy);
  if (busy > 0) {
    emscripten_futex_wait((void *)&web_state.frames_busy, busy, 100);
    if (atomic_load(&web_state.frames_busy) > 0) {
      *texture = NULL;
      if (w) *w = 0;
      if (h) *h = 0;
      return true;
    }
  }
  uint32_t now = atomic_load(&web_state.frame_tick);
  if (now == last) {
    emscripten_futex_wait((void *)&web_state.frame_tick, now, 250);
    now = atomic_load(&web_state.frame_tick);
  }
  if (now == last || web_state.pixel_w == 0) {
    *texture = NULL;
    if (w) *w = 0;
    if (h) *h = 0;
    return true;
  }
  last = now;
  swapchain.w = web_state.pixel_w;
  swapchain.h = web_state.pixel_h;
  *texture = &swapchain;
  if (w) *w = swapchain.w;
  if (h) *h = swapchain.h;
  return true;
}

SDL_GPUCopyPass *SDL_BeginGPUCopyPass(SDL_GPUCommandBuffer *cb) {
  return &cb->copy;
}

void SDL_EndGPUCopyPass(SDL_GPUCopyPass *pass) {}

void SDL_UploadToGPUBuffer(SDL_GPUCopyPass *pass,
                           const SDL_GPUTransferBufferLocation *from,
                           const SDL_GPUBufferRegion *to, bool cycle) {
  Stream *s = &pass->cb->s;
  op_begin(s, OP_UPLOAD_BUFFER);
  put(s, to->buffer->id);
  put(s, to->offset);
  put_bytes(s, from->transfer_buffer->memory + from->offset, to->size);
  op_end(s);
}

static uint32_t texel_bytes(SDL_GPUTextureFormat f) {
  return f == SDL_GPU_TEXTUREFORMAT_R8_UNORM ? 1 : 4;
}

void SDL_UploadToGPUTexture(SDL_GPUCopyPass *pass,
                            const SDL_GPUTextureTransferInfo *from,
                            const SDL_GPUTextureRegion *to, bool cycle) {
  Stream *s = &pass->cb->s;
  uint32_t texel = texel_bytes(to->texture->format);
  uint32_t row = (from->pixels_per_row ? from->pixels_per_row : to->w) * texel;
  op_begin(s, OP_UPLOAD_TEXTURE);
  put(s, to->texture->id);
  put(s, to->mip_level);
  put(s, to->x);
  put(s, to->y);
  put(s, to->w);
  put(s, to->h);
  put(s, row);
  put_bytes(s, from->transfer_buffer->memory + from->offset,
            to->h ? (to->h - 1) * row + to->w * texel : 0);
  op_end(s);
}

void SDL_DownloadFromGPUBuffer(SDL_GPUCopyPass *pass,
                               const SDL_GPUBufferRegion *from,
                               const SDL_GPUTransferBufferLocation *to) {
  Stream *s = &pass->cb->s;
  op_begin(s, OP_DOWNLOAD_BUFFER);
  put(s, from->buffer->id);
  put(s, from->offset);
  put(s, from->size);
  put_address(s, to->transfer_buffer->memory + to->offset);
  atomic_fetch_add(&to->transfer_buffer->pending, 1);
  put_address(s, &to->transfer_buffer->pending);
  op_end(s);
}

void SDL_DownloadFromGPUTexture(SDL_GPUCopyPass *pass,
                                const SDL_GPUTextureRegion *from,
                                const SDL_GPUTextureTransferInfo *to) {
  Stream *s = &pass->cb->s;
  op_begin(s, OP_DOWNLOAD_TEXTURE);
  put(s, from->texture->id);
  put(s, from->mip_level);
  put(s, from->x);
  put(s, from->y);
  put(s, from->w);
  put(s, from->h);
  put(s, (to->pixels_per_row ? to->pixels_per_row : from->w) *
             texel_bytes(from->texture->format));
  put_address(s, to->transfer_buffer->memory + to->offset);
  atomic_fetch_add(&to->transfer_buffer->pending, 1);
  put_address(s, &to->transfer_buffer->pending);
  op_end(s);
}

SDL_GPURenderPass *SDL_BeginGPURenderPass(
    SDL_GPUCommandBuffer *cb, const SDL_GPUColorTargetInfo *targets,
    Uint32 n, const SDL_GPUDepthStencilTargetInfo *depth) {
  Stream *s = &cb->s;
  op_begin(s, OP_BEGIN_RENDER);
  put(s, id_of_texture(targets[0].texture));
  put(s, targets[0].mip_level);
  put(s, targets[0].load_op);
  put(s, targets[0].store_op);
  put_float(s, targets[0].clear_color.r);
  put_float(s, targets[0].clear_color.g);
  put_float(s, targets[0].clear_color.b);
  put_float(s, targets[0].clear_color.a);
  op_end(s);
  return &cb->render;
}

void SDL_EndGPURenderPass(SDL_GPURenderPass *pass) {
  op_begin(&pass->cb->s, OP_END_RENDER);
  op_end(&pass->cb->s);
}

void SDL_BindGPUGraphicsPipeline(SDL_GPURenderPass *pass,
                                 SDL_GPUGraphicsPipeline *p) {
  Stream *s = &pass->cb->s;
  op_begin(s, OP_BIND_PIPELINE);
  put(s, p->id);
  op_end(s);
}

static void bind_buffers(Stream *s, uint32_t stage, Uint32 first,
                         SDL_GPUBuffer *const *buffers, Uint32 n) {
  op_begin(s, OP_BIND_STORAGE);
  put(s, stage);
  put(s, first);
  for (Uint32 i = 0; i < n; i++) put(s, buffers[i]->id);
  op_end(s);
}

void SDL_BindGPUVertexStorageBuffers(SDL_GPURenderPass *pass, Uint32 first,
                                     SDL_GPUBuffer *const *buffers, Uint32 n) {
  bind_buffers(&pass->cb->s, STAGE_VERTEX, first, buffers, n);
}

void SDL_BindGPUFragmentStorageBuffers(SDL_GPURenderPass *pass, Uint32 first,
                                       SDL_GPUBuffer *const *buffers,
                                       Uint32 n) {
  bind_buffers(&pass->cb->s, STAGE_FRAGMENT, first, buffers, n);
}

void SDL_BindGPUFragmentSamplers(SDL_GPURenderPass *pass, Uint32 first,
                                 const SDL_GPUTextureSamplerBinding *bindings,
                                 Uint32 n) {
  Stream *s = &pass->cb->s;
  op_begin(s, OP_BIND_TEXTURES);
  put(s, STAGE_FRAGMENT);
  put(s, first);
  for (Uint32 i = 0; i < n; i++) put(s, id_of_texture(bindings[i].texture));
  op_end(s);
}

static void push_uniform(SDL_GPUCommandBuffer *cb, uint32_t stage,
                         Uint32 slot, const void *data, Uint32 length) {
  Stream *s = &cb->s;
  op_begin(s, OP_PUSH_UNIFORM);
  put(s, stage);
  put(s, slot);
  put_bytes(s, data, length);
  op_end(s);
}

void SDL_PushGPUVertexUniformData(SDL_GPUCommandBuffer *cb, Uint32 slot,
                                  const void *data, Uint32 length) {
  push_uniform(cb, STAGE_VERTEX, slot, data, length);
}

void SDL_PushGPUFragmentUniformData(SDL_GPUCommandBuffer *cb, Uint32 slot,
                                    const void *data, Uint32 length) {
  push_uniform(cb, STAGE_FRAGMENT, slot, data, length);
}

void SDL_PushGPUComputeUniformData(SDL_GPUCommandBuffer *cb, Uint32 slot,
                                   const void *data, Uint32 length) {
  push_uniform(cb, STAGE_COMPUTE, slot, data, length);
}

void SDL_SetGPUScissor(SDL_GPURenderPass *pass, const SDL_Rect *r) {
  Stream *s = &pass->cb->s;
  op_begin(s, OP_SCISSOR);
  put(s, (uint32_t)r->x);
  put(s, (uint32_t)r->y);
  put(s, (uint32_t)r->w);
  put(s, (uint32_t)r->h);
  op_end(s);
}

void SDL_DrawGPUPrimitives(SDL_GPURenderPass *pass, Uint32 vertices,
                           Uint32 instances, Uint32 first_vertex,
                           Uint32 first_instance) {
  Stream *s = &pass->cb->s;
  op_begin(s, OP_DRAW);
  put(s, vertices);
  put(s, instances);
  put(s, first_vertex);
  put(s, first_instance);
  op_end(s);
}

SDL_GPUComputePass *SDL_BeginGPUComputePass(
    SDL_GPUCommandBuffer *cb,
    const SDL_GPUStorageTextureReadWriteBinding *textures, Uint32 texture_n,
    const SDL_GPUStorageBufferReadWriteBinding *buffers, Uint32 buffer_n) {
  Stream *s = &cb->s;
  op_begin(s, OP_BEGIN_COMPUTE);
  for (Uint32 i = 0; i < buffer_n; i++) put(s, buffers[i].buffer->id);
  op_end(s);
  return &cb->compute;
}

void SDL_EndGPUComputePass(SDL_GPUComputePass *pass) {
  op_begin(&pass->cb->s, OP_END_COMPUTE);
  op_end(&pass->cb->s);
}

void SDL_BindGPUComputePipeline(SDL_GPUComputePass *pass,
                                SDL_GPUComputePipeline *p) {
  Stream *s = &pass->cb->s;
  op_begin(s, OP_BIND_COMPUTE);
  put(s, p->id);
  op_end(s);
}

void SDL_BindGPUComputeStorageBuffers(SDL_GPUComputePass *pass, Uint32 first,
                                      SDL_GPUBuffer *const *buffers,
                                      Uint32 n) {
  bind_buffers(&pass->cb->s, STAGE_COMPUTE, first, buffers, n);
}

void SDL_DispatchGPUCompute(SDL_GPUComputePass *pass, Uint32 x, Uint32 y,
                            Uint32 z) {
  Stream *s = &pass->cb->s;
  op_begin(s, OP_DISPATCH);
  put(s, x);
  put(s, y);
  put(s, z);
  op_end(s);
}

void SDL_GenerateMipmapsForGPUTexture(SDL_GPUCommandBuffer *cb,
                                      SDL_GPUTexture *t) {
  op_begin(&cb->s, OP_MIPMAPS);
  put(&cb->s, t->id);
  op_end(&cb->s);
}

bool SDL_SubmitGPUCommandBuffer(SDL_GPUCommandBuffer *cb) {
  run(cb, NULL);
  command_buffer_done(cb);
  return true;
}

SDL_GPUFence *SDL_SubmitGPUCommandBufferAndAcquireFence(
    SDL_GPUCommandBuffer *cb) {
  SDL_GPUFence *f = calloc(1, sizeof *f);
  run(cb, f);
  command_buffer_done(cb);
  return f;
}

bool SDL_QueryGPUFence(SDL_GPUDevice *device, SDL_GPUFence *f) {
  return atomic_load(&f->done) != 0;
}

bool SDL_WaitForGPUFences(SDL_GPUDevice *device, bool all,
                          SDL_GPUFence *const *fences, Uint32 n) {
  if (all) {
    for (Uint32 i = 0; i < n; i++) wait_fence(fences[i]);
    return true;
  }
  for (;;) {
    for (Uint32 i = 0; i < n; i++)
      if (atomic_load(&fences[i]->done)) return true;
    emscripten_futex_wait((void *)&fences[0]->done, 0, 1);
  }
}

void SDL_ReleaseGPUFence(SDL_GPUDevice *device, SDL_GPUFence *f) {
  pthread_mutex_lock(&device_lock);
  f->next = releasing_fences;
  releasing_fences = f;
  free_released();
  pthread_mutex_unlock(&device_lock);
}

bool SDL_WaitForGPUIdle(SDL_GPUDevice *device) {
  struct SDL_GPUFence f = {0};
  run(NULL, &f);
  wait_fence(&f);
  return true;
}
