#!/bin/bash
set -euo pipefail
au="${1:-$PWD/.build/release/agentundo}"
sandbox=$(mktemp -d /private/tmp/agentundo-history.XXXXXXXX)
trap '/bin/rm -rf "$sandbox"' EXIT
export HOME="$sandbox"
dir="$HOME/Work files"
mkdir -p "$dir"
echo initial > "$dir/data"
if "$au" protect "$HOME"; then exit 1; fi
"$au" protect "$dir"
ids() { "$au" history "$dir" | awk 'length($1)==36 {print $1}'; }
first=$(ids)
test -n "$first"
for i in {1..22}; do
  echo "$i" > "$dir/data"
  "$au" checkpoint >/dev/null
done
test "$(ids | wc -l)" -eq 20
if ids | grep -Fx "$first"; then exit 1; fi
latest=$(ids | sed -n '1p')
echo newer > "$dir/data"
"$au" recover "$latest" "$dir/data" || true
test "$(cat "$dir/data")" = newer
"$au" recover "$latest" "$dir/data" --force
test "$(cat "$dir/data")" = 22
"$au" unprotect "$dir"
echo 'PASS retention and conflict handling'
bulk="$dir/bulk"
mkdir "$bulk"
python3 - "$bulk" <<'PY'
from pathlib import Path
import sys
for i in range(5000):
    (Path(sys.argv[1])/str(i)).write_text(f"file {i}")
PY
"$au" protect "$dir"
id=$(ids | sed -n '1p')
/bin/rm -rf "$bulk"
"$au" recover "$id" "$bulk"
python3 - "$bulk" <<'PY'
from pathlib import Path
import sys
folder = Path(sys.argv[1])
assert len(list(folder.iterdir())) == 5000
for i in range(5000):
    assert (folder/str(i)).read_text() == f"file {i}"
print("PASS all 5000 recovered files")
PY
