// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Emulatte",
  platforms: [.macOS(.v15)],
  products: [.executable(name: "Emulatte", targets: ["Emulatte"])],
  targets: [
    .target(name: "APKInspector", path: "Shared/APKInspector"),
    .target(name: "EngineClient", path: "Runtime/Engine"),
    .target(name: "FrameMemory", path: "Runtime/FrameMemory"),
    .target(name: "FrameDisplay", dependencies: ["FrameMemory"], path: "Runtime/Graphics"),
    .target(name: "PlayerInput", dependencies: ["EngineClient"], path: "Runtime/Input"),
    .target(name: "PlayerWindows", path: "Runtime/Windows"),
    .target(name: "AppLaunchers", path: "Runtime/Launchers"),
    .target(
      name: "PlayerCore", dependencies: ["APKInspector", "EngineClient"],
      path: "Shared/PlayerCore"),
    .executableTarget(
      name: "Emulatte",
      dependencies: [
        "PlayerCore", "APKInspector", "EngineClient", "FrameDisplay", "PlayerInput", "AppLaunchers",
        "PlayerWindows",
      ], path: "macOS/Player"),
    .target(name: "FrameMemoryTestSupport", path: "Tests/FrameMemoryTestSupport"),
    .testTarget(name: "EngineClientTests", dependencies: ["EngineClient"]),
    .testTarget(name: "LauncherTests", dependencies: ["AppLaunchers"]),
    .testTarget(name: "WindowTests", dependencies: ["PlayerWindows"]),
    .testTarget(name: "PlayerInputTests", dependencies: ["PlayerInput", "EngineClient"]),
    .testTarget(
      name: "FrameDisplayTests", dependencies: ["FrameDisplay", "FrameMemoryTestSupport"]),
    .testTarget(name: "PlayerCoreTests", dependencies: ["PlayerCore", "APKInspector"]),
  ])
