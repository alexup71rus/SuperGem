#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

framework=Vendor/CoreKiwix.xcframework
if [[ -f "$framework/Info.plist" ]]; then
    exit 0
fi

version=14.2.1-2
sha256=14820648788dddc3df8a89ff0820af60d7efc1cfda6c83602989455263ee1561
mkdir -p Vendor .build
staging=$(mktemp -d .build/corekiwix.XXXXXX)
trap 'rm -rf "$staging"' EXIT

curl -fLSs --retry 3 "https://download.kiwix.org/release/libkiwix/libkiwix_xcframework-$version.tar.gz" -o "$staging/corekiwix.tar.gz"
echo "$sha256  $staging/corekiwix.tar.gz" | shasum -a 256 -c -
tar -xzf "$staging/corekiwix.tar.gz" --strip-components=2 -C "$staging"
if ! mv "$staging/CoreKiwix.xcframework" Vendor/; then
    [[ -f "$framework/Info.plist" ]]
fi
