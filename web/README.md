# Schevana in a browser

The whole desktop, run by Chez Scheme compiled to WebAssembly and drawn
with WebGPU. Nothing above core0 knows it is in a browser: the page links
in its own SDL3, FreeType and fontconfig, and Schevana calls them by
their names as it does on Linux.

- **Chez** runs as 64-bit portable bytecode (`tpb64l`) on 64-bit
  WebAssembly (`MEMORY64`), with threads (pthreads in workers) and libffi
  for foreign calls. 32-bit WebAssembly isn't enough: Schevana counts on
  61-bit fixnums.
- **SDL3's calls** are `gpu.c` and `sdl.c`. A GPU call writes words into a
  stream, and the page's main thread runs the stream on WebGPU at a submit
  (`library.js`, `web_gpu_run`) while the calling thread waits. A fence is
  set once the GPU is done and every download has landed. The canvas's
  events reach `sdl.c`'s queue from the main thread (`shell.html`).
- **Shaders** are WGSL, the third text back end of `schevana/shader.sls`
  beside SPIR-V and MSL.
- **Fonts**: FreeType's Emscripten port, and `fontconfig.c`, which picks
  among the DejaVu fonts the page carries.
- **The tree** goes with the page (`/schevana`), with every library
  compiled for `tpb64l` beforehand by a node build of the same runtime.

## Building

It needs, under `~/work/schevana-web` (or the variables in `build.sh`):
Emscripten (`emsdk/`), Chez configured for Emscripten (`chez-main/em-tpb64l`,
below), libffi 3.5 built for wasm64 (`prefix64/`) and SDL 3.2's headers
(`sdl3/include`). Also `bwrap` and node.

Chez must be newer than 10.4.1. Built for Emscripten with threads,
10.4.1 fails its own heap check once a compiled library has run, and
upstream's main at `66ec781` (10.5.0-pre-release.3) passes it; which of
the collector repairs since 10.4.1 makes the difference isn't pinned
down. It also takes
`chez-emscripten.patch`, three changes for Emscripten, where a C
function's address is its index in a WebAssembly table:

- `configure`: `--emscripten` accepts `--64` (it sets 32 bits otherwise);
- `c/foreign.c`: the tables of foreign entries keep an entry's address as
  a fixnum, since the collector reads what they hold and a table's index
  needn't look like one (registered names otherwise corrupt the heap);
- `c/ffi.c`: `foreign-callable` takes closures until one's index is
  fixnum-aligned, as Chez requires.

```bash
git apply chez-emscripten.patch
./configure --threads --disable-x11 --workarea=ta6le && make
make bootquick XM=tpb64l
./configure --emscripten --pbarch --threads --64 --disable-x11 \
  --enable-libffi --workarea=em-tpb64l \
  CFLAGS="-O2 -sMEMORY64=1 -I$PREFIX64/include" \
  LDFLAGS="-sMEMORY64=1 -L$PREFIX64/lib"
make
```

Then `web/build.sh` writes `web/out`.

## Users and their homes

Each user logs in and has a home of their own on the server: the page
loads it into Schevana's home before Chez boots, so the world starts with
their `~/.schevana.d`, start file, saved look and chat, and writes back
what changes in it every two seconds. So every user's system is theirs,
in any browser. A user has one session at a time: logging in while
another session of theirs is open asks first, and going on disconnects
that session, which stops saving.

```bash
python3 web/out/serve.py --add-user NAME [--admin]   # asks for a password
```

Users, sessions and homes live in `SCHEVANA_WEB_DATA`
(`~/.local/share/schevana-web`), outside the tree (`web/accounts.py`). The
LLM relay and the homes need a login, and `/clients` an admin's.

## Running

```bash
python3 web/out/serve.py 8000                       # http://localhost:8000/
python3 web/out/serve.py 8443 --tls cert.pem key.pem  # from other machines
```

A browser gives WebGPU and threads only to a secure context (localhost,
or HTTPS), and threads only to a page served with COOP and COEP, which
`serve.py` sends. The page checks those first, and shows a boot log
(each step, Chez's own output, and what stopped it, if anything did) until
the first frame; `?log` keeps it up. `?arg=demo` adds the demos' folder,
as `./desktop demo` does; `?debug` logs each GPU run's ops to the console; `?checkheap` has Chez
check its heap after every collection; `?model=NAME` is the model the
Chat app asks (LLM_MODEL), through serve.py's relay; `?gpu=high` asks for
the fast GPU of a machine with two, where the page otherwise takes the
one that drives the display.

Chrome on Linux gives WebGPU an adapter only with it switched on:
"Unsafe WebGPU Support" and "Vulkan" in chrome://flags.

What a browser won't let a page have: Ctrl+W, Ctrl+N, Ctrl+T and
Ctrl+Tab stay the browser's, outside full screen; the clipboard is read
only by a paste (Ctrl+V), and written only after a key or a click.

## Checking

```bash
web/check-wgsl.sh          # every shader of the tree, as WGSL, through naga
node web/test.mjs          # the page in a headless Chromium (Playwright in web/)
```

`test.mjs` boots the page with Chez's heap check on and fails on any
error the page or the console reports; checks that frames keep coming and
that the REPL evaluates; runs a compute shader of wrapping 32-bit
arithmetic on WebGPU and on its twin and compares every word; and runs
Boids 3D. Boids 3D's check shows only that it runs without errors and
keeps drawing, not that it draws right. Neither checks Safari or Firefox,
and the headless Chromium needs WebGPU on Vulkan, which a default one
doesn't give.

