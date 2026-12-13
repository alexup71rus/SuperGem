#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
frameworks="$PWD/Vendor/llama.xcframework/macos-arm64_x86_64"
mkdir -p .build
swiftc -O -swift-version 5 -F "$frameworks" -framework llama -Xlinker -rpath -Xlinker "$frameworks" \
    SuperGem/Core/Contracts.swift SuperGem/Skills/SkillSchema.swift SuperGem/Engines/Local*.swift Tests/LocalSmoke.swift -o .build/local-smoke
.build/local-smoke "$@"
