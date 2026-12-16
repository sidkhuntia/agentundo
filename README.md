# agentundo

`agentundo` is an experimental macOS utility for recovering files affected during coding-agent work. It combines same-volume trash for intercepted delete commands with a file event log, and can optionally copy from a local Time Machine snapshot during restore.

## Install

Requirements: macOS 13 or later, Swift toolchain, Git, and an APFS Data volume. Installation builds the Swift source locally and places one executable in `~/.local/bin`; it does not use sudo.

```sh
curl -fsSL https://raw.githubusercontent.com/sidkhuntia/agentundo/main/install.sh | bash
export PATH="$HOME/.local/bin:$PATH"
```

Alternatively, build and install manually:

```sh
swift build -c release
mkdir -p "$HOME/.local/bin"
install -m 755 .build/release/agentundo "$HOME/.local/bin/agentundo"
```

Use a stable executable path; the delete-command shims and optional hooks refer to it. Run as your normal user.

## Start a session

The most reliable way to ensure child processes inherit the interception path is `wrap`:

```sh
agentundo wrap -- claude
# or
agentundo wrap -- codex
```

For a manual session, evaluate the exports in a subshell and stop the watcher when done:

```sh
(
  exports=$(agentundo start) || exit 1
  eval "$exports"
  trap 'agentundo stop "$AGENTUNDO_SESSION"' EXIT
  # Run the coding agent here.
)
```

Review detected paths before restoring:

```sh
agentundo diff
agentundo restore "$HOME/Documents/lost file"
agentundo restore --all
```

Session IDs are printed to stderr. Commands use `AGENTUNDO_SESSION`, then the latest session; pass an explicit ID to select another session, for example `agentundo diff <id>`. Use `agentundo stop <id>` to stop an abandoned watcher.

## How it works

```mermaid
flowchart LR
  A[Agent process] -->|PATH delete command| B[agentundo rm / unlink / rmdir shim]
  B -->|same volume rename| C[Private session trash]
  D[FSEvents for home directory] --> E[Session event log]
  C --> F[diff and restore]
  E --> F
  G[Optional local snapshot] -->|explicit snapshot restore with sudo| F
```

Session data is stored under `~/.agentundo/sessions/<id>/`. Delete shims move targets into per-session trash on the same filesystem. FSEvents records observed changes under the home directory. Restore tries captured trash first, then, only with `--snapshot`, the session’s local snapshot for covered home paths.

## Limits and safety

- This is an experiment, not a backup system. Keep independent backups and inspect `diff` before bulk restore.
- Interception applies only when `rm`, `unlink`, or `rmdir` resolves through the installed PATH. Absolute command paths, shell builtins, direct system calls, agent edit tools, and processes that reset PATH bypass it.
- FSEvents can coalesce or miss events. A gap warning means the change list may be incomplete. It observes activity from all processes in the home directory, and bulk restore can include unrelated application changes.
- The project directory is excluded from event tracking and bulk restore. Selected cache directories are filtered from the event stream. Captured deleted items can still be restored individually.
- A session snapshot is best effort and may be absent, purged, or lack a file created after the snapshot. Snapshot restoration requires an explicit `--snapshot` option and `sudo` for the read-only APFS mount. The regular installer and session startup do not use sudo. Trash-based recovery remains available if snapshot creation fails.
- Existing restore destinations are skipped by default. `--force` applies to one explicit path and swaps in the restored copy, retaining the displaced version in a hidden sibling. Be careful with directories and concurrent writers.
- Trash is retained after restoration; there is no automatic cleanup or retention limit. Check disk use and sensitive contents.
- Hooks for Claude Code and Codex are optional: `agentundo hook claude` or `agentundo hook codex`. They modify the respective user settings file and keep a backup. Review hook trust prompts and restart the client.

See the [project site](https://sidkhuntia.github.io/agentundo/) for more information.

## Try the accident safely

Run `./demo.sh` from a checkout. It reproduces an xargs space-splitting mistake inside a disposable home, restores a directory and verifies its contents. Run `./tests/integration.sh` for the shim and session tests. Both request real, purgeable local snapshots.

The privileged round trip remains **unverified**. The optional `./tests/snapshot.sh` test bypasses the shim and requests sudo to mount the snapshot. Client hook behavior also needs live validation. Use `wrap` for PATH injection with Codex.

[MIT license](LICENSE)
