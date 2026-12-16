#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build
au="$PWD/.build/debug/agentundo"
unset AGENTUNDO_SESSION
sandbox="$(mktemp -d /private/tmp/agentundo-test.XXXXXXXX)"
export CODEX_HOME="$sandbox/.codex"
export HOME="$sandbox"
trap '/bin/rm -rf "$sandbox"' EXIT
mkdir "$HOME/repo" "$HOME/Caches" "$HOME/node_modules"
cd "$HOME/repo"
echo before > "$HOME/observed"
echo before > "$HOME/gone"
"$au" wrap -- /bin/bash -eu <<'SH'
test "$(command -v rm)" = "$HOME/.agentundo/bin/rm"
echo ignored > here
cd "$HOME"
echo changed > observed
/bin/rm gone
echo x > Caches/ignored
echo x > node_modules/ignored
mkdir -p "two words/subdir" empty
echo before > "two words/subdir/text"
ln -s observed link
ln -s missing dangling
unlink link
rm dangling
test -f observed
if rm "two words"; then exit 1; fi
if rmdir "two words"; then exit 1; fi
rmdir empty
rm -rf "two words" missing
rm -f missing/child
if rm missing; then exit 1; fi
if rm -i observed; then exit 1; fi
echo original > "a b"
rm "a b"
echo second > "a b"
rm "a b"
echo newer > "a b"
touch glob1 glob2 ./-dash
rm glob*
rm -- -dash
sleep 1
SH
out=$("$au" diff)
echo "$out"
grep -q 'modified.*observed' <<<"$out"
grep -q 'removed.*gone' <<<"$out"
! grep -Eq 'ignored|here|.agentundo/' <<<"$out" || exit 1
"$au" restore "$HOME/a b"
test "$(cat "$HOME/a b")" = newer
"$au" restore --force "$HOME/a b"
test "$(cat "$HOME/a b")" = original
for f in "two words" link dangling empty glob1 glob2 -dash; do "$au" restore "$HOME/$f"; done
test -d "$HOME/empty"
test -L "$HOME/dangling"
test "$(readlink "$HOME/link")" = observed
test "$(cat "$HOME/two words/subdir/text")" = before
mkdir "$HOME/.claude"
echo '{"other":true}' > "$HOME/.claude/settings.json"
test "$CODEX_HOME" = "$sandbox/.codex"
test "$HOME" = "$sandbox"
for agent in claude codex; do "$au" hook "$agent"; "$au" hook "$agent"; done
grep -q other "$HOME/.claude/settings.json"
for f in "$HOME/.claude/settings.json" "$CODEX_HOME/hooks.json"; do
  test "$(grep -c _begin "$f")" = 1
  test "$(grep -c _end "$f")" = 1
done
touch "$HOME/hook.env"
export CLAUDE_ENV_FILE="$HOME/hook.env"
echo '{"session_id":"probe"}' | "$au" _begin claude
( source "$CLAUDE_ENV_FILE"; echo hello > "$HOME/hookfile"; rm "$HOME/hookfile" )
echo '{"session_id":"probe"}' | "$au" _end claude
"$au" restore "$HOME/hookfile"
test "$(cat "$HOME/hookfile")" = hello
(
  exports=$("$au" start)
  eval "$exports"
  echo manual > "$HOME/manual"
  rm "$HOME/manual"
  "$au" stop
  test -f "$HOME/.agentundo/sessions/$AGENTUNDO_SESSION/done"
  "$au" restore "$HOME/manual"
  test "$(cat "$HOME/manual")" = manual
)
echo PASS
