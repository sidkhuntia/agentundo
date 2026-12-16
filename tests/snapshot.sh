#!/bin/bash
# Optional live test. Only mount and unmount run under sudo.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build
au="$PWD/.build/debug/agentundo"
unset AGENTUNDO_SESSION
sandbox="$(mktemp -d "$HOME/agentundo-snapshot.XXXXXXXX")"
export HOME="$sandbox"
mkdir "$sandbox/project"
cd "$sandbox/project"
echo original > "$sandbox/probe"
"$au" wrap -- /bin/rm "$sandbox/probe"
test ! -e "$sandbox/probe"
if "$au" restore "$sandbox/probe"; then
  echo "Expected restore without --snapshot to fail" >&2
  exit 1
fi
"$au" restore "$sandbox/probe" --snapshot
test "$(cat "$sandbox/probe")" = original
echo "Snapshot recovery passed. Inspect $sandbox before cleanup."
