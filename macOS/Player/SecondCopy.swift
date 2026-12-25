import AppKit
import PlayerCore

/// Runs in place of the library while another copy of Emulatte is open. It reads
/// and saves nothing, hands over what the user wanted and quits.
@MainActor
final class SecondCopyDelegate: NSObject, NSApplicationDelegate {
  private static let flag = "--second-copy"
  private var files: [URL] = []

  /// macOS delivers the files of a launch before it finishes.
  func application(_ application: NSApplication, open urls: [URL]) { files += urls }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let arguments = CommandLine.arguments
    // The launcher that asked for this copy finds the open one.
    if arguments.contains("--wake") { return NSApp.terminate(nil) }
    let other = NSRunningApplication.runningApplications(withBundleIdentifier: PlayerPaths.identifier)
      .first { $0.processIdentifier != getpid() && !$0.isTerminated }?.bundleURL
    guard !arguments.contains(Self.flag), let other else {
      return explain("Quit the other copy of Emulatte, then open this one again.")
    }
    if files.isEmpty,
      other.standardizedFileURL.path != Bundle.main.bundleURL.standardizedFileURL.path,
      !confirm(other)
    {
      return NSApp.terminate(nil)
    }
    let configuration = NSWorkspace.OpenConfiguration()
    // If macOS starts one more copy instead, that one must not pass this on again.
    configuration.arguments = [Self.flag]
    Task {
      do {
        if files.isEmpty {
          _ = try await NSWorkspace.shared.openApplication(at: other, configuration: configuration)
        } else {
          _ = try await NSWorkspace.shared.open(
            files, withApplicationAt: other, configuration: configuration)
        }
        NSApp.terminate(nil)
      } catch {
        explain(error.localizedDescription)
      }
    }
  }

  private func confirm(_ other: URL) -> Bool {
    let alert = NSAlert()
    alert.messageText = "Another copy of Emulatte is open"
    alert.informativeText =
      "Only one copy can manage Android at a time. Quit the one at \(other.path) to use this one."
    alert.addButton(withTitle: "Show Open Copy")
    alert.addButton(withTitle: "Cancel")
    NSApp.activate()
    return alert.runModal() == .alertFirstButtonReturn
  }

  private func explain(_ text: String) {
    let alert = NSAlert()
    alert.messageText = "Emulatte is already open"
    alert.informativeText = text
    NSApp.activate()
    alert.runModal()
    NSApp.terminate(nil)
  }
}
