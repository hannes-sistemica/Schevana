# Web pages in Schevana, rendered by Ladybird

`(browser)`, a demo (`demo/browser.sls`), shows web pages in a Schevana
window. [Ladybird](https://ladybird.org) renders them: the window runs
`schevana-bridge` (`bridge.cpp` here), one of Ladybird's web views
without a window of its own, and shows the frames it sends. The pointer,
the wheel, keys and typing in the window go to the page.

```
Schevana window  ──commands (lines on stdin)──▶  schevana-bridge
(demo browser)   ◀──frames, title, URL (stdout)──  HeadlessWebView
                                                     └ WebContent,
                                                       RequestServer, ...
```

The bridge runs as Ladybird's own browser does, with its WebContent and
RequestServer processes; Schevana needs no C of its own for it, only
Chez's process ports. `bridge.cpp` gives the protocol: commands such as
`load URL`, `size W H`, `down X Y ...` and `text CODEPOINT` one a line,
and messages (`FRAM`, `TITL`, `URL_`, `LOAD`, `CURS`), each a four-letter
kind and a length.

## Building the bridge

It builds inside a Ladybird checkout, with Ladybird's build and its
dependencies (see Ladybird's build instructions; Qt is not needed):

```bash
git clone https://github.com/LadybirdBrowser/ladybird.git ~/work/ladybird
LADYBIRD=~/work/ladybird ladybird/build.sh
export SCHEVANA_LADYBIRD_BRIDGE=~/work/ladybird/Build/release/bin/schevana-bridge
./desktop demo          # then (browser), or Browser in the launcher
```

`build.sh` copies `bridge.cpp` into the checkout's `Utilities/`, adds it
to their build, and builds Ladybird without its GUI. Without the bridge,
the Browser window says that it is missing. `tests/units/browser.ss`
tests the window with a stand-in that speaks the same protocol
(`tests/bridge.ss`).
