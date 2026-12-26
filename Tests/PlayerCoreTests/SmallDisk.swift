import Foundation
import Testing

/// Runs `test` with a 250 MB APFS volume of its own, for a test that fills a disk. A full volume
/// of this size is known to report free space still. Cancels the test, which shows as skipped, if
/// this Mac can't create or attach the image. The caller's temporary folder holds everything, so
/// the image goes with it.
func withSmallDisk(
  in folder: URL, tool: URL = URL(filePath: "/usr/bin/hdiutil"), seconds: Double = 15,
  _ test: (URL) async throws -> Void
) async throws {
  let image = folder.appending(path: "small.sparseimage").path
  let volume = folder.appending(path: "small", directoryHint: .isDirectory)
  try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: false)
  func hdiutil(_ arguments: String...) throws {
    try run(tool, arguments, seconds: seconds)
  }
  // Also after a failed attach, which can still have mounted it.
  defer {
    var problem: (any Error)?
    for _ in 0..<3 where isMounted(volume, in: folder) {
      do { try hdiutil("detach", "-quiet", "-force", volume.path) } catch { problem = error }
    }
    if isMounted(volume, in: folder) {
      Issue.record("The test disk is still mounted. \(problem.map { "\($0)" } ?? "")")
    }
  }
  do {
    try hdiutil(
      "create", "-quiet", "-size", "250m", "-type", "SPARSE", "-fs", "APFS", "-volname", "Small",
      image)
    try hdiutil("attach", "-quiet", "-nobrowse", "-mountpoint", volume.path, image)
    guard isMounted(volume, in: folder) else { throw SmallDiskError("The image did not mount.") }
  } catch {
    try Test.cancel("This Mac can't make a small test disk. \(error)")
  }
  try await test(volume)
}

/// Extends a file until not even 4 KiB more fit. Returns the `errno` of that write.
func fillDisk(_ file: URL) throws -> Int32 {
  let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
  guard descriptor >= 0 else { throw SmallDiskError("open failed with \(errno).") }
  defer { close(descriptor) }
  let bytes = [UInt8](repeating: 1, count: 1 << 20)
  var size = bytes.count
  while true {
    let count = write(descriptor, bytes, size)
    if count > 0 { continue }
    let code = errno
    if size == 4096 { return code }
    size = 4096
  }
}

private struct SmallDiskError: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

private func isMounted(_ volume: URL, in folder: URL) -> Bool {
  func device(_ url: URL) -> Int? {
    let values = try? FileManager.default.attributesOfItem(atPath: url.path)
    return values?[.systemNumber] as? Int
  }
  return device(volume) != device(folder)
}

/// Not async, so that a cancelled test still waits for the tool to clean up.
private func run(_ tool: URL, _ arguments: [String], seconds: Double) throws {
  let process = Process()
  let ended = DispatchSemaphore(value: 0)
  process.executableURL = tool
  process.arguments = arguments
  process.terminationHandler = { _ in ended.signal() }
  try process.run()
  guard ended.wait(timeout: .now() + seconds) == .success else {
    kill(process.processIdentifier, SIGKILL)
    throw SmallDiskError("hdiutil \(arguments[0]) took more than \(Int(seconds)) seconds.")
  }
  guard process.terminationStatus == 0 else {
    throw SmallDiskError("hdiutil \(arguments[0]) failed with \(process.terminationStatus).")
  }
}
