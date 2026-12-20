// SDL3's window, events, clipboard and clock, as Schevana calls them, on a
// canvas. The page's main thread puts its events in a queue here
// (web_event_...), and Schevana's threads take them as SDL_Events.

#include <SDL3/SDL.h>
#include <emscripten.h>
#include <emscripten/threading.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "web.h"

struct web_state web_state = {.scale_milli = 1000, .refresh_milli = 60000};

struct SDL_Window { int unused; };
struct SDL_Cursor { int shape; };

static struct SDL_Window the_window;

void web_set_title(const char *title);
void web_set_cursor(int shape);
void web_set_clipboard(const char *text);
void web_set_fullscreen(int on);

EMSCRIPTEN_KEEPALIVE struct web_state *web_state_address(void) {
  return &web_state;
}

// ------------------------------------------------------------- events

#define QUEUE 1024

static pthread_mutex_t queue_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t queue_filled = PTHREAD_COND_INITIALIZER;
static SDL_Event queue[QUEUE];
static int queue_head, queue_n;
static Uint32 next_event_type = SDL_EVENT_USER;
static SDL_Keymod mods;

// A text event's text lives until this ring comes round again: Schevana
// reads it as soon as it takes the event.
static char *texts[64];
static int text_next;

static void enqueue(const SDL_Event *e) {
  pthread_mutex_lock(&queue_lock);
  if (queue_n < QUEUE) {
    queue[(queue_head + queue_n) % QUEUE] = *e;
    queue_n++;
  }
  pthread_cond_broadcast(&queue_filled);
  pthread_mutex_unlock(&queue_lock);
}

static void event_head(SDL_Event *e, Uint32 type) {
  memset(e, 0, sizeof *e);
  e->common.type = type;
  e->common.timestamp = SDL_GetTicksNS();
}

EMSCRIPTEN_KEEPALIVE void web_event_key(int down, Uint32 key, Uint32 scancode,
                                        int new_mods, int repeat) {
  SDL_Event e;
  mods = (SDL_Keymod)new_mods;
  event_head(&e, down ? SDL_EVENT_KEY_DOWN : SDL_EVENT_KEY_UP);
  e.key.windowID = 1;
  e.key.scancode = (SDL_Scancode)scancode;
  e.key.key = key;
  e.key.mod = mods;
  e.key.down = down;
  e.key.repeat = repeat;
  enqueue(&e);
}

// Takes text, a string the page allocated.
EMSCRIPTEN_KEEPALIVE void web_event_text(char *text) {
  SDL_Event e;
  pthread_mutex_lock(&queue_lock);
  free(texts[text_next]);
  texts[text_next] = text;
  text_next = (text_next + 1) % 64;
  pthread_mutex_unlock(&queue_lock);
  event_head(&e, SDL_EVENT_TEXT_INPUT);
  e.text.windowID = 1;
  e.text.text = text;
  enqueue(&e);
}

EMSCRIPTEN_KEEPALIVE void web_event_motion(float x, float y, float dx,
                                           float dy, Uint32 buttons,
                                           int new_mods) {
  SDL_Event e;
  mods = (SDL_Keymod)new_mods;
  event_head(&e, SDL_EVENT_MOUSE_MOTION);
  e.motion.windowID = 1;
  e.motion.state = buttons;
  e.motion.x = x;
  e.motion.y = y;
  e.motion.xrel = dx;
  e.motion.yrel = dy;
  enqueue(&e);
}

EMSCRIPTEN_KEEPALIVE void web_event_button(int down, int button, int clicks,
                                           float x, float y, int new_mods) {
  SDL_Event e;
  mods = (SDL_Keymod)new_mods;
  event_head(&e, down ? SDL_EVENT_MOUSE_BUTTON_DOWN : SDL_EVENT_MOUSE_BUTTON_UP);
  e.button.windowID = 1;
  e.button.button = (Uint8)button;
  e.button.down = down;
  e.button.clicks = (Uint8)clicks;
  e.button.x = x;
  e.button.y = y;
  enqueue(&e);
}

EMSCRIPTEN_KEEPALIVE void web_event_wheel(float dx, float dy, float x,
                                          float y) {
  SDL_Event e;
  event_head(&e, SDL_EVENT_MOUSE_WHEEL);
  e.wheel.windowID = 1;
  e.wheel.x = dx;
  e.wheel.y = dy;
  e.wheel.direction = SDL_MOUSEWHEEL_NORMAL;
  e.wheel.mouse_x = x;
  e.wheel.mouse_y = y;
  enqueue(&e);
}

EMSCRIPTEN_KEEPALIVE void web_event_plain(Uint32 type, int a, int b) {
  SDL_Event e;
  event_head(&e, type);
  e.window.windowID = 1;
  e.window.data1 = a;
  e.window.data2 = b;
  enqueue(&e);
}

static bool take(SDL_Event *event) {
  if (queue_n == 0) return false;
  if (event) {
    *event = queue[queue_head];
    queue_head = (queue_head + 1) % QUEUE;
    queue_n--;
  }
  return true;
}

bool SDL_PollEvent(SDL_Event *event) {
  bool got;
  pthread_mutex_lock(&queue_lock);
  got = take(event);
  pthread_mutex_unlock(&queue_lock);
  return got;
}

bool SDL_WaitEventTimeout(SDL_Event *event, Sint32 ms) {
  bool got;
  pthread_mutex_lock(&queue_lock);
  if (queue_n == 0) {
    if (ms < 0) {
      while (queue_n == 0) pthread_cond_wait(&queue_filled, &queue_lock);
    } else {
      struct timespec until;
      clock_gettime(CLOCK_REALTIME, &until);
      until.tv_sec += ms / 1000;
      until.tv_nsec += (long)(ms % 1000) * 1000000;
      if (until.tv_nsec >= 1000000000) {
        until.tv_sec++;
        until.tv_nsec -= 1000000000;
      }
      while (queue_n == 0 &&
             pthread_cond_timedwait(&queue_filled, &queue_lock, &until) == 0) {
      }
    }
  }
  got = take(event);
  pthread_mutex_unlock(&queue_lock);
  return got;
}

bool SDL_PushEvent(SDL_Event *event) {
  if (event->common.timestamp == 0) event->common.timestamp = SDL_GetTicksNS();
  enqueue(event);
  return true;
}

Uint32 SDL_RegisterEvents(int n) {
  Uint32 first;
  pthread_mutex_lock(&queue_lock);
  first = next_event_type;
  next_event_type += n;
  pthread_mutex_unlock(&queue_lock);
  return first;
}

SDL_Keymod SDL_GetModState(void) { return mods; }

bool SDL_StartTextInput(SDL_Window *window) { return true; }

// ------------------------------------------------------------- the rest

bool SDL_Init(SDL_InitFlags flags) { return true; }
void SDL_Quit(void) {}
const char *SDL_GetError(void) { return ""; }
bool SDL_SetHint(const char *name, const char *value) { return true; }
int SDL_GetVersion(void) { return SDL_VERSION; }
const char *SDL_GetCurrentVideoDriver(void) { return "emscripten"; }

// The page's clocks count from 1970, in ms; Schevana's, in ns, must fit a
// fixnum, as Linux's monotonic clock does, so they count from the start.
double web_clock_origin;

Uint64 SDL_GetTicksNS(void) {
  return (Uint64)((emscripten_get_now() - web_clock_origin) * 1e6);
}

int web_clock_gettime(clockid_t clock, struct timespec *t) {
  if (clock != CLOCK_MONOTONIC) return clock_gettime(clock, t);
  Uint64 ns = SDL_GetTicksNS();
  t->tv_sec = (time_t)(ns / 1000000000);
  t->tv_nsec = (long)(ns % 1000000000);
  return 0;
}

int SDL_GetNumLogicalCPUCores(void) { return emscripten_num_logical_cores(); }

void SDL_free(void *p) { free(p); }

SDL_Window *SDL_CreateWindow(const char *title, int w, int h,
                             SDL_WindowFlags flags) {
  web_set_title(title);
  return &the_window;
}

void SDL_DestroyWindow(SDL_Window *window) {}

bool SDL_SetWindowTitle(SDL_Window *window, const char *title) {
  web_set_title(title);
  return true;
}

bool SDL_GetWindowSize(SDL_Window *window, int *w, int *h) {
  if (w) *w = web_state.css_w;
  if (h) *h = web_state.css_h;
  return true;
}

bool SDL_GetWindowSizeInPixels(SDL_Window *window, int *w, int *h) {
  if (w) *w = web_state.pixel_w;
  if (h) *h = web_state.pixel_h;
  return true;
}

float SDL_GetWindowDisplayScale(SDL_Window *window) {
  return web_state.scale_milli / 1000.0f;
}

SDL_WindowFlags SDL_GetWindowFlags(SDL_Window *window) {
  SDL_WindowFlags f = SDL_WINDOW_HIGH_PIXEL_DENSITY | SDL_WINDOW_RESIZABLE;
  if (web_state.hidden) f |= SDL_WINDOW_OCCLUDED;
  if (web_state.fullscreen) f |= SDL_WINDOW_FULLSCREEN;
  return f;
}

// The page sizes the canvas: the window follows it.
bool SDL_SetWindowMinimumSize(SDL_Window *window, int w, int h) { return true; }
bool SDL_SetWindowSize(SDL_Window *window, int w, int h) { return true; }
bool SDL_SetWindowPosition(SDL_Window *window, int x, int y) { return true; }
bool SDL_ShowWindow(SDL_Window *window) { return true; }
bool SDL_MaximizeWindow(SDL_Window *window) { return true; }
bool SDL_RestoreWindow(SDL_Window *window) { return true; }
bool SDL_MinimizeWindow(SDL_Window *window) { return true; }
bool SDL_ShowWindowSystemMenu(SDL_Window *window, int x, int y) { return true; }
bool SDL_SetWindowHitTest(SDL_Window *window, SDL_HitTest callback,
                          void *data) {
  return true;
}
bool SDL_SetWindowIcon(SDL_Window *window, SDL_Surface *icon) { return true; }

bool SDL_SetWindowFullscreen(SDL_Window *window, bool on) {
  web_set_fullscreen(on);
  return true;
}

SDL_DisplayID SDL_GetDisplayForWindow(SDL_Window *window) { return 1; }

const SDL_DisplayMode *SDL_GetCurrentDisplayMode(SDL_DisplayID display) {
  static SDL_DisplayMode mode;
  memset(&mode, 0, sizeof mode);
  mode.displayID = 1;
  mode.format = SDL_PIXELFORMAT_ARGB8888;
  mode.w = web_state.screen_w;
  mode.h = web_state.screen_h;
  mode.pixel_density = web_state.scale_milli / 1000.0f;
  mode.refresh_rate = web_state.refresh_milli / 1000.0f;
  mode.refresh_rate_numerator = web_state.refresh_milli;
  mode.refresh_rate_denominator = 1000;
  return &mode;
}

SDL_SystemTheme SDL_GetSystemTheme(void) {
  return web_state.dark ? SDL_SYSTEM_THEME_DARK : SDL_SYSTEM_THEME_LIGHT;
}

SDL_PropertiesID SDL_GetWindowProperties(SDL_Window *window) { return 0; }

void *SDL_GetPointerProperty(SDL_PropertiesID props, const char *name,
                             void *otherwise) {
  return otherwise;
}

Sint64 SDL_GetNumberProperty(SDL_PropertiesID props, const char *name,
                             Sint64 otherwise) {
  return otherwise;
}

const char *SDL_GetStringProperty(SDL_PropertiesID props, const char *name,
                                  const char *otherwise) {
  return otherwise;
}

SDL_Surface *SDL_CreateSurfaceFrom(int w, int h, SDL_PixelFormat format,
                                   void *pixels, int pitch) {
  return calloc(1, sizeof(SDL_Surface));
}

void SDL_DestroySurface(SDL_Surface *s) { free(s); }

// SDL's system cursors by number (SDL_SystemCursor), which library.js
// names as CSS does.
SDL_Cursor *SDL_CreateSystemCursor(SDL_SystemCursor id) {
  SDL_Cursor *c = malloc(sizeof *c);
  c->shape = id;
  return c;
}

bool SDL_SetCursor(SDL_Cursor *c) {
  web_set_cursor(c ? c->shape : 0);
  return true;
}

// ------------------------------------------------------------- clipboard
// The page's last paste, or what Schevana last copied: the browser's own
// clipboard can only be read in a paste event.

static pthread_mutex_t clipboard_lock = PTHREAD_MUTEX_INITIALIZER;
static char *clipboard;

// Takes text, a string the page allocated.
EMSCRIPTEN_KEEPALIVE void web_clipboard_pasted(char *text) {
  pthread_mutex_lock(&clipboard_lock);
  free(clipboard);
  clipboard = text;
  pthread_mutex_unlock(&clipboard_lock);
}

char *SDL_GetClipboardText(void) {
  char *copy;
  pthread_mutex_lock(&clipboard_lock);
  copy = strdup(clipboard ? clipboard : "");
  pthread_mutex_unlock(&clipboard_lock);
  return copy;
}

bool SDL_SetClipboardText(const char *text) {
  pthread_mutex_lock(&clipboard_lock);
  free(clipboard);
  clipboard = strdup(text);
  pthread_mutex_unlock(&clipboard_lock);
  web_set_clipboard(text);
  return true;
}
