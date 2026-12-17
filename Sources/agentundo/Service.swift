import CoreServices
import Darwin
import Foundation

// User LaunchAgent that keeps history checkpoints fresh. `enable` installs and
// bootstraps the agent, `_serve` is the foreground daemon launchd runs.
private let serviceLabel = "in.sidkhuntia.agentundo"
private let serviceDir = root + "/service"
private let plistPath = home + "/Library/LaunchAgents/" + serviceLabel + ".plist"
private let statePath = serviceDir + "/state.json"
private let logPath = serviceDir + "/daemon.log"
// Test hook: write/remove the plist without touching launchd.
private let skipLaunchctl = env["AGENTUNDO_SERVICE_NO_LAUNCHCTL"] == "1"

private let quietSeconds = 2.0  // coalesce window after the last event in a dir
private let maxWaitSeconds = 15.0  // checkpoint a constantly-written dir at least this often
private let maxAttempts = 5  // bounded retries per dirty dir
private let pollSeconds = 5.0  // protected-path registration poll

private struct ServiceState: Codable {
  var eventId: UInt64 = 0
  var paths: [String] = []
  var pending: [String] = []
  var lastCheckpoint: Double? = nil
  var lastError: String? = nil
}

private func domain() -> String { "gui/\(getuid())" }

@discardableResult private func launchctl(_ args: [String]) -> Int32 {
  let p = process(["/bin/launchctl"] + args)
  p.standardOutput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  do { try p.run() } catch { return -1 }
  p.waitUntilExit()
  return p.terminationStatus
}

private func isDirectory(_ p: String) -> Bool {
  var s = stat()
  return stat(p, &s) == 0 && (s.st_mode & S_IFMT) == S_IFDIR
}

// Physical path even when the leaf (or several components) do not exist yet.
private func resolve(_ path: String) -> String {
  var tail = [String]()
  var cursor = (path as NSString).standardizingPath
  while !exists(cursor) && cursor != "/" {
    tail.insert((cursor as NSString).lastPathComponent, at: 0)
    cursor = parent(cursor)
  }
  return ([physical(cursor)] + tail).reduce("") {
    $0.isEmpty ? $1 : ($0 == "/" ? "/" + $1 : $0 + "/" + $1)
  }
}

private func protectedTargets() throws -> [String] {
  let all = try protectedPaths().map(resolve).filter { !inside($0, root) && !inside(root, $0) }
  return Array(Set(all)).sorted()
}

// FSEvents watches directories: use the target itself if it is one, else the
// nearest existing ancestor directory. Drop roots nested in other roots.
private func watchRoots(_ targets: [String]) -> [String] {
  var roots = Set<String>()
  for t in targets {
    var cursor = t
    while !isDirectory(cursor) && cursor != "/" { cursor = parent(cursor) }
    roots.insert(cursor)
  }
  return roots.filter { r in !roots.contains { $0 != r && inside(r, $0) } }.sorted()
}

private final class Daemon {
  struct Dirty {
    var first: Date
    var last: Date
    var attempts = 0
    var next = Date.distantPast
  }
  let queue = DispatchQueue(label: "agentundo.service")
  var state = (try? read(statePath) as ServiceState) ?? ServiceState()
  var targets: [String] = []
  var stream: FSEventStreamRef?
  var dirty: [String: Dirty] = [:]
  var stateChanged = true
  var lastSave = Date.distantPast
  var lastPoll = Date()
  var reportedRegistryError = false
  var timer: DispatchSourceTimer?

  func start() {
    let now = Date()
    for p in state.pending {
      dirty[p] = Dirty(first: now, last: now.addingTimeInterval(-quietSeconds))
    }
    // Unknown or impossible resume point (first run, journal reset): full sweep.
    let fresh = state.eventId == 0 || state.eventId > FSEventsGetCurrentEventId()
    if fresh { state.eventId = 0 }
    reload(force: true, sweep: fresh)
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now() + 0.5, repeating: 0.5)
    t.setEventHandler { [self] in tick() }
    t.resume()
    timer = t
  }

  func mark(_ path: String, _ now: Date = Date()) {
    if var d = dirty[path] {
      d.last = now
      dirty[path] = d
    } else {
      dirty[path] = Dirty(first: now, last: now)
    }
    stateChanged = true
  }
  func markAll() { for t in targets { mark(t) } }

  // Re-read the registration, restart the stream when it changed.
  func reload(force: Bool = false, sweep: Bool = false) {
    let new: [String]
    do {
      new = try protectedTargets()
      reportedRegistryError = false
    } catch {
      if !reportedRegistryError { warn("cannot read protected paths: \(error)") }
      reportedRegistryError = true
      new = targets
    }
    let old = Set(targets.isEmpty && stream == nil ? state.paths : targets)
    let changed = new != targets
    if !changed && !force && stream != nil { return }
    for p in new where sweep || !old.contains(p) { mark(p) }
    for p in old.subtracting(new) { dirty.removeValue(forKey: p) }
    targets = new
    state.paths = new
    stateChanged = true
    restartStream()
  }

  func restartStream() {
    if let s = stream {
      FSEventStreamStop(s)
      FSEventStreamInvalidate(s)
      FSEventStreamRelease(s)
      stream = nil
    }
    let roots = watchRoots(targets)
    if roots.isEmpty { return }
    var ctx = FSEventStreamContext(
      version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil,
      copyDescription: nil)
    let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
      let d = Unmanaged<Daemon>.fromOpaque(info!).takeUnretainedValue()
      let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
      for i in 0..<count { d.handle(String(cString: names[i]), Int(flags[i]), UInt64(ids[i])) }
    }
    let since =
      state.eventId == 0 ? FSEventStreamEventId(kFSEventStreamEventIdSinceNow) : state.eventId
    // IgnoreSelf drops events from our own process so history writes cannot loop back.
    let options = UInt32(
      kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
        | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagIgnoreSelf)
    guard
      let s = FSEventStreamCreate(nil, callback, &ctx, roots as CFArray, since, 0.5, options)
    else {
      warn("cannot create FSEvents stream")
      markAll()
      return
    }
    FSEventStreamSetDispatchQueue(s, queue)
    if !FSEventStreamStart(s) {
      warn("cannot start FSEvents stream")
      FSEventStreamInvalidate(s)
      FSEventStreamRelease(s)
      markAll()
      return
    }
    stream = s
  }

  func handle(_ path: String, _ f: Int, _ id: UInt64) {
    if f & kFSEventStreamEventFlagEventIdsWrapped != 0 {
      state.eventId = 0
    } else if id > state.eventId {
      state.eventId = id
    }
    stateChanged = true
    let lost =
      kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
      | kFSEventStreamEventFlagKernelDropped
    let reset =
      kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount
      | kFSEventStreamEventFlagUnmount | kFSEventStreamEventFlagEventIdsWrapped
    if f & kFSEventStreamEventFlagHistoryDone != 0 { return }
    if f & reset != 0 {
      // A watched root moved or a volume changed: re-resolve everything.
      markAll()
      queue.async { [self] in reload(force: true) }
      return
    }
    if f & lost != 0 {
      // Events were coalesced or dropped: rescan whatever the path covers.
      for t in targets where inside(path, t) || inside(t, path) { mark(t) }
      return
    }
    if inside(path, root) || (path as NSString).lastPathComponent == ".DS_Store" { return }
    for t in targets where inside(path, t) { mark(t) }
  }

  func tick() {
    let now = Date()
    if now.timeIntervalSince(lastPoll) >= pollSeconds {
      lastPoll = now
      reload()
    }
    for (p, d) in dirty {
      let quiet = now.timeIntervalSince(d.last) >= quietSeconds
      let overdue = now.timeIntervalSince(d.first) >= maxWaitSeconds
      guard quiet || overdue, now >= d.next else { continue }
      checkpoint(p, d)
    }
    if stateChanged && now.timeIntervalSince(lastSave) >= 1 { persist() }
  }

  func checkpoint(_ p: String, _ d: Dirty) {
    // Leave the entry in place while running; events seen meanwhile re-mark it afterwards.
    do {
      try checkpointHistory(p)
      let now = Date()
      dirty.removeValue(forKey: p)
      state.lastCheckpoint = now.timeIntervalSince1970
      state.lastError = nil
    } catch {
      var d = d
      d.attempts += 1
      state.lastError = "\(p): \(error)"
      if d.attempts >= maxAttempts {
        warn("giving up on \(p) after \(d.attempts) attempts: \(error)")
        dirty.removeValue(forKey: p)  // the next change event re-queues it
      } else {
        d.next = Date().addingTimeInterval(min(pow(2, Double(d.attempts)) * 2, 60))
        warn("checkpoint \(p) failed (attempt \(d.attempts)): \(error)")
        dirty[p] = d
      }
    }
    stateChanged = true
  }

  func persist() {
    state.pending = dirty.keys.sorted()
    stateChanged = false
    lastSave = Date()
    do { try save(state, statePath) } catch { warn("cannot save state: \(error)") }
  }

  func shutdown() {
    timer?.cancel()
    if let s = stream {
      FSEventStreamStop(s)
      FSEventStreamInvalidate(s)
      FSEventStreamRelease(s)
    }
    persist()
  }
}

private var daemon: Daemon?
private var signalSources: [DispatchSourceSignal] = []
private var lockFD: Int32 = -1

private func serve() throws {
  _ = umask(0o077)
  try mkdirs(serviceDir)
  lockFD = open(serviceDir + "/lock", O_CREAT | O_RDWR, 0o600)
  guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
    warn("another agentundo service is already running")
    return  // exit 0, launchd will not restart
  }
  let d = Daemon()
  daemon = d
  for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: d.queue)
    s.setEventHandler {
      d.shutdown()
      exit(0)
    }
    s.resume()
    signalSources.append(s)
  }
  for sig in [SIGUSR1, SIGHUP] {  // registration changed, reload now
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: d.queue)
    s.setEventHandler { d.reload(force: true) }
    s.resume()
    signalSources.append(s)
  }
  d.queue.async { d.start() }
  warn("service started, pid \(getpid())")
  dispatchMain()
}

private func enable() throws {
  guard exists(binary) else { throw Failure("binary not found: \(binary)") }
  try mkdirs(serviceDir)
  try mkdirs(parent(plistPath))
  let plist: [String: Any] = [
    "Label": serviceLabel,
    "ProgramArguments": [binary, "_serve"],
    "RunAtLoad": true,
    "KeepAlive": ["SuccessfulExit": false],
    "ThrottleInterval": 10,
    "ProcessType": "Background",
    "LowPriorityIO": true,
    "EnvironmentVariables": ["HOME": home],
    "StandardOutPath": logPath,
    "StandardErrorPath": logPath,
  ]
  let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
  try data.write(to: URL(fileURLWithPath: plistPath), options: .atomic)
  if skipLaunchctl {
    print("wrote \(plistPath) (launchctl skipped)")
    return
  }
  launchctl(["bootout", domain() + "/" + serviceLabel])  // reload if already loaded
  launchctl(["enable", domain() + "/" + serviceLabel])
  guard launchctl(["bootstrap", domain(), plistPath]) == 0 else {
    throw Failure("launchctl bootstrap failed for \(plistPath)")
  }
  launchctl(["kickstart", domain() + "/" + serviceLabel])
  print("enabled \(serviceLabel)")
}

private func disable() throws {
  if !skipLaunchctl {
    let job = domain() + "/" + serviceLabel
    if launchctl(["bootout", job]) != 0 && launchctl(["print", job]) == 0 {
      throw Failure("could not stop " + job)
    }
  }
  if exists(plistPath) { try fm.removeItem(atPath: plistPath) }
  print("disabled \(serviceLabel)")
}

private func status() throws {
  print("label: \(serviceLabel)")
  print("plist: \(exists(plistPath) ? plistPath : "not installed")")
  if !skipLaunchctl {
    let out =
      launchctl(["print", domain() + "/" + serviceLabel]) != 0
      ? ""
      : (try? run(["/bin/launchctl", "print", domain() + "/" + serviceLabel], capture: true)) ?? ""
    if out.isEmpty {
      print("launchd: not loaded")
    } else {
      let field = { (key: String) -> String? in
        out.split(separator: "\n").lazy.map { $0.trimmingCharacters(in: .whitespaces) }
          .first { $0.hasPrefix(key + " = ") }.map { String($0.dropFirst(key.count + 3)) }
      }
      print("launchd: loaded, state \(field("state") ?? "unknown"), pid \(field("pid") ?? "none")")
    }
  }
  if let s = try? read(statePath) as ServiceState {
    print("watching: \(s.paths.count) paths, pending: \(s.pending.count)")
    if let t = s.lastCheckpoint {
      print("last checkpoint: \(Date(timeIntervalSince1970: t))")
    }
    if let e = s.lastError { print("last error: \(e)") }
  } else {
    print("no daemon state yet")
  }
  do { print("registered: \(try protectedPaths().count) protected paths") } catch {
    print("registered: unavailable (\(error))")
  }
}

func serviceCommand(_ cmd: String) throws {
  switch cmd {
  case "enable": try enable()
  case "disable": try disable()
  case "status": try status()
  case "_serve": try serve()
  default: throw Failure("service enable | disable | status")
  }
}
