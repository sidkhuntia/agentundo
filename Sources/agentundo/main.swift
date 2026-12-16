import Darwin
import Foundation

func main() throws -> Int32 {
  var args = Array(CommandLine.arguments.dropFirst())
  let name = (CommandLine.arguments[0] as NSString).lastPathComponent
  if ["rm", "rmdir", "unlink"].contains(name) { return try shim(name, args) }
  let usage =
    "agentundo start | stop [id] | wrap -- cmd ... | diff [id] | restore <path|--all> [id] [--force] [--snapshot] | hook <claude|codex>"
  let cmd = args.isEmpty ? "help" : args.removeFirst()
  switch cmd {
  case "start": print(try start(cwd).exports, terminator: "")
  case "stop": try stop(Session.load(args.first))
  case "_watch":
    try watch(Session.load(args.first), owner: args.dropFirst().first.flatMap(Int32.init))
  case "wrap":
    guard args.first == "--", args.count > 1 else { throw Failure(usage) }
    let s = try start(cwd, wrapped: true)
    defer { try? stop(s) }
    let p = process(["/usr/bin/env"] + args.dropFirst())
    var child = env
    child["PATH"] = root + "/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
    child["AGENTUNDO_SESSION"] = s.id
    p.environment = child
    try p.run()
    p.waitUntilExit()
    return p.terminationStatus + (p.terminationReason == .uncaughtSignal ? 128 : 0)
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
