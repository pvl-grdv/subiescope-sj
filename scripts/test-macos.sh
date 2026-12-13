#!/bin/bash
# Run the hardware-free suite with the pinned logger definitions it requires.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$(uname -s)" != Darwin ]; then
  echo "This test entry point requires macOS and Xcode." >&2
  exit 1
fi

python3 scripts/generate-forester-can-profile.py --check
python3 scripts/generate-can-reference.py --check
python3 scripts/generate-diagnostic-candidates.py --check
python3 -m unittest discover -s scripts/tests -v
python3 -m unittest discover -s Tests/Python -v

scripts/fetch-definitions.sh --tests
mkdir -p build
python3 scripts/test-j2534-bridge.py 2>&1 | tee build/j2534-bridge-test.log
source scripts/prepare-macos-swift.sh
swift test "${SWIFT_TEST_FLAGS[@]}" 2>&1 | tee build/swift-test.log
