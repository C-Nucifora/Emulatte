import EngineClient
import Foundation

/// Only the windows see frame layouts with filtered subscriptions. Leave the
/// names in the manager's private runtime folder in case the engine crashes.
enum ManagedFrameNames {
  static func prepare(in runtime: URL) throws {
    try FileManager.default.createDirectory(
      at: runtime.appending(path: "FrameNames"), withIntermediateDirectories: false)
  }

  static func record(_ layout: EngineFrameLayout, in runtime: URL) {
    let name = layout.sharedMemoryName
    guard name.wholeMatch(of: /\/avo\.[0-9]+\.[0-9]+\.[0-9]+/) != nil,
      name.hasSuffix(".\(layout.display).\(layout.generation)")
    else { return }
    let marker = runtime.appending(path: "FrameNames").appending(path: String(name.dropFirst()))
    try? Data().write(to: marker, options: .withoutOverwriting)
  }

  static func remove(in runtime: URL, pid: Int32) {
    // The engine reads the boot's first frame even if no window watches, so no
    // layout event names it. It is always the first layout of display 0.
    _ = shm_unlink("/avo.\(pid).0.1")
    let folder = runtime.appending(path: "FrameNames")
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
    for name in names {
      guard let parts = name.wholeMatch(of: /avo\.([0-9]+)\.([0-9]+)\.([0-9]+)/),
        Int32(parts.1) == pid, let display = Int(parts.2), (0..<16).contains(display),
        let generation = UInt32(parts.3)
      else { continue }
      _ = shm_unlink("/avo.\(pid).\(display).\(generation)")
    }
  }
}
