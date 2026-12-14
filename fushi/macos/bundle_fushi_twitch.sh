#!/usr/bin/env bash
set -euo pipefail
name=libfushi_twitch.dylib
source="$PROJECT_DIR/../../native/fushi_twitch/prebuilt/macos/$name"
destination="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/$name"
if [[ ! -f "$source" ]]; then
  rm -f "$destination"
  exit 0
fi
for arch in ${ARCHS:-$(uname -m)}; do lipo "$source" -verify_arch "$arch"; done
mkdir -p "$(dirname "$destination")"
cp "$source" "$destination"
install_name_tool -id "@rpath/$name" "$destination"
if [[ "${CODE_SIGNING_ALLOWED:-}" != NO ]]; then
  codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$destination"
fi
