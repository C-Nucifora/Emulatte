import Darwin
import Foundation
import Testing

@testable import ImageStore

enum Plant: CaseIterable, Sendable {
  case link, dangling, folder, pipe, hardLink

  /// Returns a descriptor that keeps a pipe open, so a client that opens it fails instead of hanging.
  func put(at url: URL, target: URL) throws -> Int32 {
    let files = FileManager.default
    switch self {
    case .link: try files.createSymbolicLink(at: url, withDestinationURL: target)
    case .dangling:
      try files.createSymbolicLink(at: url, withDestinationURL: target.appendingPathExtension("gone"))
    case .folder: try files.createDirectory(at: url, withIntermediateDirectories: false)
    case .pipe:
      try #require(mkfifo(url.path, 0o600) == 0)
      return open(url.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
    case .hardLink: try files.linkItem(at: target, to: url)
    }
    return -1
  }
}

@Suite("Files planted between runs")
struct PlantedFileTests {
  @Test(arguments: Plant.allCases, ["", ".part"])
  func plantedChunk(_ plant: Plant, suffix: String) async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let cache = fixture.storeRoot.appending(path: "Chunks")
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let outside = fixture.root.appending(path: "outside")
    let prefix = try #require(server.files[server.firstChunk]).prefix(8)
    try prefix.write(to: outside)
    let fd = try plant.put(at: cache.appending(path: server.firstChunk + suffix), target: outside)
    defer { if fd >= 0 { close(fd) } }

    let store = fixture.store(server)
    _ = try await store.install(from: base)
    try fixture.check(store, sequence: 1)
    #expect(try Data(contentsOf: outside) == prefix)
    #expect(!FileManager.default.fileExists(atPath: outside.path + ".gone"))
  }

  @Test(arguments: ["Staging", "Chunks", "Images"], [Plant.link, .dangling, .pipe, .hardLink])
  func plantedFolder(_ name: String, plant: Plant) async throws {
    let fixture = try Fixture()
    let store = fixture.store(try fixture.make())
    try FileManager.default.createDirectory(at: fixture.storeRoot, withIntermediateDirectories: true)
    let outside = fixture.root.appending(path: "outside")
    let file = outside.appending(path: "keep")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
    try Data([1]).write(to: file)
    let fd = try plant.put(
      at: fixture.storeRoot.appending(path: name), target: plant == .hardLink ? file : outside)
    defer { if fd >= 0 { close(fd) } }

    _ = try await store.install(from: base)
    try fixture.check(store, sequence: 1)
    #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["keep"])
    #expect(try Data(contentsOf: file) == Data([1]))
  }

  @Test func reusedImageKeepsNoOutsideLink() async throws {
    let fixture = try Fixture()
    let store = fixture.store(try fixture.make())
    _ = try await store.install(from: base)
    let image = store.images.appending(path: "boot.img")
    let outside = fixture.root.appending(path: "outside.img")
    try FileManager.default.linkItem(at: image, to: outside)

    _ = try await store.install(from: base)
    let handle = try FileHandle(forWritingTo: outside)
    try handle.write(contentsOf: Data("evil".utf8))
    try handle.close()
    try fixture.check(store, sequence: 1)
  }
}
