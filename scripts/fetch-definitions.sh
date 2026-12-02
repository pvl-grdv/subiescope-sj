#!/bin/bash
# Stage upstream XML for local development, or both XMLs for the integration tests.
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 scripts/fetch-definitions.py "$@"
