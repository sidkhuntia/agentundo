import CryptoKit
import Darwin
import Foundation

// Directory history: protected directories get point-in-time APFS clones.
//
// Layout under <store>/history:
//   .registry.lock           serialises protect/unprotect
//   <hid>.lock               per protected directory flock
//   <hid>/meta.json          {path, active, created}
//   <hid>/gens/<UUID>/       published generation: data/ (clone) + gen.json
//   <hid>/tmp/               unpublished clones; generations appear via rename(2)

private let keepGenerations = 20
private let renameSwap = UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY)
private let renameExcl = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)

struct HistoryMeta: Codable {
  let path: String
  var active: Bool
  let created: Double
}
struct Generation: Codable {
  let id: String, path: String, time: Double, seq: Int, fingerprint: String
}

private var historyRoot: String { root + "/history" }
private func hid(_ path: String) -> String {
  SHA256.hash(data: Data(path.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
}
private func hdir(_ path: String) -> String { historyRoot + "/" + hid(path) }
private func lockPath(_ path: String) -> String { historyRoot + "/" + hid(path) + ".lock" }
private func errText() -> String { String(cString: strerror(errno)) }

private func prepareStore() throws {
  try mkdirs(historyRoot)
  guard physical(root) == root, physical(historyRoot) == historyRoot else {
    throw Failure("history storage must not be symlinked")
  }
  chmod(root, 0o700)
  chmod(historyRoot, 0o700)
}

private func withFlock<T>(_ path: String, _ body: () throws -> T) throws -> T {
  try prepareStore()
  let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
  guard fd >= 0 else { throw Failure("cannot open lock \(path): \(errText())") }
  defer { close(fd) }
  while flock(fd, LOCK_EX) != 0 {
    if errno != EINTR { throw Failure("cannot lock \(path): \(errText())") }
  }
  defer { flock(fd, LOCK_UN) }
  return try body()
}

private func names(_ dir: String) throws -> [String] {
  guard let d = opendir(dir) else { throw Failure("cannot read \(dir): \(errText())") }
  defer { closedir(d) }
  var out = [String]()
  while let e = readdir(d) {
    var ent = e.pointee
    let name = withUnsafePointer(to: &ent.d_name) {
      $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
    }
    if name != "." && name != ".." { out.append(name) }
  }
  return out.sorted()
}

private func isDir(_ s: stat) -> Bool { s.st_mode & S_IFMT == S_IFDIR }

private func forceRemove(_ p: String) {
  guard exists(p) else { return }
  if (try? fm.removeItem(atPath: p)) != nil { return }
  warn("unable to clean up \(p)")
}

// MARK: cloning

private func cloneOne(_ src: String, _ dst: String) throws {
  guard clonefile(src, dst, UInt32(CLONE_NOFOLLOW)) == 0 else {
    throw Failure(
      "clonefile \(src) -> \(dst): \(errText()) (APFS volume shared with store required)")
  }
}

private func fingerprint(_ dir: String, skip: String) throws -> String {
  var h = SHA256()
  func visit(_ path: String, _ rel: String) throws {
    for name in try names(path) {
      let p = path + "/" + name
      if p == skip { continue }
      var s = stat()
      guard lstat(p, &s) == 0 else { throw Failure("file changed during scan: " + p) }
      let r = rel + "/" + name
      if isDir(s) {
        h.update(data: Data("\(r)|d|\(s.st_mode)\n".utf8))
        try visit(p, r)
      } else {
        h.update(
          data: Data(
            "\(r)|\(s.st_mode)|\(s.st_size)|\(s.st_mtimespec.tv_sec).\(s.st_mtimespec.tv_nsec)|\(s.st_ino)\n"
              .utf8))
      }
    }
  }
  try visit(dir, "")
  return h.finalize().map { String(format: "%02x", $0) }.joined()
}

// MARK: registry

private func loadMeta(_ hash: String) -> HistoryMeta? {
  try? read(historyRoot + "/" + hash + "/meta.json") as HistoryMeta
}
private func allMeta() -> [HistoryMeta] {
  ((try? names(historyRoot)) ?? []).compactMap { loadMeta($0) }.sorted { $0.path < $1.path }
}

func protectedPaths() throws -> [String] {
  allMeta().filter { $0.active }.map { $0.path }
}

private func resolveDir(_ arg: String) -> String {
  physical(arg.hasPrefix("/") ? arg : cwd + "/" + arg)
}

private func loadGens(_ path: String) -> [Generation] {
  let dir = hdir(path) + "/gens"
  return ((try? names(dir)) ?? []).compactMap {
    try? read(dir + "/" + $0 + "/gen.json") as Generation
  }
  .sorted { $0.seq > $1.seq }
}

// MARK: snapshots

private func snapshotLocked(_ m: HistoryMeta, force: Bool, prune: Bool = true) throws -> Generation?
{
  let h = hdir(m.path)
  let store = physical(root)
  var s = stat()
  guard physical(m.path) == m.path, !inside(store, m.path), !inside(m.path, store),
    lstat(m.path, &s) == 0, isDir(s)
  else { throw Failure("protected directory missing: \(m.path)") }
  try mkdirs(h + "/tmp")
  try mkdirs(h + "/gens")
  for stale in (try? names(h + "/tmp")) ?? [] { forceRemove(h + "/tmp/" + stale) }
  let gens = loadGens(m.path)
  let fp = try fingerprint(m.path, skip: store)
  if !force, gens.first?.fingerprint == fp { return nil }
  let id = UUID().uuidString
  let tmp = h + "/tmp/" + id
  defer { forceRemove(tmp) }
  try mkdirs(tmp)
  try cloneOne(m.path, tmp + "/data")
  let g = Generation(
    id: id, path: m.path, time: Date().timeIntervalSince1970, seq: (gens.first?.seq ?? 0) + 1,
    fingerprint: fp)
  try save(g, tmp + "/gen.json")
  guard rename(tmp, h + "/gens/" + id) == 0 else {
    throw Failure("cannot publish generation: \(errText())")
  }
  if prune { pruneLocked(m.path) }
  return g
}

private func pruneLocked(_ path: String) {
  let h = hdir(path)
  for g in loadGens(path).dropFirst(keepGenerations) {
    let doomed = h + "/tmp/" + g.id + ".old"
    if rename(h + "/gens/" + g.id, doomed) == 0 {
      forceRemove(doomed)
    } else {
      warn("cannot prune \(g.id)")
    }
  }
}

@discardableResult
private func checkpoint(_ path: String) throws -> Generation? {
  let p = physical(path)
  guard
    let m = allMeta().filter({ $0.active && inside(p, $0.path) }).max(by: {
      $0.path.count < $1.path.count
    })
  else { throw Failure("not a protected directory: \(path)") }
  return try withFlock(lockPath(m.path)) { try snapshotLocked(m, force: false) }
}

/// Called by the daemon (and the CLI) for a dirty directory. Accepts a protected
/// directory or any path inside one.
func checkpointHistory(_ path: String) throws { try checkpoint(path) }

// MARK: recovery

private func resolveDestination(_ target: String, within base: String) throws -> (
  full: String, base: String, missing: [String]
) {
  let comps = target.split(separator: "/").map(String.init).filter { $0 != "." }
  guard target.hasPrefix("/"), !comps.isEmpty else {
    throw Failure("recover path must be absolute")
  }
  guard !comps.contains("..") else { throw Failure("recover path must not contain ..") }
  var cur = ""
  var i = 0
  while i < comps.count - 1 {
    let next = cur + "/" + comps[i]
    var s = stat()
    if lstat(next, &s) != 0 { break }
    let real = physical(next)
    var rs = stat()
    guard stat(real, &rs) == 0, isDir(rs) else { throw Failure("not a directory: \(next)") }
    cur = real
    i += 1
  }
  let rest = Array(comps[i...])
  let full = cur + "/" + rest.joined(separator: "/")
  guard inside(full, base) else {
    throw Failure("\(target) resolves outside protected directory \(base)")
  }
  return (full, cur, Array(rest.dropLast()))
}

private func generationSource(_ data: String, _ rel: String) throws -> String {
  var cur = data
  let comps = rel.split(separator: "/").map(String.init)
  for (i, c) in comps.enumerated() {
    cur += "/" + c
    var s = stat()
    guard lstat(cur, &s) == 0 else { throw Failure("\(rel) does not exist in this generation") }
    if i < comps.count - 1 && !isDir(s) {
      throw Failure("\(rel) does not exist in this generation")
    }
  }
  return cur
}

private func recover(_ idArg: String, _ target: String, force: Bool) throws {
  guard let id = UUID(uuidString: idArg)?.uuidString else {
    throw Failure("invalid generation UUID")
  }
  guard
    let m = allMeta().first(where: { exists(hdir($0.path) + "/gens/" + id + "/gen.json") })
  else { throw Failure("unknown generation \(id)") }
  let (dest, base, missing) = try resolveDestination(target, within: m.path)
  let rel = dest == m.path ? "" : String(dest.dropFirst(m.path.count + 1))
  try withFlock(lockPath(m.path)) {
    let source = try generationSource(hdir(m.path) + "/gens/" + id + "/data", rel)
    var ds = stat()
    let present = lstat(dest, &ds) == 0
    if present && !force { throw Failure("\(dest) exists; use --force to replace it") }
    var made = base
    for c in missing {
      made += "/" + c
      if mkdir(made, 0o700) != 0 { throw Failure("mkdir \(made): \(errText())") }
    }
    if present {
      // Keep the state being replaced recoverable. Pruning waits until after the
      // clone below so the source generation cannot be evicted mid-recovery.
      _ = try snapshotLocked(m, force: true, prune: false)
    }
    let tmp = parent(dest) + "/.agentundo-recover-" + UUID().uuidString
    defer { forceRemove(tmp) }
    try cloneOne(source, tmp)
    if present {
      guard renamex_np(tmp, dest, renameSwap) == 0 else {
        throw Failure("cannot replace \(dest): \(errText())")
      }
    } else {
      guard renamex_np(tmp, dest, renameExcl) == 0 else {
        throw Failure("cannot place \(dest): \(errText())")
      }
    }
    pruneLocked(m.path)
    print("recovered \(rel.isEmpty ? m.path : rel) from \(id) to \(dest)")
  }
}

// MARK: commands

private func protect(_ arg: String) throws {
  let path = resolveDir(arg)
  var s = stat()
  guard lstat(path, &s) == 0, isDir(s) else { throw Failure("not a directory: \(arg)") }
  guard path != "/" else { throw Failure("refusing to protect /") }
  let store = physical(root)
  guard !inside(path, store), !inside(store, path) else {
    throw Failure("choose a folder separate from the agentundo store")
  }
  try withFlock(historyRoot + "/.registry.lock") {
    for other in allMeta() where other.active && other.path != path {
      if inside(path, other.path) || inside(other.path, path) {
        throw Failure("overlaps protected directory \(other.path)")
      }
    }
    try withFlock(lockPath(path)) {
      var m = HistoryMeta(path: path, active: true, created: Date().timeIntervalSince1970)
      if let old = loadMeta(hid(path)) {
        m = HistoryMeta(path: path, active: true, created: old.created)
      }
      let g = try snapshotLocked(m, force: loadGens(path).isEmpty)
      try mkdirs(hdir(path))
      try save(m, hdir(path) + "/meta.json")
      print("protected \(path)" + (g.map { " baseline \($0.id)" } ?? " unchanged"))
    }
  }
}

private func unprotect(_ arg: String) throws {
  let path = resolveDir(arg)
  try withFlock(historyRoot + "/.registry.lock") {
    try withFlock(lockPath(path)) {
      guard var m = loadMeta(hid(path)), m.active else { throw Failure("not protected: \(path)") }
      m.active = false
      try save(m, hdir(path) + "/meta.json")
      print("unprotected \(path); existing history kept and still recoverable")
    }
  }
}

private func listHistory(_ filter: String?) {
  let want = filter.map(resolveDir)
  let fmt = ISO8601DateFormatter()
  var rows = [(Generation, Bool)]()
  for m in allMeta() where want == nil || inside(want!, m.path) || inside(m.path, want!) {
    rows += loadGens(m.path).map { ($0, m.active) }
  }
  for (g, active) in rows.sorted(by: { $0.0.time > $1.0.time }) {
    print(
      "\(g.id)  \(fmt.string(from: Date(timeIntervalSince1970: g.time)))  \(g.path)\(active ? "" : "  (unprotected)")"
    )
  }
}

private func status() throws {
  let metas = allMeta()
  print("store \(historyRoot)")
  if metas.isEmpty { print("no protected directories") }
  let fmt = ISO8601DateFormatter()
  for m in metas {
    let gens = loadGens(m.path)
    let state: String
    if !m.active {
      state = "unprotected"
    } else if !exists(m.path) {
      state = "missing"
    } else {
      let fp = try? fingerprint(m.path, skip: physical(root))
      state = fp == nil ? "unreadable" : (fp == gens.first?.fingerprint ? "clean" : "dirty")
    }
    let latest =
      gens.first.map { fmt.string(from: Date(timeIntervalSince1970: $0.time)) } ?? "never"
    print("\(m.path)  \(state)  generations \(gens.count)/\(keepGenerations)  latest \(latest)")
  }
}

func historyCommand(_ args: [String]) throws {
  var args = args
  let usage =
    "agentundo protect <dir> | unprotect <dir> | history [dir] | checkpoint | recover <UUID> <absolute-path> [--force] | status"
  guard !args.isEmpty else { throw Failure(usage) }
  let cmd = args.removeFirst()
  let force = args.contains("--force")
  if cmd == "recover" { args.removeAll { $0 == "--force" } }
  switch cmd {
  case "protect":
    guard args.count == 1 else { throw Failure(usage) }
    try protect(args[0])
  case "unprotect":
    guard args.count == 1 else { throw Failure(usage) }
    try unprotect(args[0])
  case "history":
    guard args.count <= 1 else { throw Failure(usage) }
    listHistory(args.first)
  case "checkpoint":
    guard args.isEmpty else { throw Failure(usage) }
    var failed = [String]()
    for p in try protectedPaths() {
      do {
        let g = try checkpoint(p)
        print("\(p)  " + (g.map { "checkpoint \($0.id)" } ?? "unchanged"))
      } catch {
        warn("\(p): \(error)")
        failed.append(p)
      }
    }
    if !failed.isEmpty {
      throw Failure(
        "checkpoint failed for \(failed.count) director\(failed.count == 1 ? "y" : "ies")")
    }
  case "recover":
    guard args.count == 2 else { throw Failure(usage) }
    try recover(args[0], args[1], force: force)
  case "status":
    guard args.isEmpty else { throw Failure(usage) }
    try status()
  default: throw Failure(usage)
  }
}
