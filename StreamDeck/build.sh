#!/bin/bash
# Builds the plugin in build/. It installs nothing: the owner opens
# build/com.twinvault.light.streamDeckPlugin when they want it.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release --product TwinVaultLight
name=com.twinvault.light.sdPlugin
rm -rf "build/$name" build/com.twinvault.light.streamDeckPlugin
mkdir -p "build/$name"
cp -R Plugin/manifest.json Plugin/images "build/$name/"
cp "$(swift build -c release --show-bin-path)/TwinVaultLight" "build/$name/"
codesign --force --sign - --identifier com.twinvault.light "build/$name/TwinVaultLight"
(cd build && zip -qr -X com.twinvault.light.streamDeckPlugin "$name")
echo "build/com.twinvault.light.streamDeckPlugin"
