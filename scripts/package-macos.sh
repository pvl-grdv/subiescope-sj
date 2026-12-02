#!/bin/bash
# Produce a checked app archive and checksums. Never notarizes or publishes.
set -euo pipefail
cd "$(dirname "$0")/.."

export ARCHS="${ARCHS:-arm64}"
export CONFIG="${CONFIG:-release}"
export BUILD_NUMBER="${BUILD_NUMBER:-1}"
export SIGN_IDENTITY="${SIGN_IDENTITY:--}"
export BUNDLE_J2534="${BUNDLE_J2534:-1}"
export STRIP_DEFINITIONS=1
scripts/build-app.sh

APP="build/SubieScope.app"
ARTIFACT_DIR="build/artifacts"
ARCHIVE_NAME="$(python3 - "$APP/Contents/Resources/build-info.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as file:
    info = json.load(file)
archs = set(info["architectures"])
label = next(iter(archs))
signing = "adhoc" if info["signing"] == "ad-hoc" else "signed"
print(f'SubieScope-{info["version"]}-{info["build_number"]}-macos-{label}-{signing}')
PY
)"
rm -rf "$ARTIFACT_DIR"
mkdir -p "$ARTIFACT_DIR"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARTIFACT_DIR/$ARCHIVE_NAME.zip"
cp "$APP/Contents/Resources/build-info.json" "$ARTIFACT_DIR/$ARCHIVE_NAME.build-info.json"

# Validate the exact download, not only the pre-archive staging folder.
EXTRACTED="$(mktemp -d /tmp/subiescope-archive.XXXXXX)"
trap 'rm -rf "$EXTRACTED"' EXIT
ditto -x -k "$ARTIFACT_DIR/$ARCHIVE_NAME.zip" "$EXTRACTED"
VERIFY_FLAGS=(--architectures "$ARCHS" --require-no-definitions --expected-build-number "$BUILD_NUMBER")
[ "$BUNDLE_J2534" != "1" ] || VERIFY_FLAGS+=(--require-driver)
python3 scripts/verify-app.py "$EXTRACTED/SubieScope.app" "${VERIFY_FLAGS[@]}"

cat > "$ARTIFACT_DIR/README.txt" <<'TEXT'
SubieScope macOS development build

Extract the app zip, then move SubieScope.app to Applications.
Apple Silicon and macOS 27 or newer are required.

GitHub builds are ad-hoc signed and are not Apple-notarized. macOS may block
opening a downloaded development build. Public distribution with Apple's
normal trust checks requires a Developer ID signed, notarized release.

Verify the download in Terminal from this folder:
  shasum -a 256 -c checksums.sha256

The app includes the CLI and all executable helpers declared in Package.swift.
When the J2534 driver is bundled, its licenses, provenance, and corresponding
source archives are in SubieScope.app/Contents/Resources/ThirdParty.
The build-info JSON records the exact source commit, toolchain, architecture,
helper list, and signing type. Notarization is not performed by this script.

TEXT
if [ -n "${GITHUB_REPOSITORY:-}" ]; then
  printf 'Build instructions: https://github.com/%s/blob/%s/docs/ci.md\n' \
    "$GITHUB_REPOSITORY" "$(git rev-parse HEAD)" >> "$ARTIFACT_DIR/README.txt"
fi
(
  cd "$ARTIFACT_DIR"
  shasum -a 256 ./*.zip ./*.json README.txt > checksums.sha256
  shasum -a 256 -c checksums.sha256
)
echo "Packaged $ARTIFACT_DIR/$ARCHIVE_NAME.zip"
