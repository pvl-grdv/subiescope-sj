# macOS build and verification

The supported target is Apple Silicon on the latest stable major macOS release.
The current package targets macOS 27.0. GitHub Actions uses the native
[`xcode-27` ARM image](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md)
with Xcode 27.2 and checks the actual OS and architecture at job start. GitHub
updates the image independently of Apple security updates. The CI log and
build manifest record the actual version and SDK.

## Download the package

In the repository’s **Actions** tab, select a successful run of the macOS workflow. Download the only application artifact,
`SubieScope-macos-arm64-…`. Extract the outer archive, run
`shasum -a 256 -c checksums.sha256` inside it, then extract the inner app archive.
The artifact expires after 14 days. Development builds are ad-hoc signed.

The app build number is `run_number.run_attempt`. A new workflow run increases
the first number, and rerunning that same run increases the second. The
numbers are local to the repository and its workflow. Check the
`*.build-info.json` in the artifact or
`SubieScope.app/Contents/Resources/build-info.json` in an installed copy for
the build number, source commit, deployment target and bundled driver.
The workflow verifies the number inside the app and ZIP and displays it in
the job summary.

## Build and test locally

Use an Apple Silicon Mac with the macOS 27 SDK, Xcode 27.2 or compatible
Command Line Tools and Python 3.10+. From the checkout root:

```sh
scripts/package-macos.sh
scripts/test-macos.sh
```

The same scripts support standalone Command Line Tools 27.2. That toolchain
omits the SwiftUI State macro plugin. The scripts stage a temporary copy of
the app target with an alias for the SwiftUI State property wrapper and pass
the installed Swift Testing plugin path to the test runner. Full Xcode builds
use the original sources. Neither workflow rewrites files under `Sources/`.

For a local build and launch, use `./script/build_and_run.sh`. Add `--verify`
to package the app with the bundled driver and confirm the new process starts.
The launcher leaves an existing SubieScope session running and exits before
opening a second instance.

Branch and release-tag pushes run these two commands in one ARM job. You can
also run it manually. The resulting archive is unpacked and checked before
upload, including executable architectures, signature, deployment targets,
driver loading, CLI startup and bundled dependency links. The tests are
hardware-free. The [Python tool guide](subarukit-tools.md) covers optional local data checks.

The bundled driver uses the pinned OpenPort J2534 0.5.0 and libusb 1.0.29
sources from `scripts/build-j2534-driver.sh`. The OpenPort mock-device-loss
test waits for the simulated reader's terminal state with a bounded deadline.
The runtime driver source stays pinned. The package retains the test patch,
source archives, licenses and dependency provenance.

The ZIP and checksum are in `build/artifacts/`. `CONFIG=debug` selects a debug
build. `BUNDLE_J2534=0` builds an app for use with an externally installed
driver. `scripts/build-app.sh` builds the unarchived app. The packaging script
strips logger definitions before signing.

## Optional Developer ID signing and notarization

GitHub Actions deliberately need no Apple certificates. A maintainer
who has a Developer ID Application certificate in their local keychain and
their own `notarytool` keychain profile can use the existing release script:

```sh
SIGN_IDENTITY="Developer ID Application: Your Name (YOURTEAMID)" \
NOTARY_PROFILE="your-notarytool-profile" \
BUNDLE_J2534=1 \
scripts/release.sh
```

This signs the nested libraries and helpers with the same identity, enables
the hardened runtime, creates a signed DMG, submits it to Apple, and validates
the stapled notarization ticket. A certificate or account is not created by
these scripts. Keep `PUBLISH` at its default of `0` while building and reviewing
the artifact; `PUBLISH=1` is the existing explicit GitHub Release publishing
operation. Publishing a release is separate from running CI.

See Apple's documentation for
[notarizing macOS software](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).
Do not treat a successful ad-hoc signature verification as a notarization result.

## When a run fails

Open the failed job and its first failed step. Compiler and test errors appear
in the normal job log; `build-logs-*` also retains the test, packaging, and libusb configuration logs
for seven days when they were created. Missing logger definitions fail before
tests. A driver source download or checksum failure fails packaging rather
than producing an artifact with a missing driver. A missing helper, wrong
architecture, external dylib reference, invalid signature, or broken archive
also fails the job before the app artifact is uploaded.

The workflow uses repository read access and uploads its own build artifacts.
