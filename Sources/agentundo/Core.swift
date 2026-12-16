import Darwin
import Foundation

let fm = FileManager.default
let env = ProcessInfo.processInfo.environment
func physical(_ path: String) -> String {
  guard let ptr = realpath(path, nil) else { return path }
  defer { free(ptr) }
  return String(cString: ptr)
}
let home = physical(env["HOME"] ?? NSHomeDirectory())
let root = home + "/.agentundo"
let sessions = root + "/sessions"
let cwd = fm.currentDirectoryPath
let binary = Bundle.main.executableURL!.resolvingSymlinksInPath().path
struct Failure: Error, CustomStringConvertible {
  let description: String
  init(_ s: String) { description = s }
}
func warn(_ s: String) { FileHandle.standardError.write(Data(("agentundo: " + s + "\n").utf8)) }
func exists(_ p: String) -> Bool {
  var s = stat()
  return lstat(p, &s) == 0
}
func inside(_ p: String, _ dir: String) -> Bool { p == dir || p.hasPrefix(dir + "/") || dir == "/" }
func parent(_ p: String) -> String { (p as NSString).deletingLastPathComponent }
func mkdirs(_ p: String) throws {
  try fm.createDirectory(atPath: p, withIntermediateDirectories: true)
}
func save<T: Encodable>(_ item: T, _ p: String) throws {
  try JSONEncoder().encode(item).write(to: URL(fileURLWithPath: p), options: .atomic)
}
func read<T: Decodable>(_ p: String) throws -> T {
  try JSONDecoder().decode(T.self, from: Data(contentsOf: URL(fileURLWithPath: p)))
}
func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
func process(_ cmd: [String]) -> Process {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: cmd[0])
  p.arguments = Array(cmd.dropFirst())
  return p
}
@discardableResult func run(_ cmd: [String], capture: Bool = false) throws -> String {
  let p = process(cmd)
  let pipe = Pipe()
  if capture { p.standardOutput = pipe }
  try p.run()
  let data = capture ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
  p.waitUntilExit()
  let out = String(decoding: data, as: UTF8.self)
  guard p.terminationStatus == 0 else { throw Failure("\(cmd[0]) failed \(out)") }
  return out
}
struct Session: Codable {
  let id: String, repo: String, started: Double, snapshot: String?
  var dir: String { sessions + "/" + id }
  var exports: String {
    "export AGENTUNDO_SESSION=\(id)\nexport PATH=\(quote(root + "/bin")):\"$PATH\"\n"
  }
  static func load(_ requested: String?) throws -> Session {
    let id = try requested ?? env["AGENTUNDO_SESSION"] ?? read(root + "/latest")
    guard UUID(uuidString: id) != nil else { throw Failure("invalid session ID") }
    let s: Session = try read(sessions + "/" + id + "/session.json")
    guard s.id == id else { throw Failure("session mismatch") }
    return s
  }
}
struct Entry: Codable {
  let path: String, key: String, time: Double
}
struct Event: Codable {
  let path: String, kind: String, time: Double
}
func start(_ location: String, wrapped: Bool = false) throws -> Session {
  let mask = umask(0o077)
  defer { umask(mask) }
  let bin = root + "/bin"
  try mkdirs(bin)
  for name in ["rm", "rmdir", "unlink"] {
    let link = bin + "/" + name
    if (try? fm.destinationOfSymbolicLink(atPath: link)) == binary { continue }
    let temp = bin + "/" + UUID().uuidString
    try fm.createSymbolicLink(atPath: temp, withDestinationPath: binary)
    guard rename(temp, link) == 0 else { throw Failure("cannot install shim") }
  }
  var repo = physical(location)
  var cursor = repo
  while cursor != "/" {
    if exists(cursor + "/.git") {
      repo = cursor
      break
    }
    cursor = parent(cursor)
  }
  let started = Date().timeIntervalSince1970
  let s = Session(id: UUID().uuidString, repo: repo, started: started, snapshot: snapshot())
  try mkdirs(s.dir + "/trash")
  try mkdirs(s.dir + "/manifest")
  try save(s, s.dir + "/session.json")
  let p = process([binary, "_watch", s.id] + (wrapped ? [String(getpid())] : []))
  p.standardInput = FileHandle.nullDevice
  p.standardOutput = FileHandle.nullDevice
  fm.createFile(atPath: s.dir + "/watch.log", contents: nil)
  p.standardError = try FileHandle(forWritingTo: URL(fileURLWithPath: s.dir + "/watch.log"))
  try p.run()
  for _ in 0..<250 {
    if exists(s.dir + "/ready") {
      try save(s.id, root + "/latest")
      warn("session \(s.id), excluding \(repo)")
      return s
    }
    if !p.isRunning { break }
    usleep(20000)
  }
  try save(true, s.dir + "/stop")
  throw Failure("watcher failed, see \(s.dir)/watch.log")
}
func stop(_ s: Session) throws {
  try save(true, s.dir + "/stop")
  for _ in 0..<100 {
    if exists(s.dir + "/done") { return }
    usleep(15000)
  }
  warn("watcher did not confirm flush")
}
