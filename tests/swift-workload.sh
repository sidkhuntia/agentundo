#!/bin/bash
# Build a clean copy of this package under observation, then damage and restore source.
set -euo pipefail
cd "$(dirname "$0")/.."
au="${1:-$PWD/.build/release/agentundo}"
sandbox=$(mktemp -d /private/tmp/agentundo-build.XXXXXXXX)
cleanup() {
  if [[ -n "${daemon:-}" ]]; then kill "$daemon" 2>/dev/null || true; wait "$daemon" || true; fi
  /bin/rm -rf "$sandbox"
}
trap cleanup EXIT
project="$sandbox/example"
mkdir "$project"
cp -R Package.swift Sources "$project"
export HOME="$sandbox"
"$au" protect "$project"
baseline=$("$au" history "$project" | awk 'NR==1 {print $1}')
test "${#baseline}" = 36
"$au" _serve > "$sandbox/service.log" 2>&1 &
daemon=$!
sleep 1
swift build --package-path "$project" --scratch-path "$sandbox/build"
"$sandbox/build/debug/agentundo" --version
printf '\n// user edit\n' >> "$project/Sources/agentundo/main.swift"
swift build --package-path "$project" --scratch-path "$sandbox/build"
for i in {1..30}; do
  latest=$("$au" history "$project" | awk 'NR==1 {print $1}')
  if [[ "$latest" != "$baseline" ]]; then break; fi
  sleep 1
done
test "$latest" != "$baseline" || { cat "$sandbox/service.log"; exit 1; }
sourcefile="$project/Sources/agentundo/main.swift"
echo damaged > "$sourcefile"
"$au" recover "$baseline" "$sourcefile" --force
cmp "$sourcefile" Sources/agentundo/main.swift
echo "PASS SwiftPM clean build, incremental build, baseline recovery"
