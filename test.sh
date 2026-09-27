#!/bin/bash
# The Command Line Tools ship Swift Testing outside the default search paths.
set -euo pipefail
cd "$(dirname "$0")"
MOOL_DEVELOPER_DIR="$(xcode-select -p)"
swift test --disable-xctest \
  -Xswiftc -load-plugin-library \
  -Xswiftc "$MOOL_DEVELOPER_DIR/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib" \
  -Xswiftc "-F$MOOL_DEVELOPER_DIR/Library/Developer/Frameworks" \
  -Xlinker -rpath -Xlinker "$MOOL_DEVELOPER_DIR/Library/Developer/Frameworks" \
  -Xlinker -rpath -Xlinker "$MOOL_DEVELOPER_DIR/Library/Developer/usr/lib"
