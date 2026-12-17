import Darwin
import Foundation

func main() throws -> Int32 {
  var args = Array(CommandLine.arguments.dropFirst())
  let name = (CommandLine.arguments[0] as NSString).lastPathComponent
  if ["rm", "rmdir", "unlink"].contains(name) { return try shim(name, args) }
  let usage = """
    agentundo 0.2.0 — local file recovery for macOS

    Folder history (APFS, no sudo)
      agentundo enable | disable | status
      agentundo protect <folder> | unprotect <folder>
      agentundo checkpoint | history [folder]
      agentundo recover <checkpoint-id> <absolute-path> [--force]

    Agent sessions
      agentundo wrap -- <command> [arguments...]
      agentundo start | stop [session-id] | diff [session-id]
      agentundo restore <path|--all> [session-id] [--force] [--snapshot]
      agentundo hook <claude|codex>
    """
  let cmd = args.isEmpty ? "help" : args.removeFirst()
  switch cmd {
  case "--version", "version": print("agentundo 0.2.0")
  case "enable", "disable", "_serve", "status":
    guard args.isEmpty else { throw Failure(usage) }
    _ = umask(0o077)
    try serviceCommand(cmd)
    if cmd == "status" { try historyCommand([cmd]) }
  case "protect", "unprotect", "checkpoint", "history", "recover":
    _ = umask(0o077)
    try historyCommand([cmd] + args)
  case "start": print(try start(cwd).exports, terminator: "")
  case "stop": try stop(Session.load(args.first))
  case "_watch":
    try watch(Session.load(args.first), owner: args.dropFirst().first.flatMap(Int32.init))
  case "wrap":
    guard args.first == "--", args.count > 1 else { throw Failure(usage) }
    let s = try start(cwd, wrapped: true)
    defer { try? stop(s) }
    // Foundation.Process creates a separate process group on macOS. An
    // interactive child then receives SIGTTIN on its first terminal read.
    // With default spawn attributes the child shares our foreground group.
    let command =
      [
        "/usr/bin/env", "PATH=" + root + "/bin:" + (env["PATH"] ?? "/usr/bin:/bin"),
        "AGENTUNDO_SESSION=" + s.id,
      ] + args.dropFirst()
    var argv = command.map { strdup($0) } + [nil]
    defer { for ptr in argv { free(ptr) } }
    guard !argv.dropLast().contains(where: { $0 == nil }) else { throw Failure("out of memory") }
    var pid: pid_t = 0
    let result = posix_spawn(&pid, "/usr/bin/env", nil, nil, &argv, environ)
    guard result == 0 else { throw Failure(String(cString: strerror(result))) }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1 {
      if errno != EINTR { throw Failure(String(cString: strerror(errno))) }
    }
    let signalNumber = status & 0x7f
    return signalNumber == 0 ? (status >> 8) & 0xff : 128 + signalNumber
  case "diff": try diff(Session.load(args.first))
  case "restore":
    let snapshot = args.contains("--snapshot")
    args.removeAll { $0 == "--snapshot" }
    let force = args.contains("--force")
    args.removeAll { $0 == "--force" }
    guard (1...2).contains(args.count) else { throw Failure(usage) }
    try restore(Session.load(args.dropFirst().first), args[0], force: force, snapshot: snapshot)
  case "hook", "_begin", "_end": try hook(cmd, args)
  case "help", "--help", "-h": print(usage)
  default: throw Failure(usage)
  }
  return 0
}
do { exit(try main()) } catch {
  warn(String(describing: error))
  exit(1)
}
