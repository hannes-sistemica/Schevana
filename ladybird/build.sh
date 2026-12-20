#!/bin/bash
# Builds schevana-bridge (ladybird/bridge.cpp) in a Ladybird checkout, with
# Ladybird's helper processes that it runs (WebContent, RequestServer, ...),
# but not Ladybird's own browser: LADYBIRD names the checkout, and CC and
# CXX the compilers, which must be Clang 22 or GCC 16, as Ladybird's own
# builds use (GCC 14 can't compile LibWeb). The bridge
# lands in its Build/release/bin, which the Browser app finds through
# SCHEVANA_LADYBIRD_BRIDGE, or as $LADYBIRD/Build/release/bin/schevana-bridge.
set -e

here=$(cd "$(dirname "$0")" && pwd)
ladybird=${LADYBIRD:-$HOME/work/schevana-web/ladybird}
cd "$ladybird"

# ladybird.patch adds the bridge as a utility, and SCHEVANA_BRIDGE_ONLY:
# LibWeb and the helpers come only with the GUI targets, which otherwise
# need Qt 6.10 or later for Ladybird's browser.
cp "$here/bridge.cpp" Utilities/schevana-bridge.cpp
git apply --reverse --check "$here/ladybird.patch" 2>/dev/null ||
  git apply "$here/ladybird.patch"

# Ladybird reads each Rust crate's generated header from the build
# scripts' output in its own target folder; a Cargo config's build-dir
# would put that output elsewhere.
export CARGO_BUILD_BUILD_DIR="$ladybird/Build/release/cargo/build"

python3 Meta/ladybird.py vcpkg
cmake --preset Release --fresh -DENABLE_GUI_TARGETS=ON -DSCHEVANA_BRIDGE_ONLY=ON \
  -DLADYBIRD_BUILD_QT=OFF -DBUILD_TESTING=OFF \
  ${CC:+-DCMAKE_C_COMPILER="$CC"} ${CXX:+-DCMAKE_CXX_COMPILER="$CXX"}
helpers=$(sed -n '/^set(ladybird_helper_processes/,/^)/p' \
  Meta/CMake/ladybird_helper_processes.cmake | sed '1d;$d')
cmake --build --preset Release --target schevana-bridge $helpers
ls -la Build/release/bin/schevana-bridge
