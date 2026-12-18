#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --install ) ]]; then
  echo 'Использование: Studio/build.sh [--install]' >&2
  exit 2
fi

Studio/compile.sh app

output="$PWD/.build/Studio"
app="$output/SuperGem Studio.app"
frameworks="$PWD/Vendor/llama.xcframework/macos-arm64_x86_64"
assets="$PWD/SuperGem/Assets.xcassets"
staging="$(mktemp -d "$output/package.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
bundle="$staging/SuperGem Studio.app"
contents="$bundle/Contents"
resources="$contents/Resources"
framework="$contents/Frameworks/llama.framework"
iconset="$staging/AppIcon.iconset"

mkdir -p "$contents/MacOS" "$contents/Frameworks" "$resources" "$iconset"
/usr/bin/install -m 755 "$output/SuperGemStudio" "$contents/MacOS/SuperGemStudio"
/usr/bin/install -m 644 Studio/Packaging/Info.plist "$contents/Info.plist"
phone_id="$(awk '$1 == "SUPERGEM_BUNDLE_ID" && $2 == "=" { id=$3 } END { print id }' Signing.xcconfig)"
if [[ -f Signing.local.xcconfig ]]; then
  local_id="$(awk '$1 == "SUPERGEM_BUNDLE_ID" && $2 == "=" { id=$3 } END { print id }' Signing.local.xcconfig)"
  phone_id="${local_id:-$phone_id}"
fi
phone_id="${SUPERGEM_BUNDLE_ID:-$phone_id}"
[[ "$phone_id" =~ ^[A-Za-z0-9.-]+$ ]] || { echo 'Проверьте SUPERGEM_BUNDLE_ID в Signing.xcconfig.' >&2; exit 1; }
/usr/bin/plutil -insert SuperGemPhoneBundleID -string "$phone_id" "$contents/Info.plist"
/usr/bin/install -m 644 LICENSE "$resources/SuperGem.txt"
/usr/bin/install -m 644 SuperGem/Licenses/llama.cpp.txt "$resources/llama.cpp.txt"
/usr/bin/install -m 644 "$assets/Prism.imageset/Prism.png" "$resources/Prism.png"

/usr/bin/swift Studio/Packaging/Icon.swift "$assets/AppIcon.appiconset/Icon.png" "$iconset"
/usr/bin/iconutil --convert icns --output "$resources/AppIcon.icns" "$iconset"

/usr/bin/ditto "$frameworks/llama.framework" "$framework"
rm -rf "$framework/Headers" "$framework/Modules" "$framework/Versions/Current/Headers" "$framework/Versions/Current/Modules"
binary="$framework/Versions/Current/llama"
if [[ "$(/usr/bin/lipo -archs "$binary")" != arm64 ]]; then
  /usr/bin/lipo "$binary" -thin arm64 -output "$staging/llama"
  chmod 755 "$staging/llama"
  mv -f "$staging/llama" "$binary"
fi

/usr/bin/codesign --force --sign - "$framework"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"

rm -rf "$app"
mv "$bundle" "$app"
printf 'Сборка готова: %s\n' "$app"

if [[ "${1:-}" == --install ]]; then
  swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos15.0 \
    -F "$frameworks" -framework llama -Xlinker -rpath -Xlinker "$app/Contents/Frameworks" \
    SuperGem/Core/Contracts.swift Studio/Training/GGUF.swift Studio/Packaging/Install.swift \
    -o "$staging/install-studio"
  target="$HOME/Applications/SuperGem Studio.app"
  "$staging/install-studio" "$app" "$target" "$PWD/.build" "$HOME/Library/Application Support/SuperGem Studio"
  printf 'Установлено: %s\n' "$target"
fi
