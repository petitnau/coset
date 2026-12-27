#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

if [[ "$(uname -s)" == Linux ]]; then
    exec swift test -c release --disable-xctest "$@"
fi

# The standalone Command Line Tools install Swift Testing as a framework,
# while some versions of SwiftPM only supply its header and library paths.
dev="$(xcode-select -p)/Library/Developer"
flags=()
# Some Command Line Tools ship the framework without a separate interop dylib.
if [[ -d "$dev/Frameworks/Testing.framework" ]]; then
    flags+=(-Xswiftc -F -Xswiftc "$dev/Frameworks" -Xlinker -F -Xlinker "$dev/Frameworks"
            -Xlinker -rpath -Xlinker "$dev/Frameworks")
    # CLT 6.2 can include the cross-import record without its Swift module.
    if [[ -d "$dev/Frameworks/_Testing_Foundation.framework" &&
          ! -d "$dev/Frameworks/_Testing_Foundation.framework/Modules" ]]; then
        flags+=(-Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays)
    fi
    if [[ -e "$dev/usr/lib/lib_TestingInterop.dylib" ]]; then
        flags+=(-Xlinker -rpath -Xlinker "$dev/usr/lib")
    fi
fi
swift test -c release --disable-xctest ${flags[@]+"${flags[@]}"} "$@"
