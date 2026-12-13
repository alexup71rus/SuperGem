#!/bin/bash
set -euo pipefail
root="$SRCROOT/Vendor/llama.xcframework/ios-arm64"
if [[ "$PLATFORM_NAME" == "iphonesimulator" ]]; then
    root="$SRCROOT/Vendor/Simulator"
    [[ -d "$root/llama.framework" ]] || exit 0
fi
dst="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/llama.framework"
mkdir -p "$dst"
rsync -a --delete --exclude Headers --exclude Modules "$root/llama.framework/" "$dst/"
if [[ "$CODE_SIGNING_ALLOWED" == "YES" ]]; then
    /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$dst"
fi
