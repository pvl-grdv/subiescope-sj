#!/bin/bash
# Builds SubieScope.app, all executable helpers, and resources into ./build.
#
#   scripts/build-app.sh                         development build, ad-hoc signed
#   BUNDLE_J2534=1 STRIP_DEFINITIONS=1 scripts/build-app.sh
#                                                self-contained driver, no certificate needed
#   SIGN_IDENTITY="Developer ID Application: …" STRIP_DEFINITIONS=1 scripts/build-app.sh
#                                                release build (see scripts/release.sh)
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$(uname -s)" != Darwin ]; then
  echo "Building the macOS app requires macOS and Xcode. See docs/ci.md for GitHub builds." >&2
  exit 1
fi

CONFIG="${CONFIG:-release}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
STRIP_DEFINITIONS="${STRIP_DEFINITIONS:-1}"
BUNDLE_J2534="${BUNDLE_J2534:-0}"
APP="build/SubieScope.app"
VERSION="$(cat VERSION 2>/dev/null || echo 0.1.0)"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
export MACOSX_DEPLOYMENT_TARGET=27.0
case "$CONFIG" in debug|release) ;; *) echo "CONFIG must be debug or release." >&2; exit 1 ;; esac
case "$STRIP_DEFINITIONS:$BUNDLE_J2534" in 0:0|0:1|1:0|1:1) ;; *) echo "STRIP_DEFINITIONS and BUNDLE_J2534 must be 0 or 1." >&2; exit 1 ;; esac

# Development builds may bundle the definitions; release builds download them on first launch.
if [ "$STRIP_DEFINITIONS" != "1" ]; then
  scripts/fetch-definitions.sh || echo "warning: no definitions bundled; the app downloads them on first launch"
fi
# SubieScope targets Apple Silicon.
ARCHS="${ARCHS:-arm64}"
[ -n "${ARCHS// /}" ] || { echo "ARCHS must not be empty" >&2; exit 1; }
ARCH_FLAGS=()
for a in $ARCHS; do
  case "$a" in arm64|x86_64) ;; *) echo "Unsupported architecture: $a" >&2; exit 1 ;; esac
  ARCH_FLAGS+=(--arch "$a")
done

# Read the manifest so adding a helper product cannot silently omit it from the app.
source scripts/prepare-macos-swift.sh
PRODUCT_LIST="$(swift package dump-package | python3 -c '
import json, re, sys
products = [p["name"] for p in json.load(sys.stdin)["products"] if "executable" in p["type"]]
if not {"SubieScope", "subiescope-cli"}.issubset(products):
    sys.exit("Package.swift must declare SubieScope and subiescope-cli")
if not all(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name) for name in products):
    sys.exit("Unsupported executable product name")
print("\n".join(products))
')"
PRODUCTS=()
while IFS= read -r product; do PRODUCTS+=("$product"); done <<< "$PRODUCT_LIST"
if [ "$BUNDLE_J2534" = "1" ]; then
  # Fail fast on toolchain/dependency problems before the longer Swift builds.
  ARCHS="$ARCHS" scripts/build-j2534-driver.sh
fi
for product in "${PRODUCTS[@]}"; do
  swift build -c "$CONFIG" "${ARCH_FLAGS[@]}" --product "$product"
done
BIN="$(swift build -c "$CONFIG" "${ARCH_FLAGS[@]}" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for product in "${PRODUCTS[@]}"; do
  cp "$BIN/$product" "$APP/Contents/MacOS/$product"
  chmod 755 "$APP/Contents/MacOS/$product"
done
shopt -s nullglob
RESOURCE_BUNDLES=("$BIN"/*.bundle)
[ -d "$BIN/SubieScope_SSMKit.bundle" ] || { echo "SwiftPM SSMKit resource bundle is missing." >&2; exit 1; }
for resource_bundle in "${RESOURCE_BUNDLES[@]}"; do
  cp -R "$resource_bundle" "$APP/Contents/Resources/"
done
if [ "$STRIP_DEFINITIONS" = "1" ]; then
  # Handle both SwiftPM's flat and Xcode's Contents/Resources bundle layouts.
  find "$APP/Contents/Resources" -type f -path '*/Definitions/*.xml' -delete
fi
cp Assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp LICENSE "$APP/Contents/Resources/LICENSE"
if [ "$BUNDLE_J2534" = "1" ]; then
  mkdir -p "$APP/Contents/Frameworks"
  cp build/j2534/*.dylib "$APP/Contents/Frameworks/"
  chmod 755 "$APP/Contents/Frameworks/"*.dylib
  cp -R build/j2534/ThirdParty "$APP/Contents/Resources/"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>SubieScope</string>
  <key>CFBundleDisplayName</key><string>SubieScope</string>
  <key>CFBundleIdentifier</key><string>nl.marvinvisser.subiescope</string>
  <key>CFBundleExecutable</key><string>SubieScope</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSBluetoothAlwaysUsageDescription</key><string>SubieScope connects to a Bluetooth OBD-II adapter in your car to read live data and trouble codes.</string>
  <key>NSLocalNetworkUsageDescription</key><string>SubieScope connects to a Wi-Fi OBD-II adapter in your car to read live data and trouble codes.</string>
  <key>NSHumanReadableCopyright</key><string>GPL-3.0. Not affiliated with Subaru Corporation.</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Data log</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>public.comma-separated-values-text</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

python3 - "$APP" "$VERSION" "$BUILD_NUMBER" "$ARCHS" "$PRODUCT_LIST" "$CONFIG" "$SIGN_IDENTITY" "$BUNDLE_J2534" <<'PY'
import json
from pathlib import Path
import os
import plistlib
import re
import subprocess
import sys

app = Path(sys.argv[1])
version, build_number, archs, products, configuration, identity, driver = sys.argv[2:]
if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", version):
    sys.exit("VERSION must contain one to three numeric components")
if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", build_number):
    sys.exit("BUILD_NUMBER must contain one to three numeric components")
resources = app / "Contents/Resources"
metadata = {
    "version": version,
    "build_number": build_number,
    "source_commit": subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip(),
    "source_dirty": bool(subprocess.check_output(["git", "status", "--porcelain", "--untracked-files=normal"], text=True).strip()),
    "architectures": archs.split(),
    "minimum_macos": "27.0",
    "executables": products.splitlines(),
    "resource_bundles": sorted(path.name for path in resources.glob("*.bundle")),
    "configuration": configuration,
    "signing": "ad-hoc" if identity == "-" else "identity-signed",
    "definitions_bundled": any(resources.glob("**/Definitions/*.xml")),
    "j2534_driver_bundled": driver == "1",
    "swift_version": subprocess.check_output(["swift", "--version"], text=True).strip(),
    "build_macos": subprocess.check_output(["sw_vers", "-productVersion"], text=True).strip(),
    "macos_sdk": subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-version"], text=True).strip(),
    "xcode_version": None,
}
xcode = subprocess.run(["xcodebuild", "-version"], capture_output=True, text=True)
if xcode.returncode == 0:
    metadata["xcode_version"] = xcode.stdout.strip()
else:
    metadata["command_line_tools"] = subprocess.check_output(
        ["pkgutil", "--pkg-info=com.apple.pkg.CLTools_Executables"], text=True
    ).strip()
# Serialize the version strings through plistlib, avoiding shell/XML interpolation.
info_path = app / "Contents/Info.plist"
with info_path.open("rb") as file:
    info = plistlib.load(file)
info["CFBundleShortVersionString"] = version
info["CFBundleVersion"] = build_number
repository = os.environ.get("GITHUB_REPOSITORY")
if repository:
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]{0,38}/(?!\.{1,2}$)[A-Za-z0-9._-]{1,100}", repository):
        sys.exit("Invalid GITHUB_REPOSITORY (expected owner/name)")
    info["SubieScopeRepository"] = repository
    metadata["repository"] = repository
with info_path.open("wb") as file:
    plistlib.dump(info, file, sort_keys=False)
(resources / "build-info.json").write_text(json.dumps(metadata, indent=2) + "\n")
PY

# Sign dependencies and helper executables first, then seal the whole app.
# No certificate is needed for the default ad-hoc signature.
SIGN_FLAGS=(--force --sign "$SIGN_IDENTITY")
if [ "$SIGN_IDENTITY" != "-" ]; then
  SIGN_FLAGS+=(--options runtime --timestamp)
fi
for library in "$APP/Contents/Frameworks/"*.dylib; do
  codesign "${SIGN_FLAGS[@]}" "$library"
done
for product in "${PRODUCTS[@]}"; do
  [ "$product" = SubieScope ] && continue
  codesign "${SIGN_FLAGS[@]}" "$APP/Contents/MacOS/$product"
done
codesign "${SIGN_FLAGS[@]}" --entitlements Assets/SubieScope.entitlements "$APP"

# Standalone CLI next to the app for development use, with the same resource policy.
cp "$APP/Contents/MacOS/subiescope-cli" build/subiescope-cli
for resource_bundle in "$APP/Contents/Resources/"*.bundle; do
  resource_name="$(basename "$resource_bundle")"
  rm -rf "build/$resource_name"
  cp -R "$resource_bundle" build/
done

VERIFY_FLAGS=(--architectures "$ARCHS" --expected-build-number "$BUILD_NUMBER")
[ "$STRIP_DEFINITIONS" != "1" ] || VERIFY_FLAGS+=(--require-no-definitions)
[ "$BUNDLE_J2534" != "1" ] || VERIFY_FLAGS+=(--require-driver)
python3 scripts/verify-app.py "$APP" "${VERIFY_FLAGS[@]}"
echo "Built $APP ($VERSION, build $BUILD_NUMBER) and build/subiescope-cli"
