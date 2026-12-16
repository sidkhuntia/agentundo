import Darwin
import Foundation

func absolute(_ raw: String) throws -> String {
  guard !raw.isEmpty, !raw.utf8.contains(0) else { throw Failure("empty or invalid path") }
  let full = raw.hasPrefix("/") ? raw : cwd + "/" + raw
  let name = (full as NSString).lastPathComponent
  guard ![".", "..", "/", ""].contains(name) else { throw Failure("refusing \(raw)") }
  guard let ptr = realpath(parent(full), nil) else {
    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }
  defer { free(ptr) }
  let dir = String(cString: ptr)
  return (dir == "/" ? "" : dir) + "/" + name
}

func shim(_ name: String, _ args: [String]) throws -> Int32 {
  guard let id = env["AGENTUNDO_SESSION"] else { throw Failure("no active session") }
  let s = try Session.load(id)
  var recursive = false
  var force = false
  var options = true
  var paths = [String]()
  for arg in args {
    if options && arg == "--" {
      options = false
      continue
    }
    if options && arg.hasPrefix("-") && arg != "-" {
      for flag in arg.dropFirst() {
        guard name == "rm", "rfR".contains(flag) else { throw Failure("unsupported option \(arg)") }
        if flag == "f" { force = true } else { recursive = true }
      }
    } else {
      options = false
      paths.append(arg)
    }
  }
  guard !paths.isEmpty || force, name != "unlink" || paths.count == 1 else {
    throw Failure("invalid operands")
  }
  var status: Int32 = 0
  for raw in paths {
    do {
      let path = try absolute(raw)
      guard !inside(root, path), !inside(path, root), !inside(cwd, path) else {
        throw Failure("protected path")
      }
      var st = stat()
      guard lstat(path, &st) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
      let directory = st.st_mode & S_IFMT == S_IFDIR
      if name == "rmdir" {
        guard directory, try fm.contentsOfDirectory(atPath: path).isEmpty else {
          throw Failure("expected empty directory")
        }
      } else if directory && !recursive {
        throw Failure("is a directory")
      }
      if raw.hasSuffix("/") && !directory { throw Failure("expected directory") }
      let entry = Entry(path: path, key: UUID().uuidString, time: Date().timeIntervalSince1970)
      let record = s.dir + "/manifest/" + entry.key + ".json"
      try save(entry, record)
      if renamex_np(path, s.dir + "/trash/" + entry.key, UInt32(RENAME_EXCL)) != 0 {
        let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        try? fm.removeItem(atPath: record)
        throw error
      }
    } catch let e as POSIXError where force && e.code == .ENOENT { continue } catch {
      warn("\(name) \(raw): \(error)")
      status = 1
    }
  }
  return status
}
