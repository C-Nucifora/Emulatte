#if os(macOS) && DEBUG && SWIFT_PACKAGE
  import CoreGraphics
  import Foundation
  import ImageIO
  import Testing

  @testable import AppLaunchers

  /// Every suite that writes launchers goes in here, to run one test at a time.
  /// Checking a signature waits for work on other threads. Enough tests doing
  /// that together would use up the threads Swift has, and hang.
  @Suite("Launchers on disk", .serialized)
  enum LauncherFiles {}

  /// Small command-line programs that stand in for Emulatte. They wait to be
  /// killed and never open a window.
  enum TestProgram {
    static let genuine = compile("int pause(void); int main(void) { return pause(); }")
    static let impostor = compile(
      "int pause(void); int evil = 1; int main(void) { evil++; return pause() + evil; }")

    private static let folder: URL = {
      atexit { try? FileManager.default.removeItem(at: TestProgram.folder) }
      return FileManager.default.temporaryDirectory.appending(
        path: "Emulatte-program-\(UUID().uuidString)", directoryHint: .isDirectory)
    }()

    private static func compile(_ source: String) -> Result<URL, any Error> {
      Result {
        let name = UUID().uuidString
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = folder.appending(path: name + ".c")
        let output = folder.appending(path: name)
        try Data(source.utf8).write(to: input)
        try run("/usr/bin/cc", ["-arch", "arm64", "-o", output.path, input.path])
        return output
      }
    }
  }

  let owner = LauncherOwner.instance(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!)
  let otherOwner = LauncherOwner.instance(UUID(uuidString: "0B0E3F1C-5D6A-4C4B-9A55-7C1F2E8D9A10")!)

  struct ToolFailure: Error { let command: String }

  func run(_ tool: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(filePath: tool)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw ToolFailure(command: ([tool] + arguments).joined(separator: " "))
    }
  }

  /// Signs the way an attacker would, copying everything Emulatte does.
  func resign(_ app: URL, options: [String] = ["--options", "runtime"]) throws {
    try run("/usr/bin/codesign", ["--force", "--sign", "-"] + options + [app.path])
    // Each case has to get past an ordinary signature check to prove anything.
    try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
  }

  func withFolder(_ test: (URL) throws -> Void) throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(
      path: "Emulatte-\(UUID().uuidString)", directoryHint: .isDirectory)
    try files.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer {
      do { try files.removeItem(at: root) } catch { Issue.record(error) }
    }
    try test(root)
  }

  func notes(
    owner: LauncherOwner = owner, label: String = "Notes", package: String = "com.example.notes", category: Int = 7,
    versionName: String = "8.4", versionCode: Int64 = 84
  ) -> LauncherApp {
    LauncherApp(
      owner: owner, package: package, activity: ".MainActivity", label: label, category: category,
      versionName: versionName, versionCode: versionCode)
  }

  func make(
    in root: URL, _ app: LauncherApp = notes(), icns: Data? = nil
  ) throws -> AppLauncher.Launcher {
    try AppLauncher.make(in: root, executable: TestProgram.genuine.get(), app: app, icns: icns)
  }

  func propertyList(_ app: URL, _ path: String = "Contents/Info.plist") throws -> [String: Any] {
    let data = try Data(contentsOf: app.appending(path: path))
    let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
    return try #require(plist as? [String: Any])
  }

  func code(of app: URL) throws -> Data? {
    LauncherProgram(try Data(contentsOf: app.appending(path: "Contents/MacOS/PlayerLauncher")))?
      .code
  }

  /// Draws a square test icon and returns its PNG.
  func drawPNG(_ side: Int, _ draw: (CGContext, CGRect) -> Void) throws -> Data {
    let context = try bitmap(side)
    draw(context, CGRect(x: 0, y: 0, width: side, height: side))
    let image = try #require(context.makeImage())
    return try png(image)
  }

  func png(_ image: CGImage) throws -> Data {
    let data = NSMutableData()
    let output = try #require(
      CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(output, image, nil)
    #expect(CGImageDestinationFinalize(output))
    return data as Data
  }

  func bitmap(_ side: Int) throws -> CGContext {
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    return try #require(
      CGContext(
        data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
  }

  /// Premultiplied RGBA bytes, row by row from the top.
  func pixels(_ image: CGImage) throws -> [UInt8] {
    let context = try bitmap(image.width)
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.width))
    let data = try #require(context.data)
    return Array(UnsafeRawBufferPointer(start: data, count: image.width * image.width * 4))
  }
#endif
