#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
# The sample project must not inherit the source repository's checkout.
# A later test intentionally initializes its own Git repository.
tmp_root="${TMPDIR:-/tmp}"
COSET_HOME="$(mktemp -d "${tmp_root%/}/coset-qa-XXXXXX")"
export COSET_HOME
build=QA
record=last-qa
if [[ "${1:-}" == "--integration" && -x .build/Checks/Coset.app/Contents/MacOS/Coset ]]; then
    build=Checks
    record=last-integration
elif [[ "${1:-}" == "--workspace" && -x .build/Checks/Coset.app/Contents/MacOS/Coset ]]; then
    build=Checks
    record=last-workspace
elif [[ "${1:-}" == "--reading" && -x .build/Checks/Coset.app/Contents/MacOS/Coset ]]; then
    build=Checks
    record=last-reading
fi
echo "$COSET_HOME" > .build/$record
echo "QA home: $COSET_HOME"
if [[ "${1:-}" == "--integration" ]]; then
    exec python3 -B tests/mac.py
fi
# A locked Mac suspends AppKit's page animation. Keep the actual key
# events and clip observers, and scope the preference to this process.
if [[ "${1:-}" == "--reading" && "${COSET_QA_DISABLE_SCROLL_ANIMATION:-0}" == 1 ]]; then
    echo "Testing with AppKit page animation disabled for this process."
    set -- "$@" -NSScrollAnimationEnabled NO
fi
exec ".build/$build/Coset.app/Contents/MacOS/Coset" --example "$@"
