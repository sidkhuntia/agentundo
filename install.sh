#!/bin/bash
set -euo pipefail

repo="https://github.com/sidkhuntia/agentundo.git"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/agentundo-install.XXXXXX")"
trap '/bin/rm -rf "$tmp"' EXIT

command -v swift >/dev/null || { echo "Swift is required (Xcode command line tools or Xcode)." >&2; exit 1; }
git clone --depth 1 --branch main "$repo" "$tmp/source"
cd "$tmp/source"
swift build -c release
mkdir -p "$HOME/.local/bin"
install -m 755 .build/release/agentundo "$HOME/.local/bin/agentundo"
printf 'Installed agentundo at %s\n' "$HOME/.local/bin/agentundo"
case ":${PATH}:" in *":$HOME/.local/bin:"*) ;; *) printf 'Add to PATH: export PATH="$HOME/.local/bin:$PATH"\n' ;; esac
