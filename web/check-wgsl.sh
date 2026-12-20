#!/bin/bash
# Compiles every shader of the tree to WGSL, as the page does, and checks
# each with naga (cargo install naga-cli), a WGSL compiler of its own: a
# back end's mistake shows here without a browser or a GPU. Run after
# web/build.sh, which makes the node build it uses.
set -e

here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
tools=${SCHEVANA_WEB_TOOLS:-$HOME/work/schevana-web}
chez=${CHEZ_WORKAREA:-$tools/chez-main/em-tpb64l}
fonts=${SCHEVANA_FONTS:-/usr/share/fonts/truetype/dejavu}
naga=${NAGA:-naga}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

system=()
for d in /*; do
  case $d in /proc|/dev|/tmp|/schevana|/boot|/fonts|/out) ;;
    *) system+=(--ro-bind "$d" "$d") ;; esac
done
bwrap "${system[@]}" --tmpfs /tmp --dev /dev --proc /proc \
  --bind "$root" /schevana --ro-bind "$fonts" /fonts --bind "$out" /out \
  --ro-bind "$(dirname "$(readlink -f "$chez/boot/tpb64l/petite.boot")")" /boot -- \
  env SCHEVANA_WEB=1 SCHEVANA_HACKER=1 "$(command -v node)" \
  "$here/out/build/schevana-node.js" /schevana/web/dump-shaders.ss |
  grep -E 'shaders$|not loaded'

failed=0
for f in "$out"/*.wgsl; do
  if "$naga" "$f" >/dev/null 2>"$out/error"; then
    echo "ok   $(basename "$f")"
  else
    failed=$((failed + 1))
    echo "FAIL $(basename "$f")"
    sed 's/^/  /' "$out/error"
  fi
done
[ $failed -eq 0 ] && echo "all shaders valid" || { echo "$failed shader(s) FAILED"; exit 1; }
