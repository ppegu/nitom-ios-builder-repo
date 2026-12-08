#!/bin/sh
set -eu

# Public builds consume Hermes bytecode and assets produced privately using the same RN dependency lock.
if [ "$CONFIGURATION" = "Release" ] && [ -f "$PROJECT_DIR/prebuilt/main.jsbundle" ]; then
  destination="$CONFIGURATION_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
  mkdir -p "$destination"
  cp "$PROJECT_DIR/prebuilt/main.jsbundle" "$destination/main.jsbundle"
  if [ -d "$PROJECT_DIR/prebuilt/assets" ]; then
    ditto "$PROJECT_DIR/prebuilt/assets" "$destination/assets"
  fi
  test -s "$destination/main.jsbundle"
  exit 0
fi

if [ ! -f "$PROJECT_DIR/../index.js" ]; then
  echo "error: Nitom's private entry point is absent; provide ios/prebuilt/main.jsbundle and its assets." >&2
  exit 1
fi

WITH_ENVIRONMENT="$REACT_NATIVE_PATH/scripts/xcode/with-environment.sh"
REACT_NATIVE_XCODE="$REACT_NATIVE_PATH/scripts/react-native-xcode.sh"
/bin/sh "$WITH_ENVIRONMENT" "$REACT_NATIVE_XCODE"
