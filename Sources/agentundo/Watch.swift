import CoreServices
import Foundation

private var session: Session!
private var logFile: FileHandle!
func ignored(_ path: String, _ s: Session) -> Bool {
  inside(path, root) || inside(path, s.repo)
    || path.split(separator: "/").contains { ["Caches", ".cache", "node_modules"].contains($0) }
}
func watch(_ s: Session, owner: Int32?) throws {
  _ = setsid()
  session = s
  let file = s.dir + "/events.jsonl"
  fm.createFile(atPath: file, contents: nil)
  logFile = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
  let callback: FSEventStreamCallback = { _, _, count, paths, flags, _ in
    let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
    for i in 0..<count {
      let path = String(cString: names[i])
      let f = Int(flags[i])
      var kinds = [String]()
      if f & kFSEventStreamEventFlagMustScanSubDirs != 0 { kinds.append("GAP") }
      if !ignored(path, session) && inside(path, home) {
        if f & kFSEventStreamEventFlagItemRemoved != 0 { kinds.append("removed") }
        if f & kFSEventStreamEventFlagItemRenamed != 0 { kinds.append("renamed") }
        if f & kFSEventStreamEventFlagItemModified != 0 { kinds.append("modified") }
        if f & kFSEventStreamEventFlagItemCreated != 0 { kinds.append("created") }
      }
      if kinds.isEmpty { continue }
      do {
        var data = try JSONEncoder().encode(
          Event(path: path, kind: kinds.joined(separator: ","), time: Date().timeIntervalSince1970))
        data.append(10)
        try logFile.write(contentsOf: data)
      } catch { warn("event write failed: \(error)") }
    }
  }
  guard
    let stream = FSEventStreamCreate(
      nil, callback, nil, [home] as CFArray,
      FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1,
      UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer))
  else { throw Failure("cannot create FSEvents stream") }
  let queue = DispatchQueue(label: "agentundo.events")
  FSEventStreamSetDispatchQueue(stream, queue)
  guard FSEventStreamStart(stream) else { throw Failure("cannot start FSEvents") }
  try save(getpid(), s.dir + "/ready")
  while exists(s.dir) && !exists(s.dir + "/stop") {
    if let pid = owner, kill(pid, 0) != 0 && errno == ESRCH { break }
    usleep(100000)
  }
  usleep(250000)
  FSEventStreamFlushSync(stream)
  FSEventStreamStop(stream)
  FSEventStreamInvalidate(stream)
  FSEventStreamRelease(stream)
  queue.sync {}
  try logFile.close()
  try save(Date().timeIntervalSince1970, s.dir + "/done")
}
