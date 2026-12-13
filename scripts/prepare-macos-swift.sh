#!/bin/bash
# Sourced from the repository root by the macOS build and test entry points.
SWIFT_TEST_FLAGS=(--no-parallel)
unset SUBIESCOPE_CLT_APP_PATH
developer_dir="${DEVELOPER_DIR:-$(xcode-select -p)}"
if [[ "${developer_dir%/}" != */CommandLineTools ]]; then
  return 0
fi

# Standalone CLT 27.2 ships the SwiftUI.State wrapper but lacks StateMacro.
# An alias named State still resolves to the macro, so give it a distinct
# name only in a temporary copy of the app target. Xcode uses the original.
mkdir -p build
SUBIESCOPE_CLT_APP_PATH="$(mktemp -d build/CLTApp.XXXXXX)"
export SUBIESCOPE_CLT_APP_PATH
trap 'rm -rf "$SUBIESCOPE_CLT_APP_PATH"' EXIT
python3 - "$SUBIESCOPE_CLT_APP_PATH" <<'PY'
from pathlib import Path
import re
import sys

source = Path("Sources/SubieScope")
target = Path(sys.argv[1])
(target / "Windows").mkdir()  # excluded in Package.swift
for path in source.rglob("*.swift"):
    relative = path.relative_to(source)
    if relative.parts[0] == "Windows":
        continue
    output = target / relative
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(re.sub(r"(?m)^(\s*)@State\b", r"\1@SubieScopeState", path.read_text()))
(target / "CLTState.swift").write_text("import SwiftUI\ntypealias SubieScopeState<Value> = SwiftUI.State<Value>\n")
PY
SWIFT_TEST_FLAGS+=(-Xswiftc -plugin-path -Xswiftc "$developer_dir/usr/lib/swift/host/plugins/testing")
