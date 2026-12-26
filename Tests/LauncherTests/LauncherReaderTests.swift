import Foundation
import Testing

@testable import AppLaunchers

struct LauncherReaderTests {
  @Test func fileSizeAndProgramGrowth() throws {
    #expect(LauncherReader.executableLimit(sourceBytes: 100) == 16 << 20)
    #expect(LauncherReader.executableLimit(sourceBytes: 13_531_296) == 54_125_184)
    #expect(LauncherReader.executableLimit(sourceBytes: .max) == .max)
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    for limit in [LauncherReader.plist, LauncherReader.resource] {
      try Data(repeating: 1, count: limit).write(to: url)
      let bytes = try LauncherReader.read(url, limit: limit)
      #expect(bytes.count == limit)
      #expect(throws: LauncherReader.Unreadable.self) {
        try LauncherReader.read(url, limit: limit - 1)
      }
    }
  }

  @Test func signatureAndSizeFieldsAcrossChunks() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let code = Data(repeating: 0, count: 140_000)
    var bytes = code
    bytes.append(contentsOf: [1, 2, 3])
    bytes[65_535] = 3
    bytes[131_071] = 9
    func matches() throws -> Bool {
      try bytes.write(to: url)
      return try LauncherReader.matches(
        url, limit: bytes.count, code: code, sizes: [131_070..<131_078], signatureSize: 65_535)
    }
    #expect(try matches())
    bytes[65_536] = 1
    #expect(try !matches())
    bytes[65_536] = 0
    bytes[139_999] = 1
    #expect(try !matches())
  }
}
