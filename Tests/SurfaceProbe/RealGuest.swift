// A real-guest consumer for SurfaceProbe.
//
// The self-test consumer (`consume`) talks to the synthetic Producer in this
// process: it takes the one offer it asked for, exits on any other event, and
// checks pixels against Pattern. None of that holds for a running engine. This
// mode attaches to a live session instead. It finds the engine's runtime and
// support folders (from a single engine with a control socket or --runtime),
// subscribes to one display, follows pool offers and their replacements,
// tolerates layout, ring-frame and frames-off events, survives a dropped
// stream, and verifies each frame without a pattern: the GPU decode returns the
// frame's own sequence, sequences stay in order within a pool, and a checksum
// over sampled rows shows the picture is real and changing. It prints counts.

import EngineClient
import FileLocks
import Foundation
import FrameDisplay
import FrameMemory
import Metal
import QuartzCore

private struct RealOptions {
  var display = 0
  var seconds = 20.0
  var frames = Int.max
  var runtime: String?
  var support: String?
}

private func parseReal(_ a: [String]) -> RealOptions {
  var o = RealOptions()
  var args = a[...]
  while let key = args.popFirst() {
    guard let value = args.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
      sessionError("Missing value after \(key).")
    }
    switch key {
    case "--display":
      guard let index = Int(value), (0..<16).contains(index) else {
        sessionError("Expected an engine display between 0 and 15.")
      }
      o.display = index
    case "--seconds":
      guard let seconds = Double(value), seconds >= 0, seconds < Double(Int64.max) else {
        sessionError("Expected a duration in seconds.")
      }
      o.seconds = seconds
    case "--frames":
      guard let frames = Int(value), frames >= 0 else { sessionError("Expected a frame count.") }
      o.frames = frames
    case "--runtime" where o.runtime == nil:
      o.runtime = value
    case "--support" where o.support == nil:
      o.support = value
    default:
      sessionError("Unknown or repeated option \(key).")
    }
  }
  return o
}

// MARK: finding a running session

/// The argv of one process, from KERN_PROCARGS2, or nil if it cannot be read.
private func processArguments(_ pid: pid_t) -> [String]? {
  var mib = [CTL_KERN, KERN_PROCARGS2, pid]
  var size = 0
  if sysctl(&mib, 3, nil, &size, nil, 0) != 0 || size < 4 { return nil }
  var buffer = [UInt8](repeating: 0, count: size)
  if sysctl(&mib, 3, &buffer, &size, nil, 0) != 0 { return nil }
  let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
  var i = 4
  while i < size, buffer[i] != 0 { i += 1 }  // the executable path
  while i < size, buffer[i] == 0 { i += 1 }  // padding before argv[0]
  var args = [String]()
  var start = i
  while i < size, args.count < argc {
    if buffer[i] == 0 {
      args.append(String(decoding: buffer[start..<i], as: UTF8.self))
      i += 1
      start = i
    } else {
      i += 1
    }
  }
  return args
}

/// Every process's argv, for the current user.
private func allProcessArguments() -> [(pid_t, [String])] {
  var mib = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
  var size = 0
  if sysctl(&mib, 4, nil, &size, nil, 0) != 0 { return [] }
  let capacity = size / MemoryLayout<kinfo_proc>.stride + 16
  var procs = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
  size = capacity * MemoryLayout<kinfo_proc>.stride
  if sysctl(&mib, 4, &procs, &size, nil, 0) != 0 { return [] }
  let found = size / MemoryLayout<kinfo_proc>.stride
  return procs.prefix(found).compactMap { entry in
    let pid = entry.kp_proc.p_pid
    return processArguments(pid).map { (pid, $0) }
  }
}

private func sessionError(_ message: String) -> Never {
  let help = """
    SurfaceProbe: \(message)
    The app's release engine has no control.sock. Run avo-vmm-dev directly.
    For a disposable release test, start a separate engine with
    python3 -B Tests/Acceptance/engine_starter.py -- avo-vmm cuttlefish IMAGES \\
      --instance INSTANCE --runtime RUNTIME --avb-key KEY
    Pass --runtime RUNTIME [--support DIR] to real-guest. Match --support to the engine's --support-dir.

    """
  FileHandle.standardError.write(Data(help.utf8))
  exit(2)
}

private func hasControlSocket(_ runtime: String) -> Bool {
  var info = stat()
  let folder = URL(fileURLWithPath: runtime, isDirectory: true).path
  return lstat(folder, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    && info.st_uid == getuid() && info.st_mode & 0o077 == 0
    && lstat("\(runtime)/control.sock", &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
    && info.st_uid == getuid()
}

// The starter passes each connection to its child. Depending on when the
// engine takes it, either process can be the first peer we see.
private func serves(_ producer: audit_token_t, via peer: audit_token_t) -> Bool {
  if peer.matches(producer, process: producer.process) { return true }
  guard EnginePeer.parent(of: producer.process) == peer.process,
    let args = processArguments(peer.process)
  else { return false }
  return args.prefix { $0 != "--" }.contains {
    ($0 as NSString).lastPathComponent == "engine_starter.py"
  }
}

private typealias GuestSession = (runtime: String, support: String, pid: pid_t?)

private func findSession(_ o: RealOptions) -> GuestSession {
  let home = FileManager.default.homeDirectoryForCurrentUser.path
  let defaultSupport = "\(home)/Library/Application Support/Emulatte"
  if let runtime = o.runtime {
    guard hasControlSocket(runtime) else {
      sessionError("Expected your own socket at \(runtime)/control.sock in a private folder.")
    }
    return (runtime, o.support ?? defaultSupport, nil)
  }

  var found: GuestSession?
  for (pid, args) in allProcessArguments() {
    guard args.count > 2, args[1] == "cuttlefish" else { continue }
    let name = (args[0] as NSString).lastPathComponent
    guard name == "avo-vmm" || name == "avo-vmm-dev" else { continue }
    var runtime: String?
    var support: String?
    for (i, arg) in args.enumerated() where i + 1 < args.count {
      if arg == "--runtime" { runtime = args[i + 1] }
      if arg == "--support-dir" { support = args[i + 1] }
    }
    // Relative paths belong to the engine's working directory.
    guard let runtime, runtime.hasPrefix("/"), hasControlSocket(runtime) else { continue }
    guard found == nil else { sessionError("Several engines have a control socket. Choose one.") }
    let folder = o.support ?? support ?? defaultSupport
    guard o.support != nil || folder.hasPrefix("/") else {
      sessionError("The engine's --support-dir is relative. Specify its full path.")
    }
    found = (runtime, folder, pid)
  }
  guard let found else { sessionError("No running engine has a usable control.sock.") }
  return found
}

// MARK: integrity

/// A cheap checksum over rows spread down a frame, to tell one picture from the
/// next without copying the whole surface every time.
private func sampledChecksum(_ texture: any MTLTexture) -> UInt64 {
  let width = texture.width
  let bytesPerRow = width * 4
  var row = [UInt8](repeating: 0, count: bytesPerRow)
  var hash: UInt64 = 0xcbf2_9ce4_8422_2325
  let rows = stride(from: 0, to: texture.height, by: max(1, texture.height / 16))
  for y in rows {
    row.withUnsafeMutableBytes {
      texture.getBytes(
        $0.baseAddress!, bytesPerRow: bytesPerRow,
        from: MTLRegionMake2D(0, y, width, 1), mipmapLevel: 0)
    }
    for byte in row {
      hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
    }
  }
  return hash
}

private func makeTarget(_ offer: EngineSurfacePool, device: any MTLDevice) -> any MTLTexture {
  let descriptor = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: .bgra8Unorm, width: offer.width, height: offer.height, mipmapped: false)
  descriptor.usage = [.renderTarget, .shaderRead]
  descriptor.storageMode = .shared
  return device.makeTexture(descriptor: descriptor)!
}

// MARK: the mode

@MainActor
func realGuest(_ arguments: [String]) async throws {
  let o = parseReal(arguments)
  let (runtime, support, pid) = findSession(o)
  let path = "\(runtime)/control.sock"
  let control: EngineControl
  let subscription: EngineConnection
  var producer = audit_token_t()
  do {
    // A stale socket still passes lstat. Check the actual connections before taking the lease.
    let connection = try EngineConnection(socketPath: path)
    // Keep a descriptor until the reply identifies the process sending the surfaces.
    let copy = fcntl(connection.descriptor, F_DUPFD_CLOEXEC, 0)
    control = EngineControl(connection)
    guard copy >= 0 else { sessionError("Cannot check the peer at \(path).") }
    defer { close(copy) }
    guard let listener = control.peer,
      try await control.features().isSuperset(of: SurfaceRequest.features),
      player_broker_peer(copy, &producer), pid == nil || producer.process == pid
    else { sessionError("No matching engine with surface support answered at \(path).") }
    guard serves(producer, via: listener) else { sessionError("The peer at \(path) changed.") }
    subscription = try EngineConnection(socketPath: path)
    var other = audit_token_t()
    guard player_broker_peer(subscription.descriptor, &other),
      serves(producer, via: other)
    else { sessionError("The listener at \(path) changed.") }
  } catch {
    sessionError(error.localizedDescription)
  }
  let window = UInt64(o.display)
  print("session: runtime \(runtime), support \(support), display \(o.display)")

  // Hold the display's lease, so the engine serves this consumer.
  let displays = "\(support)/Displays"
  try FileManager.default.createDirectory(
    atPath: displays, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  let lock = LockFile.open(
    "\(displays)/\(window).lock", O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW, 0o600)
  guard lock >= 0 else {
    let reason = String(cString: strerror(errno))
    FileHandle.standardError.write(Data("Cannot lease display \(window). \(reason)\n".utf8))
    exit(3)
  }
  defer { close(lock) }
  let session = UUID()
  let owner = Array("\(session.uuidString):\(getpid())".utf8)
  guard ftruncate(lock, 0) == 0,
    owner.withUnsafeBytes({ write(lock, $0.baseAddress, $0.count) }) == owner.count
  else {
    FileHandle.standardError.write(Data("Cannot record the lease of display \(window).\n".utf8))
    exit(3)
  }

  let events = try EngineEvents(subscription, frames: .displays([o.display]))
  var reader = events.makeAsyncIterator()
  Task.detached {
    try? await Task.sleep(for: .seconds(o.seconds))
    events.close()
  }

  let device = MTLCreateSystemDefaultDevice()!
  let queue = device.makeCommandQueue()!
  try await control.perform(.surface(.enable(window: window, session: session)))

  var frames: SurfaceFrames?
  var target: (any MTLTexture)?
  var lastOffer: EngineSurfacePool?
  var offers = 0
  var frameCount = 0
  var staleFrames = 0
  var skipped = 0
  var mismatched = 0
  var outOfOrder = 0
  var repeats = 0
  var distinct = Set<UInt64>()
  var lastChecksum: UInt64 = 0
  var lastSequence: UInt64 = 0
  var layoutEvents = 0
  var framesOffEvents = 0
  var ringFrames = 0
  var handoffFailures = 0

  func report(_ why: String) {
    print(
      """
      \(why)
      offers \(offers) (replacements \(max(0, offers - 1))), \
      frames \(frameCount), distinct pictures \(distinct.count), \
      repeats \(repeats), out-of-order \(outOfOrder), \
      decode mismatches \(mismatched), stale \(staleFrames), skipped \(skipped), \
      handoff failures \(handoffFailures), \
      layout \(layoutEvents), ring frames \(ringFrames), frames-off \(framesOffEvents)
      """)
  }

  loop: while true {
    let event: EngineEvent?
    do {
      event = try await reader.next()
    } catch {
      report("stream ended with an error: \(error)")
      break
    }
    guard let event else {
      report("stream ended")
      break
    }
    switch event {
    case .surfacePool(let offer) where offer.id.window == window:
      offers += 1
      do {
        let next = try SurfaceFrames.connect(
          offer, session: session, producer: producer, device: device
        ) { command in control.post(.surface(command)) }
        // Dropping the old pool returns its leases and tells the engine (fail()).
        frames = next
        target = makeTarget(offer, device: device)
        lastOffer = offer
        lastSequence = 0
        print(
          "offer \(offers): generation \(offer.id.generation) \(offer.width)x\(offer.height) "
            + "stride \(offer.bytesPerRow) producer \(offer.producer)")
        try await control.perform(.surface(.accept(offer.id)))
      } catch {
        handoffFailures += 1
        print("offer \(offers): handoff failed: \(error)")
      }

    case .surfaceFrame(let frame):
      guard let frames, let target, let lastOffer, frame.id == lastOffer.id else {
        staleFrames += 1
        continue
      }
      guard frames.publish(frame) else {
        skipped += 1
        continue
      }
      guard let commands = queue.makeCommandBuffer() else { continue }
      let encoded = frames.encode(to: target, commands: commands)
      commands.commit()
      await commands.completed()
      guard let encoded else {
        mismatched += 1
        continue
      }
      if encoded != frame.sequence { mismatched += 1 }
      if frame.sequence <= lastSequence { outOfOrder += 1 }
      lastSequence = max(lastSequence, frame.sequence)
      let checksum = sampledChecksum(target)
      if frameCount > 0, checksum == lastChecksum { repeats += 1 }
      lastChecksum = checksum
      distinct.insert(checksum)
      frameCount += 1
      if frameCount >= o.frames {
        report("reached the frame cap")
        break loop
      }

    case .layout(let ring) where ring.display == o.display:
      layoutEvents += 1
    case .frame(let display, _) where display == o.display:
      ringFrames += 1
    case .framesOff(let display) where display == o.display:
      framesOffEvents += 1
    default:
      break
    }
  }

  if let lastOffer { control.post(.surface(.fallback(lastOffer.id))) }
}
