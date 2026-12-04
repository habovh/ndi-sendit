#!/bin/bash
# Xcode build phase (both apps): copies the NDI runtime from the installed
# NDI SDK for Apple into the app, with its notices and our license terms.
#
#   Contents/Frameworks/libndi.dylib            byte-for-byte SDK copy
#   Contents/Resources/NDI/libndi_licenses.txt  NDI's third-party notices
#   Contents/Resources/NDI/Version.txt          SDK version (release gate)
#   Contents/Resources/NDI/LICENSE-NDI-RUNTIME.txt  terms for the runtime
#
# The dylib keeps NDI's own Developer ID signature (notarized, timestamped):
# the SDK license forbids modifying it, so it is never re-signed or thinned.
# That signature is why the apps keep disable-library-validation.
#
# Nothing here is committed: the runtime comes from the SDK each build. Debug
# builds without the SDK skip the copy (the loader falls back to a system
# runtime); Release builds fail instead.
set -euo pipefail

SDK_DIR="${NDI_SDK_DIR:-/Library/NDI SDK for Apple}"
SDK_LIB="$SDK_DIR/lib/macOS/libndi.dylib"
SDK_NOTICES="$SDK_DIR/lib/macOS/libndi_licenses.txt"
SDK_VERSION="$SDK_DIR/Version.txt"
TERMS="$SRCROOT/LICENSE-NDI-RUNTIME.txt"

DEST_LIB="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/libndi.dylib"
DEST_NOTICES_DIR="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/NDI"

if [[ ! -f "$SDK_LIB" ]]; then
    if [[ "$CONFIGURATION" == Release ]]; then
        echo "error: NDI SDK for Apple not found at $SDK_DIR; install it from https://ndi.video/sdk (Release builds bundle its runtime)"
        exit 1
    fi
    echo "warning: NDI SDK for Apple not found at $SDK_DIR; not bundling libndi (the app falls back to a system NDI runtime)"
    rm -f "$DEST_LIB"
    rm -rf "$DEST_NOTICES_DIR"
    exit 0
fi

for FILE in "$SDK_NOTICES" "$SDK_VERSION" "$TERMS"; do
    [[ -f "$FILE" ]] || { echo "error: $FILE is missing"; exit 1; }
done

mkdir -p "$(dirname "$DEST_LIB")" "$DEST_NOTICES_DIR"
# cp -p keeps the bytes (and so NDI's embedded signature) untouched.
/bin/cp -pf "$SDK_LIB" "$DEST_LIB"
/bin/cp -pf "$SDK_NOTICES" "$SDK_VERSION" "$TERMS" "$DEST_NOTICES_DIR/"

/usr/bin/codesign --verify --strict "$DEST_LIB" \
    || { echo "error: the bundled libndi.dylib does not carry a valid signature"; exit 1; }
echo "Bundled $(head -n 1 "$SDK_VERSION")"
