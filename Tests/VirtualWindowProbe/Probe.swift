import AppKit
import EngineClient
import PlayerCore

struct ProbeError: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

private let usage = """
  VirtualWindowProbe --check
  VirtualWindowProbe --simulate
  VirtualWindowProbe --runtime /absolute/private/runtime package[/full.Activity] ...

  --check exercises two synthetic displays without AppKit windows.
  --simulate also opens and drives two native windows. Neither mode uses a VM.
  --runtime needs an explicitly started VDM lab image. Keep Android System visible for consent.
  """

@main
@MainActor
final class Probe: NSObject, NSApplicationDelegate {
  private let session = ProbeSession()
  private var runtime: URL?
  private var packages: [String] = []
  private var running: Task<Void, Never>?

  static func main() {
    let arguments = Array(CommandLine.arguments.dropFirst())
    let probe = Probe()
    switch arguments {
    case ["--help"]:
      print(usage)
      return
    case ["--check"]:
      Task { await probe.run(windows: false) }
      dispatchMain()
    case ["--simulate"]:
      break
    default:
      guard arguments.count >= 3, arguments[0] == "--runtime", arguments[1].hasPrefix("/"),
        arguments.dropFirst(2).allSatisfy({ !$0.hasPrefix("-") })
      else { stop(usage, status: 64) }
      let directory = URL(fileURLWithPath: arguments[1], isDirectory: true).standardizedFileURL
      var info = stat()
      guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
        info.st_uid == getuid(), info.st_mode & 0o077 == 0,
        lstat(directory.appending(path: "vsock.sock").path, &info) == 0,
        info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid()
      else { stop("Expected a private runtime directory and its vsock.sock owned by you.") }
      probe.runtime = directory
      probe.packages = Array(arguments.dropFirst(2))
    }
    let app = NSApplication.shared
    app.delegate = probe
    app.setActivationPolicy(.regular)
    withExtendedLifetime(probe) { app.run() }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let menu = NSMenu()
    let application = NSMenu()
    application.addItem(
      withTitle: "Quit VirtualWindowProbe", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q")
    menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = application
    let window = NSMenu(title: "Window")
    window.addItem(withTitle: "Back", action: #selector(Canvas.androidBack(_:)), keyEquivalent: "[")
    window.addItem(
      withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    menu.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = window
    NSApp.mainMenu = menu
    NSApp.windowsMenu = window
    NSApp.activate()
    running = Task { await run(windows: true) }
  }

  func applicationDidBecomeActive(_ notification: Notification) { session.updateFocus() }
  func applicationDidResignActive(_ notification: Notification) { session.deactivate() }
  func applicationDidHide(_ notification: Notification) { session.deactivate() }
  func applicationDidUnhide(_ notification: Notification) { session.updateFocus() }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    running?.cancel()
    return .terminateLater
  }

  private func run(windows: Bool) async -> Never {
    do {
      if let runtime {
        try await session.connect(runtime: runtime, packages: packages, windows: true)
      } else {
        // Only synthetic runs have a deadline. Quitting the probe also closes the guest's stdin.
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
          stop("The synthetic two-window test did not finish in 60 seconds.")
        }
        try await SampleGuest.exercise(session, windows: windows)
        print(windows ? "PASS two native virtual windows" : "PASS two offscreen virtual displays")
      }
      exit(0)
    } catch is CancellationError where runtime != nil {
      exit(0)
    } catch let error as VirtualDeviceError {
      stop("Virtual display session failed (\(error)). Check the VDM image and Android System.")
    } catch {
      stop(error.localizedDescription)
    }
  }
}

private func stop(_ message: String, status: Int32 = 1) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(status)
}
