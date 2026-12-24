import EngineClient
import Foundation
import FrameMemory
import QuartzCore

func cpu() -> Double {
  Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) * 1e-9
}

private func listenForConsumers() -> Int32 {
  let fd = socket(AF_UNIX, SOCK_STREAM, 0)
  precondition(fd >= 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0)
  var address = sockaddr_un()
  address.sun_family = sa_family_t(AF_UNIX)
  withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: "control.sock".utf8) }
  let result = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
  }
  precondition(result == 0 && listen(fd, SOMAXCONN) == 0)
  return fd
}

private final class Consumer {
  let process = Process()
  let output = Pipe()
  let pool: Pattern.Pool
  let control: UnsafeMutablePointer<FILE>
  let events: FileHandle

  init(listener: Int32, gpu: Pattern, session: UUID, window: UInt64, executable: URL) throws {
    pool = Pattern.Pool(device: gpu.device, window: window)
    var port = player_broker_open(nil)
    precondition(port != 0)
    defer { player_broker_close(port) }
    process.executableURL = executable
    process.arguments = [session.uuidString, String(window)]
    process.standardOutput = output
    precondition(mach_ports_register(mach_task_self_, &port, 1) == KERN_SUCCESS)
    try process.run()
    precondition(mach_ports_register(mach_task_self_, nil, 0) == KERN_SUCCESS)
    let fd = accept(listener, nil, nil)
    control = fdopen(fd, "r")!
    let subscriber = accept(listener, nil, nil)
    events = FileHandle(fileDescriptor: subscriber, closeOnDealloc: true)
    let stream = fdopen(dup(subscriber), "r")!
    var length = 0
    let line = fgetln(stream, &length)!
    precondition(
      String(decoding: UnsafeRawBufferPointer(start: line, count: length), as: UTF8.self)
        == "subscribe\n")
    fclose(stream)
    send("ok")
    try expect(.enable(window: window, session: session))
    send(pool.offer.line)
    precondition(
      player_broker_send(port, fd, session.uuidString, ".", window, pool.surfaces as CFArray))
    try expect(.accept(pool.offer.id))
  }

  deinit { fclose(control) }

  func send(_ line: String) {
    events.write(Data("\(line)\n".utf8))
  }

  func expect(_ command: SurfaceCommand) throws {
    var length = 0
    guard let bytes = fgetln(control, &length) else { fatalError("Control disconnected") }
    let line = String(decoding: UnsafeRawBufferPointer(start: bytes, count: length), as: UTF8.self)
    let expected = try command.encoded()
    precondition(line == "\(expected)\n")
    precondition(write(fileno(control), "ok\n", 3) == 3)
  }

  func finish() -> [(Double, Double)] {
    send("paused")
    process.waitUntilExit()
    precondition(process.terminationStatus == 0)
    let data = output.fileHandleForReading.readDataToEndOfFile()
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map { line in
      let pair = line.split(separator: " ")
      return (Double(pair[0])!, Double(pair[1])!)
    }
  }
}

private func measure(_ count: Int, listener: Int32, gpu: Pattern, executable: URL) throws {
  let session = UUID()
  let peers = try (1...count).map {
    try Consumer(
      listener: listener, gpu: gpu, session: session, window: UInt64($0) << 32,
      executable: executable)
  }
  let period = 1.0 / 144
  var next = CACurrentMediaTime()
  var starts = [Double]()
  var costs = [Double]()
  for sequence in 1...45 {
    let delay = next - CACurrentMediaTime()
    if delay > 0 { usleep(useconds_t(delay * 1e6)) }
    let tick = CACurrentMediaTime()
    starts.append(tick)
    next = max(next + period, tick)
    let before = cpu()
    let frames = peers.map { peer in
      let frame = EngineSurfaceFrame(
        id: peer.pool.offer.id, sequence: UInt64(sequence), slot: sequence % 3)
      autoreleasepool {
        gpu.render(frame, in: peer.pool)
        peer.send(frame.line)
      }
      return frame
    }
    costs.append(cpu() - before)
    for (peer, frame) in zip(peers, frames) { try peer.expect(.release(frame)) }
  }
  let results = peers.map { $0.finish() }
  var times = [Double]()
  var totals = [Double]()
  for i in 5..<45 {
    times.append(results.map { $0[i].0 }.max()! - starts[i])
    totals.append(results.reduce(costs[i]) { $0 + $1[i].1 })
  }
  func summary(_ samples: [Double]) -> String {
    let sorted = samples.sorted()
    return String(format: "%.3f/%.3f", (sorted[19] + sorted[20]) * 500, sorted[37] * 1000)
  }
  let hz = 39 / (starts[44] - starts[5])
  print(
    "\(count) consumers, \(hz) Hz, CPU ms \(summary(totals)), set ms \(summary(times)), late \(times.filter { $0 > period }.count)/40"
  )
}

if CommandLine.arguments.count == 3 {
  try await consume(
    session: UUID(uuidString: CommandLine.arguments[1])!, window: UInt64(CommandLine.arguments[2])!)
} else {
  alarm(55)
  let start = CACurrentMediaTime()
  let executable = Bundle.main.executableURL!
  let files = FileManager.default
  let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
  try files.createDirectory(
    at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? files.removeItem(at: folder) }
  precondition(chdir(folder.path) == 0)
  try files.createDirectory(atPath: "Displays", withIntermediateDirectories: false)
  let listener = listenForConsumers()
  defer { close(listener) }
  let gpu = try Pattern()
  for count in [1, 4] { try measure(count, listener: listener, gpu: gpu, executable: executable) }
  var usage = rusage()
  getrusage(RUSAGE_CHILDREN, &usage)
  let child =
    Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(
      usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) * 1e-6
  let wall = CACurrentMediaTime() - start
  print(
    "\(gpu.device.name), wall \(wall)s, producer CPU \(cpu())s, children \(child)s, mean \((cpu()+child)/wall) cores"
  )
}
