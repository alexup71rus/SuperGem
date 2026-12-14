#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Vendor .build
./Scripts/bootstrap-kiwix.sh
litert_version=v0.20.1
litert_digest=f7f688d9e76d3648a947f1fa750b4435798fedb6aa15d02df617ead4ef5c9d28
if [[ ! -f "Vendor/CLiteRTLM.xcframework/.$litert_digest" ]]; then
    curl -fLSs --retry 3 "https://github.com/google-ai-edge/LiteRT-LM/releases/download/$litert_version/CLiteRTLM.xcframework.zip" -o .build/CLiteRTLM.zip
    echo "$litert_digest  .build/CLiteRTLM.zip" | shasum -a 256 -c -
    unzip -qo .build/CLiteRTLM.zip -d Vendor
    touch "Vendor/CLiteRTLM.xcframework/.$litert_digest"
fi
version=b13171
if [[ ! -d Vendor/llama.xcframework ]]; then
    curl -fLSs --retry 3 "https://github.com/ggml-org/llama.cpp/releases/download/$version/llama-$version-xcframework.zip" -o .build/llama.zip
    echo "63ce4af225bd12da9bfde5afe81bcb4e98c9e18a7d8ca6781e8dbc978870a271  .build/llama.zip" | shasum -a 256 -c -
    unzip -qo .build/llama.zip -d Vendor
    mv Vendor/build-apple/llama.xcframework Vendor/
fi
# The official binary currently ships with device and macOS slices only.
if [[ "${1:-}" == "--simulator" && ! -d Vendor/Simulator/llama.framework ]]; then
    curl -fLSs --retry 3 "https://codeload.github.com/ggml-org/llama.cpp/tar.gz/refs/tags/$version" -o .build/llama-source.tar.gz
    echo "87436fb8d5c089eb4949cb6cc5374108dfb30617b9f57cf4f886295cc4133499  .build/llama-source.tar.gz" | shasum -a 256 -c -
    mkdir -p .build/llama-source Vendor/Simulator
    tar -xzf .build/llama-source.tar.gz --strip-components=1 -C .build/llama-source
    (cd .build/llama-source && bash build-xcframework.sh ios-sim)
    cp -R .build/llama-source/build-apple/llama.xcframework/ios-*-simulator/llama.framework Vendor/Simulator/
fi
if [[ -d Vendor/Simulator/llama.framework ]]; then
    echo 'OTHER_LDFLAGS[sdk=iphonesimulator*] = $(inherited) -framework llama' > Vendor/Simulator/Link.xcconfig
fi
