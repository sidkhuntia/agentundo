import Darwin
import Foundation

func snapshot() -> String? {
  do {
    let out = try run(["/usr/bin/tmutil", "localsnapshot"], capture: true)
    guard let date = out.split(whereSeparator: { $0.isWhitespace }).last else { throw Failure(out) }
    guard date.range(of: #"^\d{4}-\d{2}-\d{2}-\d{6}$"#, options: .regularExpression) != nil else {
      throw Failure(out)
    }
    let name = "com.apple.TimeMachine.\(date).local"
    let list = try run(
      ["/usr/bin/tmutil", "listlocalsnapshots", "/System/Volumes/Data"], capture: true)
    guard list.split(separator: "\n").contains(Substring(name)) else {
      throw Failure("Data snapshot not found")
    }
    return name
  } catch {
    warn("no snapshot (check admin permissions and APFS): \(error). Trash only.")
    return nil
  }
}

final class Mount {
  var point: String?
  func source(_ s: Session, _ path: String) throws -> String {
    guard let name = s.snapshot, inside(path, home), home.hasPrefix("/Users/") else {
      throw Failure("no Data snapshot coverage")
    }
    if point == nil {
      let d = s.dir + "/mount-" + UUID().uuidString
      try mkdirs(d)
      warn("mounting \(name) read-only with sudo. The snapshot may have expired.")
      do {
        try run([
          "/usr/bin/sudo", "/sbin/mount_apfs", "-o", "rdonly,nobrowse", "-s", name,
          "/System/Volumes/Data", d,
        ])
        point = d
      } catch {
        _ = rmdir(d)
        throw error
      }
    }
    return point! + path
  }
  func close() {
    if let d = point {
      do {
        try run(["/usr/bin/sudo", "/sbin/umount", d])
        _ = rmdir(d)
      } catch { warn("unmount failed at \(d): \(error)") }
    }
  }
}

func entries(_ s: Session) throws -> [Entry] {
  let dir = s.dir + "/manifest"
  return try fm.contentsOfDirectory(atPath: dir).filter { $0.hasSuffix(".json") }.map {
    file -> Entry in
    let e: Entry = try read(dir + "/" + file)
    guard UUID(uuidString: e.key) != nil, file == e.key + ".json" else {
      throw Failure("invalid manifest")
    }
    return e
  }.filter { exists(s.dir + "/trash/" + $0.key) }.sorted { $0.time < $1.time }
}
func changes(_ s: Session, _ entries: [Entry]) throws -> [String: Set<String>] {
  var result = [String: Set<String>]()
  for e in entries where !inside(e.path, s.repo) { result[e.path, default: []].insert("trash") }
  let data = try Data(contentsOf: URL(fileURLWithPath: s.dir + "/events.jsonl"))
  for line in data.split(separator: 10) {
    guard let e = try? JSONDecoder().decode(Event.self, from: line) else {
      warn("incomplete event")
      continue
    }
    for kind in e.kind.split(separator: ",") {
      if kind == "GAP" {
        warn("FSEvents gap near \(e.path)")
        continue
      }
      result[e.path, default: []].insert(String(kind))
    }
  }
  return result
}
func diff(_ s: Session) throws {
  let items = try changes(s, entries(s))
  let groups = Dictionary(grouping: items.keys, by: parent)
  for dir in groups.keys.sorted() {
    print(dir)
    for path in groups[dir]!.sorted() {
      print(
        "  \(items[path]!.sorted().joined(separator: ","))  \((path as NSString).lastPathComponent.debugDescription)"
      )
    }
  }
}

// Walk components individually so a replaced symlink cannot redirect a restore.
func checkParents(_ path: String, create: Bool) throws {
  var current = ""
  for part in path.split(separator: "/").dropLast() {
    current += "/" + part
    var st = stat()
    if lstat(current, &st) != 0 {
      guard errno == ENOENT, create, mkdir(current, 0o700) == 0 else {
        throw Failure("missing or inaccessible parent \(current)")
      }
    } else if st.st_mode & S_IFMT != S_IFDIR {
      throw Failure("unsafe parent \(current)")
    }
  }
}
func restore(_ s: Session, _ target: String, force: Bool, snapshot: Bool) throws {
  let trash = try entries(s)
  let mount = Mount()
  defer { mount.close() }
  var paths: [String]
  if target == "--all" {
    if force {
      throw Failure("use --force with an explicit path to avoid reverting unrelated app activity")
    }
    let items = try changes(s, trash)
    paths = items.keys.filter {
      !items[$0]!.isDisjoint(with: ["trash", "modified", "renamed", "removed"])
    }.sorted()
  } else {
    let p = target.hasPrefix("/") ? target : cwd + "/" + target
    var parts = [Substring]()
    for part in p.split(separator: "/") where part != "." {
      if part == ".." { _ = parts.popLast() } else { parts.append(part) }
    }
    if let first = parts.first, ["tmp", "var", "etc"].contains(first) {
      parts.insert("private", at: 0)
    }
    paths = ["/" + parts.joined(separator: "/")]
  }
  var failures = 0
  var mountFailed = false
  for path in paths {
    do {
      guard path.hasPrefix("/"), !path.utf8.contains(0),
        !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
        !inside(root, path), !inside(path, root), !inside(cwd, path)
      else { throw Failure("protected path") }
      if exists(path) && !force {
        warn("skipped existing \(path)")
        continue
      }
      var source: String?
      for e in trash where inside(path, e.path) {
        let candidate = s.dir + "/trash/" + e.key + path.dropFirst(e.path.count)
        if (try? checkParents(candidate, create: false)) != nil && exists(candidate) {
          source = candidate
          break
        }
      }
      if source == nil {
        guard snapshot else { throw Failure("not found in Trash; use --snapshot to attempt snapshot recovery with sudo") }
        guard !mountFailed else { throw Failure("snapshot unavailable") }
        do { source = try mount.source(s, path) } catch {
          mountFailed = true
          throw error
        }
      }
      let src = source!
      try checkParents(src, create: false)
      guard exists(src) else { throw Failure("missing from snapshot") }
      try checkParents(path, create: true)
      let tmp = parent(path) + "/.agentundo-" + UUID().uuidString
      try fm.copyItem(atPath: src, toPath: tmp)
      if renamex_np(tmp, path, UInt32(RENAME_EXCL)) != 0 {
        if errno == EEXIST && force {
          guard renamex_np(tmp, path, UInt32(RENAME_SWAP)) == 0 else {
            throw Failure("swap failed, staged at \(tmp)")
          }
          warn("previous version retained at \(tmp)")
        } else {
          try? fm.removeItem(atPath: tmp)
          throw Failure("could not publish without replacing destination")
        }
      }
      print("restored \(path)")
    } catch {
      failures += 1
      warn("\(path): \(error)")
    }
  }
  if failures > 0 { throw Failure("\(failures) restore failures") }
}
