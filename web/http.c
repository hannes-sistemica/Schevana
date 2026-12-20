// HTTP for (schevana core platform)'s platform-http-lines: the page's
// fetch, run on its main thread, which hands the response's bytes over as
// they come (library.js). A read waits for the next bytes on web_http_tick,
// which the page counts up as any response gets more.

#include <emscripten.h>
#include <emscripten/threading.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>

int web_http_start(const char *method, const char *url, const char *headers,
                   const void *body, size_t n, _Atomic uint32_t *tick);
int web_http_take(int handle, void *buffer, int capacity);
int web_http_status(int handle);
void web_http_close(int handle);

static _Atomic uint32_t web_http_tick;

int web_http_open(const char *method, const char *url, const char *headers,
                  const void *body, size_t n) {
  return web_http_start(method, url, headers, body, n, &web_http_tick);
}

// Returns how many bytes it put in buffer, waiting for some: 0 at the
// response's end, -1 where it failed.
int web_http_read(int handle, void *buffer, int capacity) {
  for (;;) {
    uint32_t tick = atomic_load(&web_http_tick);
    int n = web_http_take(handle, buffer, capacity);
    if (n != -2) return n;
    emscripten_futex_wait((void *)&web_http_tick, tick, 100);
  }
}
