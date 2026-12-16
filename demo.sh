#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build
au="$PWD/.build/debug/agentundo"
unset AGENTUNDO_SESSION
sandbox="$(mktemp -d /private/tmp/agentundo-demo.XXXXXXXX)"
export HOME="$sandbox"
trap '/bin/rm -rf "$sandbox"' EXIT
mkdir "$HOME/Library" "$HOME/Library Logs" "$HOME/project"
echo irreplaceable > "$HOME/Library/notes"
cd "$HOME/project"
"$au" wrap -- /bin/bash -eu -c '
  cd "$HOME"
  test "$(command -v rm)" = "$HOME/.agentundo/bin/rm"
  # Only relative operands in the disposable directory, even if PATH changes.
  printf "%s\n" "Library Logs" | /usr/bin/xargs rm -rf
  test ! -e Library
  test -d "Library Logs"
'
"$au" diff
"$au" restore --all
test "$(cat "$HOME/Library/notes")" = irreplaceable
echo "Recovered Library/notes and verified its contents."
