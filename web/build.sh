#!/bin/bash
# Builds Schevana for the browser into web/out: index.html, its script, its
# WebAssembly and its data (the tree, its libraries compiled for the page,
# Chez's boot files and the fonts). See web/README.md for what it needs.
# SCHEVANA_WEB_CHECKS=1 builds with Emscripten's assertions, stack checks and
# function names, and SCHEVANA_WEB_OUT names another folder to build into.
set -e

here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
tools=${SCHEVANA_WEB_TOOLS:-$HOME/work/schevana-web}
chez=${CHEZ_WORKAREA:-$tools/chez-main/em-tpb64l}
machine=tpb64l
ffi=${LIBFFI_PREFIX:-$tools/prefix64}
sdl=${SDL3_INCLUDE:-$tools/sdl3/include}
fonts=${SCHEVANA_FONTS:-/usr/share/fonts/truetype/dejavu}
out=${SCHEVANA_WEB_OUT:-$here/out}
build=$out/build

source "$tools/emsdk/emsdk_env.sh" >/dev/null 2>&1

mkdir -p "$build" "$out"

flags="-O2 -pthread -sMEMORY64=1 -sUSE_FREETYPE=1 -I$sdl -I$chez/boot/$machine"
for f in main gpu sdl fontconfig http; do
  emcc $flags -c "$here/$f.c" -o "$build/$f.o"
done

link="$build/main.o $build/gpu.o $build/sdl.o $build/fontconfig.o $build/http.o
  $chez/boot/$machine/libkernel.a $chez/lz4/lib/liblz4.a -L$ffi/lib -lffi
  -O2 -pthread -sMEMORY64=1 -sUSE_FREETYPE=1 -sUSE_ZLIB=1 -sWASM_BIGINT
  -sALLOW_MEMORY_GROWTH=1 -sMAXIMUM_MEMORY=4GB -sSTACK_SIZE=8MB
  -sDEFAULT_PTHREAD_STACK_SIZE=8MB -sALLOW_TABLE_GROWTH=1 --js-library $here/library.js
  ${SCHEVANA_WEB_CHECKS:+-sASSERTIONS=1 -sSTACK_OVERFLOW_CHECK=2 -g2}
  -sEXPORTED_FUNCTIONS=_main,_web_state_address,_web_event_key,_web_event_text,_web_event_motion,_web_event_button,_web_event_wheel,_web_event_plain,_web_clipboard_pasted
  -sEXPORTED_RUNTIME_METHODS=HEAP32,HEAPU8,HEAPU32,ENV,FS,stringToNewUTF8,UTF8ToString,addRunDependency,removeRunDependency"

# The node build compiles the libraries, for this same machine type, with
# the tree at /schevana and the boot files at /boot as the page has them,
# since what a library records of its source's path is the same in both
# (schevana/tree.sls): bubblewrap puts them there.
emcc $link -sNODERAWFS=1 -sENVIRONMENT=node -sEXIT_RUNTIME=1 \
  -o "$build/schevana-node.js"
system=()
for d in /*; do
  case $d in /proc|/dev|/tmp|/schevana|/boot) ;; *) system+=(--ro-bind "$d" "$d") ;; esac
done
bwrap "${system[@]}" --tmpfs /tmp --dev /dev --proc /proc \
  --bind "$root" /schevana --ro-bind "$(dirname "$(readlink -f "$chez/boot/$machine/petite.boot")")" /boot -- \
  "$(command -v node)" "$build/schevana-node.js" \
  /schevana/web/precompile.ss /schevana

stage=$build/stage
rm -rf "$stage"
mkdir -p "$stage/schevana/.cache" "$stage/boot" "$stage/fonts"
cp -r "$root/schevana" "$root/src" "$root/demo" "$root/games" "$root"/*.md \
  "$stage/schevana/"
mkdir -p "$stage/schevana/docs"
cp "$root"/docs/*.md "$stage/schevana/docs/"
mkdir -p "$stage/schevana/web"
cp "$here/start.ss" "$stage/schevana/web/"
cache=$(ls -d "$root"/.cache/*-$machine)
cp -r "$cache" "$stage/schevana/.cache/"
cp "$chez/boot/$machine/petite.boot" "$chez/boot/$machine/scheme.boot" "$stage/boot/"
cp "$fonts"/DejaVu*.ttf "$stage/fonts/"

emcc $link -sPROXY_TO_PTHREAD=1 -sENVIRONMENT=web,worker -sEXIT_RUNTIME=0 \
  -sPTHREAD_POOL_SIZE='navigator.hardwareConcurrency+4' \
  --shell-file "$here/shell.html" --preload-file "$stage@/" \
  -o "$out/index.html"
cp "$here/serve.py" "$here/accounts.py" "$out/"
echo "built $out"
