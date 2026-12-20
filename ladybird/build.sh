#!/bin/bash
# Builds schevana-bridge (ladybird/bridge.cpp) in a Ladybird checkout, with
# Ladybird's services that it runs (WebContent, RequestServer, ...) and no
# GUI of Ladybird's own: LADYBIRD names the checkout. The bridge lands in
# its Build/release/bin, which the Browser app finds through
# SCHEVANA_LADYBIRD_BRIDGE, or as $LADYBIRD/Build/release/bin/schevana-bridge.
set -e

here=$(cd "$(dirname "$0")" && pwd)
ladybird=${LADYBIRD:-$HOME/work/schevana-web/ladybird}
cd "$ladybird"

cp "$here/bridge.cpp" Utilities/schevana-bridge.cpp
grep -q 'schevana-bridge' Utilities/CMakeLists.txt ||
  sed -i '/^ladybird_utility(dump-html-tree/a ladybird_utility(schevana-bridge SOURCES schevana-bridge.cpp LIBS LibMain LibCore LibGfx LibURL LibWeb LibWebView)' \
    Utilities/CMakeLists.txt

python3 Meta/ladybird.py vcpkg
cmake --preset Release -DENABLE_GUI_TARGETS=OFF
cmake --build --preset Release
ls -la Build/release/bin/schevana-bridge
