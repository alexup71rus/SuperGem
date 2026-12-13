#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
xcrun swiftc -swift-version 5 \
  SuperGem/Interface/RichMessage.swift Tests/MarkdownSmoke.swift \
  -o "$build_dir/markdown-smoke"
"$build_dir/markdown-smoke"
