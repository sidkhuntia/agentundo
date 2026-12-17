# agentundo

`agentundo` is an experimental macOS utility for recovering files affected during coding-agent work. Version 0.2.0 adds protected folders: opt-in, automatic APFS clone generations of a directory that you restore with one command. The original session mode, which combines same-volume trash for intercepted delete commands with a file event log and an optional local snapshot restore, remains available.

## Install

Requirements: macOS 13 or later, Swift toolchain, Git, and an APFS Data volume. Installation builds the Swift source locally (the curl installer does not download a prebuilt binary) and places one executable in `~/.local/bin`; it does not use sudo. Release notes and tags are on [GitHub Releases](https://github.com/sidkhuntia/agentundo/releases).

```sh
curl -fsSL https://raw.githubusercontent.com/sidkhuntia/agentundo/main/install.sh | bash
export PATH="$HOME/.local/bin:$PATH"
```

A [universal macOS download](https://github.com/sidkhuntia/agentundo/releases/latest) is also available for Apple Silicon and Intel. Verify the archive with the accompanying SHA256SUMS. The binary is ad-hoc signed and has no Apple notarization. macOS may block downloaded builds. The source installer above builds locally.

Alternatively, build and install manually:

```sh
swift build -c release
mkdir -p "$HOME/.local/bin"
install -m 755 .build/release/agentundo "$HOME/.local/bin/agentundo"
```

Use a stable executable path; the delete-command shims and optional hooks refer to it. Run as your normal user.

## Protect a folder (v0.2.0)

Protected folders need no `sudo`, no Apple entitlement and no `wrap`. You opt in per directory, and agentundo keeps APFS directory clones of it that you can recover from later.

```sh
agentundo enable        # opt in: run the background LaunchAgent
agentundo protect ~/Developer/app   # takes a baseline clone before returning
agentundo status                    # protected folders and agent state
agentundo history ~/Developer/app   # generations, newest first, each with a UUID
agentundo checkpoint                # checkpoint protected folders now
# Pick a UUID from before the change, then set id to that UUID.
# agentundo recover "$id" "$HOME/Developer/app/src/main.swift"
# Only to replace an existing version after review
# agentundo recover "$id" "$HOME/Developer/app/src/main.swift" --force
# agentundo unprotect ~/Developer/app
# agentundo disable
```

- `enable` and `disable` turn the background agent on and off. Nothing runs until you enable it.
- `protect <dir>` registers a folder and takes a synchronous baseline: the command returns once the first generation exists.
- `unprotect <dir>` stops protecting a folder.
- `history [dir]` lists generations with their UUIDs, newest first. The UUID is the first column. Omit `dir` to list every protected folder.
- `checkpoint` creates a generation for each changed protected folder immediately instead of waiting for the agent.
- `status` shows the protected folders and whether the agent is running.
- `recover <UUID> <absolute-path> [--force]` restores one absolute path from the generation. It skips an existing destination unless you pass `--force`.

When the agent sees a folder change, it marks the folder dirty and later clones the whole directory with APFS. Each clone captures all contents of the folder. agentundo keeps the last 20 generations per folder and removes older ones.

The service checks registrations every five seconds. It aims to checkpoint after two quiet seconds or after 15 seconds of continuous activity. Large folders or failed operations can take longer. Before a risky command, run `agentundo checkpoint` and check the UUID. A metadata scan skips unchanged directories and may miss edits that preserve file metadata.

Choose small folders on the same APFS volume as `~/.agentundo`. Overlapping folders and ancestors of the history store (including your whole home) are refused. Include only data you want retained, since Git internals, credentials, dependencies and build outputs are included. History is private to your user, which also means another process running as you can change it. macOS privacy settings may limit access. Unprotecting keeps existing history. After updating the executable, run `agentundo enable` again if you use the service.

**Recovery safety** — Use a full UUID. An existing destination requires `--force`, which first checkpoints the live folder. Restoring a directory with this flag replaces the entire subtree. Pause writers during recovery. The 20-generation limit is a count, not a disk quota.

Limits of protected folders:

- Changes made between checkpoints can be lost. A file created and deleted before the next generation is never captured.
- A generation is a copy of the whole directory at one moment. It does not guarantee consistency across several files that were being written together.
- Clones use disk space as files diverge from the originals, and they protect only the folders you named.
- This is not a backup system. Keep independent backups.

Session mode, described below, is unchanged and works alongside protected folders.

## Start a session (original mode)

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

## How session mode works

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

## Session mode limits and safety

The limits below apply to session mode. Protected-folder limits are listed above.

- This is an experiment, not a backup system. Keep independent backups and inspect `diff` before bulk restore.
- Interception applies only when `rm`, `unlink`, or `rmdir` resolves through the installed PATH. Absolute command paths, shell builtins, direct system calls, agent edit tools, and processes that reset PATH bypass it.
- FSEvents can coalesce or miss events. A gap warning means the change list may be incomplete. It observes activity from all processes in the home directory, and bulk restore can include unrelated application changes.
- The project directory is excluded from event tracking and bulk restore. Selected cache directories are filtered from the event stream. Captured deleted items can still be restored individually.
- A session snapshot is best effort and may be absent, purged, or lack a file created after the snapshot. Snapshot restoration requires an explicit `--snapshot` option and `sudo` for the read-only APFS mount. The regular installer and session startup do not use sudo. Trash-based recovery remains available if snapshot creation fails.
- Existing restore destinations are skipped by default. `--force` applies to one explicit path and swaps in the restored copy, retaining the displaced version in a hidden sibling. Be careful with directories and concurrent writers.
- Trash is retained after restoration; there is no automatic cleanup or retention limit. Check disk use and sensitive contents.
- Hooks for Claude Code and Codex are optional: `agentundo hook claude` or `agentundo hook codex`. They modify the respective user settings file and keep a backup. Review hook trust prompts and restart the client.

See the [project site](https://agentundo-ett.pages.dev/) for more information.

## Try the accident safely

Run `./demo.sh` from a checkout. It reproduces an xargs space-splitting mistake inside a disposable home, restores a directory and verifies its contents. Run `./tests/integration.sh` for the shim and session tests. Both request real, purgeable local snapshots.

The privileged round trip remains **unverified**. The optional `./tests/snapshot.sh` test bypasses the shim and requests sudo to mount the snapshot. Client hook behavior also needs live validation. Use `wrap` for PATH injection with Codex.

[MIT license](LICENSE)
