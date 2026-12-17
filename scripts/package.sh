#!/bin/bash
# Build an ad-hoc signed universal CLI with the local macOS SDK.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/.build/downloads"
mkdir -p "$out"
stage=$(mktemp -d "$out/stage.XXXXXXXX")
trap '/bin/rm -rf "$stage"' EXIT
for arch in arm64 x86_64; do
  xcrun swiftc -swift-version 5 -O -whole-module-optimization -module-name agentundo \
    -target "$arch-apple-macosx13.0" Sources/agentundo/*.swift -o "$stage/$arch"
done
xcrun lipo -create "$stage/arm64" "$stage/x86_64" -output "$stage/agentundo"
codesign --force --sign - "$stage/agentundo"
codesign --verify --all-architectures "$stage/agentundo"
archs=$(xcrun lipo -archs "$stage/agentundo")
[[ "$archs" == *arm64* && "$archs" == *x86_64* ]]
version=$("$stage/agentundo" --version | awk '{print $2}')
archive="agentundo-$version-macos-universal.tar.gz"
cp LICENSE README.md "$stage/"
COPYFILE_DISABLE=1 tar -czf "$out/$archive" -C "$stage" agentundo LICENSE README.md
cd "$out"
shasum -a 256 "$archive" > SHA256SUMS
shasum -a 256 -c SHA256SUMS
