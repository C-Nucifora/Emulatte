import AccessibilityBridge
import AppKit
import EngineClient
import PlayerCore
import PlayerInput

/// A separate process so the window driver reads AppKit's replies over AX.
@main
@MainActor
final class Probe: NSObject, NSApplicationDelegate {
  static func main() {
    guard CommandLine.arguments.count == 2 else {
      print("Usage: AccessibilityWindowProbe CONTROL_SOCKET")
      exit(64)
    }
    let app = NSApplication.shared
    let probe = Probe()
    app.delegate = probe
    app.setActivationPolicy(.regular)
    withExtendedLifetime(probe) { app.run() }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    Task {
      do {
        try await showSnapshots()
      } catch {
        print("Accessibility window failed: \(error)")
        exit(1)
      }
    }
  }

  private func showSnapshots() async throws {
    // A non-unit scale catches code that treats Android pixels as screen points.
    let pixels = CGSize(width: 480, height: 320)
    let rect = CGRect(x: 0, y: 0, width: 720, height: 480)
    let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let control = try EngineControl(socketPath: CommandLine.arguments[1])
    let input = InputView(frame: rect, display: 0, control: control)
    window.contentView = input
    let tree = AccessibilityTree(host: input) {
      DisplayGeometry(video: window.convertToScreen(input.convert(input.bounds, to: nil)), pixels: pixels)
    }
    input.guestAccessibility = tree
    window.title = "Android snapshot 0"
    window.center()
    window.makeKeyAndOrderFront(nil)
    window.makeFirstResponder(input)

    // Publish the sequence in the title only after the whole tree is ready.
    for try await line in FileHandle.standardInput.bytes.lines {
      let snapshot = try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(line.utf8))
      tree.apply(snapshot)
      window.title = "Android snapshot \(snapshot.seq)"
    }
    window.close()
    NSApp.terminate(nil)
  }
}
