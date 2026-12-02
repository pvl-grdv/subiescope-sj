#!/bin/bash
# Build the optional, relocatable OpenPort J2534 driver without Homebrew.
# No cable is opened: upstream's unit tests use a mock transport.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$(uname -s)" != Darwin ]; then
  echo "The bundled J2534 driver must be built on macOS with Xcode installed." >&2
  exit 1
fi

OPENPORT_VERSION=0.5.0
OPENPORT_COMMIT=364440ee8652035415971ab0692aa1cb80b23fae
OPENPORT_URL=https://github.com/bisak/openport-j2534.git
LIBUSB_VERSION=1.0.29
# Digest published on the upstream v1.0.29 release asset.
LIBUSB_SHA256=5977fc950f8d1395ccea9bd48c06b3f808fd3c2c961b44b0c2e6e29fc3a70a85
LIBUSB_URL="https://github.com/libusb/libusb/releases/download/v${LIBUSB_VERSION}/libusb-${LIBUSB_VERSION}.tar.bz2"
ARCHS="${ARCHS:-arm64}"
export MACOSX_DEPLOYMENT_TARGET=27.0
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
DRIVER_CLANG="$(xcrun --sdk macosx --find clang)"
DRIVER_LOG_DIR="$PWD/build"
mkdir -p "$DRIVER_LOG_DIR"

ARCH_FLAGS=""
for arch in $ARCHS; do
  case "$arch" in arm64|x86_64) ;; *) echo "Unsupported architecture: $arch" >&2; exit 1 ;; esac
  ARCH_FLAGS="$ARCH_FLAGS -arch $arch"
done
[ -n "$ARCH_FLAGS" ] || { echo "ARCHS must not be empty." >&2; exit 1; }

# Keep compiler and linker paths free of spaces, regardless of the checkout path.
WORK="$(mktemp -d /tmp/subiescope-driver.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
OPENPORT_TEST_PATCH="$PWD/scripts/openport-mock-device-loss.patch"
if [ ! -f "$OPENPORT_TEST_PATCH" ]; then
  OPENPORT_TEST_PATCH="$(dirname "$0")/openport-mock-device-loss.patch"
fi
# Configure and the upstream Makefile invoke CC directly, including link steps
# that do not use CFLAGS. Keep the selected Xcode SDK explicit for every call.
DRIVER_CC="$WORK/clang-with-sdk"
python3 - "$DRIVER_CC" "$DRIVER_CLANG" "$SDKROOT" <<'PY'
from pathlib import Path
import shlex
import sys

wrapper, compiler, sdk = sys.argv[1:]
path = Path(wrapper)
path.write_text('#!/bin/bash\nexec ' + shlex.quote(compiler)
                + ' -isysroot ' + shlex.quote(sdk) + ' "$@"\n')
path.chmod(0o755)
PY
PREFIX="$WORK/prefix"
STAGING="$WORK/output"
mkdir -p "$STAGING/ThirdParty/openport-j2534" "$STAGING/ThirdParty/libusb" "$STAGING/ThirdParty/Sources"

echo "Fetching openport-j2534 $OPENPORT_VERSION at $OPENPORT_COMMIT"
git init -q "$WORK/openport-j2534"
git -C "$WORK/openport-j2534" remote add origin "$OPENPORT_URL"
git -C "$WORK/openport-j2534" fetch -q --depth 1 origin "$OPENPORT_COMMIT"
git -C "$WORK/openport-j2534" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD
[ "$(git -C "$WORK/openport-j2534" rev-parse HEAD)" = "$OPENPORT_COMMIT" ] || exit 1
git -C "$WORK/openport-j2534" archive --format=tar --prefix="openport-j2534-${OPENPORT_VERSION}/" HEAD \
  | gzip -n > "$STAGING/ThirdParty/Sources/openport-j2534-${OPENPORT_VERSION}.tar.gz"

echo "Fetching and verifying libusb $LIBUSB_VERSION"
curl --fail --location --retry 3 --connect-timeout 20 --max-time 180 \
  "$LIBUSB_URL" -o "$STAGING/ThirdParty/Sources/libusb-${LIBUSB_VERSION}.tar.bz2"
printf '%s  %s\n' "$LIBUSB_SHA256" "$STAGING/ThirdParty/Sources/libusb-${LIBUSB_VERSION}.tar.bz2" | shasum -a 256 -c -
tar -xjf "$STAGING/ThirdParty/Sources/libusb-${LIBUSB_VERSION}.tar.bz2" -C "$WORK"

echo "Building libusb for $ARCHS (macOS $MACOSX_DEPLOYMENT_TARGET+)"
(
  cd "$WORK/libusb-${LIBUSB_VERSION}"
  configure_status=0
  CC="$DRIVER_CC" \
    CFLAGS="-O2 $ARCH_FLAGS -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" \
    LDFLAGS="$ARCH_FLAGS -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" \
    ./configure --prefix="$PREFIX" --disable-static --enable-shared --disable-dependency-tracking \
    || configure_status=$?
  cp config.log "$DRIVER_LOG_DIR/libusb-config.log"
  if [ "$configure_status" -ne 0 ]; then
    # Preserve the compiler's actual diagnostic before the temporary tree is removed.
    sed -n '1,180p' config.log >&2
    exit "$configure_status"
  fi
  make -j "$(sysctl -n hw.ncpu)"
  make install
)

git -C "$WORK/openport-j2534" apply "$OPENPORT_TEST_PATCH"

echo "Building and testing openport-j2534 for $ARCHS"
# Command-line overrides avoid pkg-config and any Homebrew installation.
# The Makefile uses ARCHS for every compile and link, including its unit tests.
# Preserve timestamped mock-test decisions if a device-loss timing check fails.
# This environment applies only to upstream's build/test process, not the app.
OPENPORT_LOG="$DRIVER_LOG_DIR/openport-driver-test.log" \
make -C "$WORK/openport-j2534" -j "$(sysctl -n hw.ncpu)" \
  ARCHS="$ARCHS" CC="$DRIVER_CC" \
  CFLAGS="-O2 -g -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" \
  LIBUSB_CFLAGS="-I$PREFIX/include/libusb-1.0" \
  LIBUSB_LIBS="$PREFIX/lib/libusb-1.0.dylib" \
  libj2534.dylib test

cp "$WORK/openport-j2534/libj2534.dylib" "$STAGING/libj2534.dylib"
cp "$PREFIX/lib/libusb-1.0.0.dylib" "$STAGING/libusb-1.0.0.dylib"
install_name_tool -id @rpath/libj2534.dylib "$STAGING/libj2534.dylib"
install_name_tool -change "$PREFIX/lib/libusb-1.0.0.dylib" @loader_path/libusb-1.0.0.dylib "$STAGING/libj2534.dylib"
install_name_tool -id @rpath/libusb-1.0.0.dylib "$STAGING/libusb-1.0.0.dylib"

cp "$WORK/openport-j2534/LICENSE" "$WORK/openport-j2534/NOTICE" "$STAGING/ThirdParty/openport-j2534/"
cp "$WORK/libusb-${LIBUSB_VERSION}/COPYING" "$STAGING/ThirdParty/libusb/LICENSE"
cp scripts/build-j2534-driver.sh "$STAGING/ThirdParty/rebuild-driver.sh"
cp "$OPENPORT_TEST_PATCH" "$STAGING/ThirdParty/openport-mock-device-loss.patch"
python3 - "$STAGING" "$OPENPORT_VERSION" "$OPENPORT_COMMIT" "$LIBUSB_VERSION" "$LIBUSB_SHA256" "$ARCHS" <<'PY'
import hashlib
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
openport_version, commit, libusb_version, libusb_sha, archs = sys.argv[2:]
provenance = {
    "architectures": archs.split(),
    "minimum_macos": "27.0",
    "openport_j2534": {
        "version": openport_version,
        "repository": "https://github.com/bisak/openport-j2534",
        "commit": commit,
        "license": "GPL-3.0-or-later",
        "source_archive": f"Sources/openport-j2534-{openport_version}.tar.gz",
    },
    "libusb": {
        "version": libusb_version,
        "repository": "https://github.com/libusb/libusb",
        "license": "LGPL-2.1-or-later",
        "source_archive": f"Sources/libusb-{libusb_version}.tar.bz2",
        "source_sha256": libusb_sha,
    },
    "build_script": "rebuild-driver.sh",
    "changes": "Upstream runtime source unchanged; mock-device-loss test wait adapted for macOS scheduling. Dylib install names are relative.",
}
for dependency in ("openport_j2534", "libusb"):
    source = root / "ThirdParty" / provenance[dependency]["source_archive"]
    provenance[dependency]["source_sha256"] = hashlib.sha256(source.read_bytes()).hexdigest()
(root / "ThirdParty" / "provenance.json").write_text(json.dumps(provenance, indent=2) + "\n")
PY

# Replace only our generated driver output, after the complete build succeeds.
mkdir -p build
rm -rf build/j2534
mv "$STAGING" build/j2534
echo "Built build/j2534 for $ARCHS; libraries will be signed during app packaging."
