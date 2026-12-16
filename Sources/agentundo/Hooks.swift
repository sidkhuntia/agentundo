import Foundation

func hook(_ cmd: String, _ args: [String]) throws {
  guard let agent = args.first, ["claude", "codex"].contains(agent) else {
    throw Failure("expected claude or codex")
  }
  if cmd == "hook" {
    let dir = agent == "claude" ? home + "/.claude" : (env["CODEX_HOME"] ?? home + "/.codex")
    let path = dir + (agent == "claude" ? "/settings.json" : "/hooks.json")
    try mkdirs(dir)
    var config = [String: Any]()
    if exists(path) {
      guard
        let obj = try JSONSerialization.jsonObject(
          with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any]
      else { throw Failure("invalid settings") }
      config = obj
    }
    guard var hooks = (config["hooks"] ?? [:]) as? [String: Any] else {
      throw Failure("invalid hooks")
    }
    for (event, action) in [("SessionStart", "_begin"), ("SessionEnd", "_end")] {
      guard var groups = (hooks[event] ?? []) as? [[String: Any]] else {
        throw Failure("invalid \(event)")
      }
      let command = quote(binary) + " " + action + " " + agent
      if !groups.contains(where: { group in
        (group["hooks"] as? [[String: Any]])?.contains { $0["command"] as? String == command }
          == true
      }) {
        groups.append([
          "hooks": [
            ["type": "command", "command": command, "timeout": action == "_begin" ? 30 : 3]
          ]
        ])
      }
      hooks[event] = groups
    }
    config["hooks"] = hooks
    let data = try JSONSerialization.data(
      withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
    if exists(path), try Data(contentsOf: URL(fileURLWithPath: path)) == data { return }
    if exists(path) { try fm.copyItem(atPath: path, toPath: path + ".backup-" + UUID().uuidString) }
    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    print(
      "Installed \(path). Restart and review hook trust. Use wrap for guaranteed PATH injection at launch."
    )
    return
  }
  if env["AGENTUNDO_SESSION"] != nil { return }
  let data = FileHandle.standardInput.readDataToEndOfFile()
  guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
    let id = obj["session_id"] as? String, !id.isEmpty,
    id.utf8.count < 180, id.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) })
  else { throw Failure("invalid hook session") }
  let key = root + "/" + agent + "-" + id
  let previous = (try? read(key) as String).flatMap { try? Session.load($0) }
  if cmd == "_end" {
    if let s = previous {
      try stop(s)
      try fm.removeItem(atPath: key)
    }
  } else {
    let s = try previous ?? start(obj["cwd"] as? String ?? cwd)
    try save(s.id, key)
    if agent == "claude", let path = env["CLAUDE_ENV_FILE"] {
      let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
      try file.seekToEnd()
      try file.write(contentsOf: Data(("\n" + s.exports).utf8))
      try file.close()
    }
  }
}
