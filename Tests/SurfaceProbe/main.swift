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

/// Runs `body` in a private folder that has a control socket and lease files.
private func withEngineFolder(_ body: (_ listener: Int32, _ executable: URL) throws -> Void) throws
{
  signal(SIGPIPE, SIG_IGN)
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
  try body(listener, executable)
}

private func check(listener: Int32, executable: URL, mode: Producer.Mode) throws {
  let producer = try Producer(
    listener: listener, gpu: try Pattern(), session: UUID(), window: 1, executable: executable,
    mode: mode)
  if mode == .window {
    try producer.checkWindow()
    print("PASS IOSurface window 640x400 to 480x480, retired both layers")
    return
  }
  for _ in 1...4 {
    precondition(producer.publish())
    try producer.serve { producer.isIdle }
  }
  // Ends the frame loop. The consumer then asks for a refresh and a fallback.
  producer.endFrames()
  try producer.serve { false }
  producer.requireCleanExit()
}

private func measure(_ count: Int, listener: Int32, gpu: Pattern, executable: URL) throws {
  let session = UUID()
  let peers = try (1...count).map {
    try Producer(
      listener: listener, gpu: gpu, session: session, window: $0, executable: executable,
      mode: .measure)
  }
  let period = 1.0 / 144
  var next = CACurrentMediaTime()
  var starts = [Double]()
  var costs = [Double]()
  for _ in 1...45 {
    let delay = next - CACurrentMediaTime()
    if delay > 0 { usleep(useconds_t(delay * 1e6)) }
    let tick = CACurrentMediaTime()
    starts.append(tick)
    next = max(next + period, tick)
    let before = cpu()
    for peer in peers { autoreleasepool { precondition(peer.publish()) } }
    costs.append(cpu() - before)
    for peer in peers { try peer.serve { peer.isIdle } }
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

let arguments = CommandLine.arguments
switch arguments.dropFirst().first {
case "consumer", "check-consumer", "window-consumer":
  guard arguments.count >= 4, let mode = Producer.Mode(rawValue: arguments[1]),
    let session = UUID(uuidString: arguments[2]), let window = UInt64(arguments[3])
  else { exit(64) }
  if mode == .window {
    guard arguments.count == 4, window == 1 else { exit(64) }
    runWindowConsumer(session: session, window: window)
  }
  try await consume(session: session, window: window, mode: mode)
case "real-guest":
  // Attach to a running engine and read one display's frames. See RealGuest.swift.
  try await realGuest(Array(arguments.dropFirst(2)))
case "intruder":
  let surfaces = player_broker_receive(arguments[2], audit_token_t(), PLAYER_BROKER_TIMEOUT_MS)
  exit(surfaces == nil ? 0 : 1)
case "check", "window-check":
  guard arguments[1] == "check" || arguments.count == 2 else { exit(64) }
  alarm(30)
  try withEngineFolder { listener, executable in
    try check(
      listener: listener, executable: executable, mode: arguments[1] == "check" ? .check : .window)
  }
default:
  alarm(55)
  let start = CACurrentMediaTime()
  try withEngineFolder { listener, executable in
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
}
