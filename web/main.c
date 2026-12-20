// Boots Chez in the browser and starts web/start.ss. The page has no
// shared libraries: everything Schevana binds is linked in, and its names
// are registered here, where foreign-procedure finds them.

#include <SDL3/SDL.h>
#include <emscripten.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#include <poll.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>

#include "scheme.h"

void *FcConfigGetCurrent(void);
int FcGetVersion(void);
void *FcNameParse(const char *);
int FcConfigSubstitute(void *, void *, int);
void FcDefaultSubstitute(void *);
void *FcFontMatch(void *, void *, int *);
int FcPatternGetString(void *, const char *, int, const char **);
int FcPatternGetInteger(void *, const char *, int, int *);
void FcPatternDestroy(void *);

int web_http_open(const char *, const char *, const char *, const void *,
                  size_t);
int web_http_read(int, void *, int);
int web_http_status(int);
void web_http_close(int);

#define NAMES(X)                                                          \
  X(close) X(uname) X(getpid) X(socket) X(bind)          \
  X(listen) X(accept) X(recv) X(send) X(poll) X(signal)                   \
  X(FT_Init_FreeType) X(FT_Library_Version) X(FT_New_Face)                \
  X(FT_Set_Char_Size) X(FT_Set_Transform) X(FT_Load_Char)                 \
  X(FT_Get_First_Char) X(FT_Get_Next_Char)                                \
  X(FcConfigGetCurrent) X(FcGetVersion) X(FcNameParse)                    \
  X(FcConfigSubstitute) X(FcDefaultSubstitute) X(FcFontMatch)             \
  X(FcPatternGetString) X(FcPatternGetInteger) X(FcPatternDestroy)        \
  X(SDL_Init) X(SDL_Quit) X(SDL_GetError) X(SDL_SetHint) X(SDL_GetVersion) \
  X(SDL_GetCurrentVideoDriver) X(SDL_GetTicksNS)                          \
  X(SDL_GetNumLogicalCPUCores) X(SDL_free)                                \
  X(SDL_CreateWindow) X(SDL_DestroyWindow) X(SDL_SetWindowTitle)          \
  X(SDL_GetWindowSize) X(SDL_GetWindowSizeInPixels)                       \
  X(SDL_GetWindowDisplayScale) X(SDL_GetWindowFlags)                      \
  X(SDL_SetWindowMinimumSize) X(SDL_SetWindowSize)                        \
  X(SDL_SetWindowPosition) X(SDL_ShowWindow) X(SDL_MaximizeWindow)        \
  X(SDL_RestoreWindow) X(SDL_MinimizeWindow) X(SDL_ShowWindowSystemMenu)  \
  X(SDL_SetWindowHitTest) X(SDL_SetWindowIcon) X(SDL_SetWindowFullscreen) \
  X(SDL_GetDisplayForWindow) X(SDL_GetCurrentDisplayMode)                 \
  X(SDL_GetSystemTheme) X(SDL_GetWindowProperties)                        \
  X(SDL_GetPointerProperty) X(SDL_GetNumberProperty)                      \
  X(SDL_GetStringProperty) X(SDL_CreateSurfaceFrom) X(SDL_DestroySurface) \
  X(SDL_CreateSystemCursor) X(SDL_SetCursor) X(SDL_GetClipboardText)      \
  X(SDL_SetClipboardText) X(SDL_PollEvent) X(SDL_WaitEventTimeout)        \
  X(SDL_PushEvent) X(SDL_RegisterEvents) X(SDL_GetModState)               \
  X(SDL_StartTextInput)                                                   \
  X(SDL_CreateGPUDevice) X(SDL_GetGPUDeviceDriver)                        \
  X(SDL_ClaimWindowForGPUDevice)                                          \
  X(SDL_ReleaseWindowFromGPUDevice) X(SDL_GetGPUSwapchainTextureFormat)   \
  X(SDL_WindowSupportsGPUPresentMode) X(SDL_SetGPUAllowedFramesInFlight)  \
  X(SDL_SetGPUSwapchainParameters) X(SDL_CreateGPUShader)                 \
  X(SDL_ReleaseGPUShader) X(SDL_CreateGPUGraphicsPipeline)                \
  X(SDL_ReleaseGPUGraphicsPipeline) X(SDL_CreateGPUComputePipeline)       \
  X(SDL_ReleaseGPUComputePipeline) X(SDL_CreateGPUBuffer)                 \
  X(SDL_ReleaseGPUBuffer) X(SDL_CreateGPUTexture) X(SDL_ReleaseGPUTexture) \
  X(SDL_CreateGPUSampler) X(SDL_CreateGPUTransferBuffer)                  \
  X(SDL_ReleaseGPUTransferBuffer) X(SDL_MapGPUTransferBuffer)             \
  X(SDL_UnmapGPUTransferBuffer) X(SDL_AcquireGPUCommandBuffer)            \
  X(SDL_AcquireGPUSwapchainTexture) X(SDL_BeginGPUCopyPass)               \
  X(SDL_EndGPUCopyPass) X(SDL_UploadToGPUBuffer) X(SDL_UploadToGPUTexture) \
  X(SDL_DownloadFromGPUBuffer) X(SDL_DownloadFromGPUTexture)              \
  X(SDL_BeginGPURenderPass) X(SDL_EndGPURenderPass)                       \
  X(SDL_BindGPUGraphicsPipeline) X(SDL_BindGPUVertexStorageBuffers)       \
  X(SDL_BindGPUFragmentStorageBuffers) X(SDL_BindGPUFragmentSamplers)     \
  X(SDL_PushGPUVertexUniformData) X(SDL_PushGPUFragmentUniformData)       \
  X(SDL_PushGPUComputeUniformData) X(SDL_SetGPUScissor)                   \
  X(SDL_DrawGPUPrimitives) X(SDL_BeginGPUComputePass)                     \
  X(SDL_EndGPUComputePass) X(SDL_BindGPUComputePipeline)                  \
  X(SDL_BindGPUComputeStorageBuffers) X(SDL_DispatchGPUCompute)           \
  X(SDL_GenerateMipmapsForGPUTexture) X(SDL_SubmitGPUCommandBuffer)       \
  X(SDL_SubmitGPUCommandBufferAndAcquireFence) X(SDL_QueryGPUFence)       \
  X(SDL_WaitForGPUFences) X(SDL_ReleaseGPUFence) X(SDL_WaitForGPUIdle)     \
  X(web_http_open) X(web_http_read) X(web_http_status) X(web_http_close)

#define REGISTER(name) Sforeign_symbol(#name, (void *)name);

extern double web_clock_origin;
int web_clock_gettime(clockid_t clock, struct timespec *t);

// main [--boot FOLDER] [SCRIPT ARG ...]: the boot files from FOLDER
// (/boot, where the page keeps them), then SCRIPT (web/start.ss) with
// ARGs as its command line.
int main(int argc, const char **argv) {
  const char *boot = "/boot";
  const char *script = "/schevana/web/start.ss";
  char petite[512], scheme[512];
  int status;
  web_clock_origin = emscripten_get_now();
  // what (schevana base) reads to know it runs in a browser
  setenv("SCHEVANA_WEB", "1", 1);
  argv++, argc--;
  if (argc >= 2 && strcmp(argv[0], "--boot") == 0) {
    boot = argv[1];
    argv += 2, argc -= 2;
  }
  if (argc >= 1) {
    script = argv[0];
    argv++, argc--;
  }
  snprintf(petite, sizeof petite, "%s/petite.boot", boot);
  snprintf(scheme, sizeof scheme, "%s/scheme.boot", boot);
  fprintf(stderr, "chez: booting from %s\n", boot);
  Sscheme_init(NULL);
  Sregister_boot_file(petite);
  Sregister_boot_file(scheme);
  Sbuild_heap(NULL, NULL);
  fprintf(stderr, "chez: heap built, running %s\n", script);
  NAMES(REGISTER)
  Sforeign_symbol("clock_gettime", (void *)web_clock_gettime);
  Sforeign_symbol("SDL_memcpy", (void *)memcpy);
  Sforeign_symbol("SDL_memset", (void *)memset);
  {
    const char *args[argc + 1];
    args[0] = script;
    for (int i = 0; i < argc; i++) args[i + 1] = argv[i];
    status = Sscheme_script(script, argc + 1, args);
  }
  Sscheme_deinit();
  return status;
}
