#!/bin/bash
# Launch only a local bundle. Never terminate a running diagnostic session.
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-run}"
case "$mode" in
  run|--verify|--debug|--logs|--telemetry) ;;
  *) echo "usage: $0 [run|--verify|--debug|--logs|--telemetry]" >&2; exit 2 ;;
esac

app="$PWD/build/SubieScope.app"
if [[ "$mode" == --verify ]]; then
  scripts/package-macos.sh
else
  scripts/build-app.sh
fi

if pgrep -x SubieScope >/dev/null; then
  echo "Build ready at $app. Quit the running SubieScope after saving any active session." >&2
  exit 1
fi
if [[ "$mode" == --debug ]]; then
  exec lldb -- "$app/Contents/MacOS/SubieScope"
fi
/usr/bin/open -n "$app" --args -autoConnect NO -autoUpdateCheck NO
case "$mode" in
  --verify)
    sleep 3
    pgrep -x SubieScope >/dev/null
    echo "Launched $app"
    ;;
  --logs) exec /usr/bin/log stream --info --style compact --predicate 'process == "SubieScope"' ;;
  --telemetry) exec /usr/bin/log stream --info --style compact --predicate 'subsystem == "nl.marvinvisser.subiescope"' ;;
esac
