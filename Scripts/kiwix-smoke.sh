#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

./Scripts/bootstrap-kiwix.sh
fixtures=.build/kiwix-smoke
mkdir -p "$fixtures"
# Immutable, public libzim test data. These files are never bundled in the app.
fixture_source=https://raw.githubusercontent.com/openzim/zim-testing-suite/9dec68e2c169a1a16826746b49123ca8e9456cf1/data/nons
fetch_fixture() {
    local name=$1 source=$2 checksum=$3
    local path="$fixtures/$name"
    if ! echo "$checksum  $path" | shasum -a 256 -c -s - 2>/dev/null; then
        curl -fLSs --retry 3 "$fixture_source/$source" -o "$path"
    fi
    echo "$checksum  $path" | shasum -a 256 -c -
}

fetch_fixture small.zim small.zim a4f516011116090ce96cff0767e3c9cfd74a00552b932038a5c5050fbf13db6b
fetch_fixture climate.zim wikipedia_en_climate_change_mini_2024-06.zim 3485a2c475a2356331f33f137ce26ed7116e62c7062d73a7773362d6dff005f4
fetch_fixture invalid.zim invalid.smaller_than_header.zim 8a936412b01d0d4410a248fd065d908978d1e1fd22c8adb578768b49c6a748b6

slice=Vendor/CoreKiwix.xcframework/macos-arm64_x86_64
sdk=$(xcrun --sdk macosx --show-sdk-path)
xcrun --sdk macosx clang++ -c -std=c++17 -fobjc-arc -Wall -Wextra \
    -I "$slice/Headers" -I "$sdk/usr/include/libxml2" \
    SuperGem/Kiwix/ZIMBridge.mm -o "$fixtures/ZIMBridge.o"
xcrun --sdk macosx swiftc -import-objc-header SuperGem/Kiwix/ZIMBridge.h \
    SuperGem/Kiwix/ZIMReader.swift Tests/KiwixSmoke.swift "$fixtures/ZIMBridge.o" \
    "$slice/merged.a" -lc++ -lxml2 -o "$fixtures/kiwix-smoke"
"$fixtures/kiwix-smoke" "$fixtures" "$@"
