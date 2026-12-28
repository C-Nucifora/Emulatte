// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Emulatte",
  platforms: [.macOS(.v15)],
  products: [.executable(name: "Emulatte", targets: ["Emulatte"])],
  targets: [
    .target(name: "WindowCapture", path: "Runtime/Capture", exclude: ["README.md"]),
    .target(name: "RecordIO", path: "Shared/RecordIO"),
    .target(name: "APKInspector", dependencies: ["RecordIO"], path: "Shared/APKInspector"),
    .target(name: "EngineClient", path: "Runtime/Engine"),
    .target(name: "FileLocks", path: "Runtime/FileLocks"),
    .target(
      name: "ImageStore", dependencies: ["FileLocks", "RecordIO"], path: "Runtime/ImageStore",
      exclude: ["README.md"]),
    .target(
      name: "FrameMemory", path: "Runtime/FrameMemory",
      linkerSettings: [.linkedLibrary("bsm"), .linkedFramework("IOSurface")]),
    .target(
      name: "FrameDisplay", dependencies: ["FrameMemory", "EngineClient"], path: "Runtime/Graphics"),
    .target(name: "PlayerInput", dependencies: ["EngineClient"], path: "Runtime/Input"),
    .target(
      name: "AccessibilityBridge", dependencies: ["PlayerCore", "PlayerInput"],
      path: "Runtime/Accessibility", exclude: ["README.md"]),
    .target(name: "PlayerWindows", dependencies: ["RecordIO"], path: "Runtime/Windows"),
    .target(name: "AppLaunchers", dependencies: ["EngineClient", "FileLocks"], path: "Runtime/Launchers"),
    .target(name: "Lifecycle", path: "Runtime/Lifecycle"),
    .target(
      name: "ConnectionBroker", path: "Runtime/Connections", linkerSettings: [.linkedLibrary("bsm")]),
    .target(
      name: "PlayerCore", dependencies: ["RecordIO", "APKInspector", "EngineClient", "FileLocks", "ImageStore",
        "PlayerWindows", "AppLaunchers", "GameControls", "ConnectionBroker"],
      path: "Shared/PlayerCore"),
    .executableTarget(
      name: "Emulatte",
      dependencies: [
        "RecordIO", "PlayerCore", "APKInspector", "EngineClient", "FrameDisplay", "PlayerInput", "AppLaunchers",
        "PlayerWindows", "Lifecycle", "GameControls", "AccessibilityBridge", "WindowCapture",
      ], path: "macOS/Player"),
    .executableTarget(
      name: "DeadlineProbe", dependencies: ["AppLaunchers", "EngineClient", "TestSupport"],
      path: "Tests/DeadlineProbe"),
    .executableTarget(
      name: "SurfaceProbe",
      dependencies: [
        "EngineClient", "FileLocks", "FrameDisplay", "FrameMemory", "FrameMemoryTestSupport",
      ],
      path: "Tests/SurfaceProbe"),
    .executableTarget(
      name: "AccessibilityWindowProbe",
      dependencies: ["AccessibilityBridge", "EngineClient", "PlayerCore", "PlayerInput"],
      path: "Tests/AccessibilityWindowProbe"),
    .executableTarget(
      name: "GameControlsProbe",
      dependencies: ["EngineClient", "GameControls", "PlayerCore", "PlayerInput"],
      path: "Tests/GameControlsProbe"),
    .executableTarget(
      name: "VirtualWindowProbe",
      dependencies: ["EngineClient", "PlayerCore", "PlayerInput", "PlayerWindows"],
      path: "Tests/VirtualWindowProbe"),
    .target(
      name: "GameControls", dependencies: ["FileLocks", "RecordIO"], path: "Runtime/GameControls",
      exclude: ["README.md"]),
    .target(name: "FrameMemoryTestSupport", path: "Tests/FrameMemoryTestSupport"),
    .target(name: "FileLocksTestSupport", path: "Tests/FileLocksTestSupport"),
    .target(name: "TestSupport", path: "Tests/TestSupport"),
    .testTarget(name: "FileLocksTests", dependencies: ["FileLocks", "FileLocksTestSupport"]),
    .testTarget(name: "EngineClientTests", dependencies: ["EngineClient"]),
    .testTarget(name: "ImageStoreTests", dependencies: ["ImageStore", "PlayerCore"]),
    .testTarget(name: "LauncherTests", dependencies: ["AppLaunchers"]),
    .testTarget(name: "LifecycleTests", dependencies: ["Lifecycle"]),
    .testTarget(name: "WindowTests", dependencies: ["PlayerWindows"]),
    .testTarget(
      name: "PlayerAlertTests",
      dependencies: ["Emulatte", "PlayerCore", "GameControls", "Lifecycle", "AppLaunchers"]),
    .testTarget(name: "PlayerInputTests", dependencies: ["PlayerInput", "EngineClient"]),
    .testTarget(
      name: "AccessibilityTests", dependencies: ["AccessibilityBridge", "PlayerCore"]),
    .testTarget(
      name: "GameControlsTests", dependencies: ["GameControls", "PlayerInput", "EngineClient"]),
    .testTarget(
      name: "FrameDisplayTests",
      dependencies: ["FrameDisplay", "FrameMemoryTestSupport", "EngineClient", "FrameMemory"]),
    .testTarget(
      name: "PlayerCoreTests",
      dependencies: [
        "PlayerCore", "APKInspector", "EngineClient", "FileLocks", "ImageStore", "AppLaunchers",
        "FrameMemoryTestSupport",
      ]),
    .testTarget(name: "CaptureTests", dependencies: ["WindowCapture"]),
  ])

#if os(Linux)
  // Build the portable parts of mixed targets. Keep the full graph on macOS.
  package.products = []
  package.targets.removeAll { target in
    switch target.name {
    case "TestSupport", "DeadlineProbe", "RecordIO", "Lifecycle", "LifecycleTests", "PlayerWindows", "WindowTests",
      "GameControlsTests", "EngineClient", "PlayerInputTests", "LauncherTests":
      break
    case "APKInspector":
      target.dependencies = ["zlib", "RecordIO"]
    case "ImageStore":
      target.dependencies = []
      // The rule for replacing a release needs no Mac. The store itself does.
      target.exclude += [
        "ImageStore.swift", "ImageStoreError.swift", "Manifest.swift", "Storage.swift",
        "Transport.swift", "XZ.swift",
      ]
    case "PlayerCore":
      target.dependencies = ["RecordIO", "APKInspector", "EngineClient", "ImageStore", "PlayerWindows", "AppLaunchers", "GameControls"]
      target.exclude = [
        "AppSource.swift", "AppSourceDownload.swift", "AppSourceSignature.swift",
        "BundledRuntime.swift", "ConnectionService.swift", "DiagnosticsBundle.swift",
        "EngineLog.swift", "FolderAccess.swift",
        "GuestAccessibility.swift", "GuestApps.swift", "GuestClient.swift", "GuestClipboard.swift",
        "GuestClipboardTransport.swift", "GuestClock.swift", "GuestDisplays.swift",
        "GuestFiles.swift", "GuestFolder.swift", "GuestLimits.swift",
        "GuestNotifications.swift", "GuestObb.swift", "GuestOffer.swift", "GuestSocket.swift",
        "ImageSource.swift", "ImageSourceModel.swift",
        "LauncherLock.swift", "LocationGuest.swift",
        "RuntimeConfiguration.swift", "SessionRecord.swift", "TextInputSession.swift",
        "ReleaseFloors.swift", "TextInputWire.swift",
      ]
    case "PlayerCoreTests":
      target.dependencies = [
        "APKInspector", "EngineClient", "ImageStore", "PlayerCore", "AppLaunchers", "zlib",
      ]
      target.exclude = ["DiagnosticsBundleTests.swift", "VerifiedBootTests.swift"]
    case "EngineClientTests":
      target.exclude = ["SurfacePeerTests.swift"]
    case "AppLaunchers":
      target.dependencies = ["EngineClient"]
      target.exclude = [
        "AppLauncher.swift", "LauncherBundle.swift", "LauncherIcon.swift", "LauncherTools.swift",
        "MacAppNames.swift",
      ]
    case "WindowCapture":
      target.exclude += [
        "CaptureFrame.swift", "FrameBuffers.swift", "MovieFile.swift", "RecordingEnding.swift",
        "Screenshot.swift", "WindowRecorder.swift",
      ]
    case "CaptureTests":
      target.exclude = ["MovieSupport.swift", "RecorderTests.swift"]
    case "GameControls":
      target.dependencies = ["RecordIO"]
    case "PlayerInput":
      target.exclude = [
        "GamepadInput.swift", "InputView.swift", "KeyMap.swift", "LayoutKeys.swift",
        "SecureInput.swift", "TextKeys.swift", "TouchMapping.swift",
      ]
    default:
      return true
    }
    return false
  }
  package.targets.append(.systemLibrary(name: "zlib", path: "Shared/Linux/zlib"))
#endif

for target in package.targets where target.type == .test {
  target.dependencies.append("TestSupport")
}
