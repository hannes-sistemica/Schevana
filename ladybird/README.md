# Web pages in Schevana, rendered by Ladybird

`(browser)`, an app of the desktop's (`schevana/apps/browser.sls`),
shows web pages in a Schevana window. [Ladybird](https://ladybird.org)
renders them: the window runs `schevana-bridge` (`bridge.cpp` here), one
of Ladybird's web views without a window of its own, and shows the
frames it sends. The pointer, the wheel, keys and typing in the window
go to the page, and a program (a REPL, the chat's agent) drives the page
and reads it: `browser-go!`, `browser-text`, `browser-js`,
`browser-click!` and the rest ([docs/AGENT.md](../docs/AGENT.md)).

```
Schevana window  ──commands (lines on stdin)──▶  schevana-bridge
(Browser app)    ◀──frames, title, URL, answers──  HeadlessWebView
                         (stdout)                    └ WebContent,
                                                       RequestServer, ...
```

The bridge runs as Ladybird's own browser does, with its WebContent and
RequestServer processes; Schevana needs no C of its own for it, only
Chez's process ports. `bridge.cpp` gives the protocol: commands such as
`load URL`, `size W H`, `down X Y ...`, `text CODEPOINT`, `pagetext ID`
and `js ID CODE`, one a line, and messages (`FRAM`, `TITL`, `URL_`,
`LOAD`, `CURS`, and the answers `PTXT` and `JSRS`), each a four-letter
kind and a length.

## Building the bridge

It builds inside a Ladybird checkout, with Ladybird's dependencies (see
Ladybird's build instructions) and a compiler Ladybird builds with:
Clang 22 or GCC 16 (GCC 14 can't compile LibWeb). LLVM's prebuilt
release runs from any folder, with nothing installed:

```bash
git clone https://github.com/LadybirdBrowser/ladybird.git ~/work/ladybird
CC=/path/to/LLVM-22/bin/clang CXX=/path/to/LLVM-22/bin/clang++ \
  LADYBIRD=~/work/ladybird ladybird/build.sh
export SCHEVANA_LADYBIRD_BRIDGE=~/work/ladybird/Build/release/bin/schevana-bridge
./desktop               # then (browser), or Browser in the launcher (F1)
```

`build.sh` copies `bridge.cpp` into the checkout's `Utilities/` and
applies `ladybird.patch`, which adds the bridge to Ladybird's build, with
an option, `SCHEVANA_BRIDGE_ONLY`, that builds LibWeb and the helper
processes without Ladybird's own browser, and so without Qt. It builds
the bridge and the helpers only, keeps Cargo's build-script output in
the checkout (Ladybird reads Rust's generated headers from there), and
leaves Ladybird's tests out. A first build, the dependencies that vcpkg
builds included, took about 20 minutes on 16 cores, and its folder holds
11 GB.

Without the bridge, the Browser window says that it is missing.
`tests/units/browser.ss` tests the window, and the procedures a program
uses, with a stand-in that speaks the same protocol (`tests/bridge.ss`).
