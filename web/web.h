// What the page's main thread tells Schevana's threads, written by
// library.js (whose offsets follow this struct's order) and read here.

#include <stdatomic.h>
#include <stdint.h>

struct web_state {
  _Atomic uint32_t frame_tick;  // one more at each animation frame
  int32_t pixel_w, pixel_h;     // the canvas, in device pixels
  int32_t css_w, css_h;         // and in CSS pixels
  int32_t scale_milli;          // devicePixelRatio, in thousandths
  int32_t hidden;               // the tab is hidden
  int32_t fullscreen;
  int32_t dark;                 // prefers-color-scheme: dark
  int32_t refresh_milli;        // the animation frames' rate, in mHz
  int32_t screen_w, screen_h;
  _Atomic uint32_t frames_busy;  // canvas frames the GPU hasn't finished
};

extern struct web_state web_state;
