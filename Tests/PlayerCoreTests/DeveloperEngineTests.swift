#if os(macOS)
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Developer engine configuration")
  struct DeveloperEngineTests {
    @Test func neverSelectsDeveloperEngineByDefault() {
      let settings = RuntimeConfiguration()
      #expect(settings.executable == nil)
      #expect(!settings.isDeveloperEngine)
      #expect(!settings.isConfigured)
    }

    @Test func acceptsStandardAndDeveloperEngineExecutables() throws {
      try withTemporaryDir { folder in
        let images = folder.appending(path: "images", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)

        let standard = try makeExecutable(named: "avo-vmm", in: folder)
        var settings = RuntimeConfiguration()
        settings.executable = standard
        settings.images = images
        try settings.validate()
        #expect(!settings.isDeveloperEngine)

        let developer = try makeExecutable(named: "avo-vmm-dev", in: folder)
        settings.executable = developer
        try settings.validate()
        #expect(settings.isDeveloperEngine)

        settings.mode = .attach
        #expect(!settings.isDeveloperEngine)
      }
    }

    @Test func rejectsOtherNamesSymlinksDirectoriesAndNonExecutables() throws {
      try withTemporaryDir { folder in
        let images = folder.appending(path: "images", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)

        func validate(_ url: URL) throws {
          var settings = RuntimeConfiguration()
          settings.executable = url
          settings.images = images
          try settings.validate()
        }

        let wrongName = try makeExecutable(named: "avo-vmm-debug", in: folder)
        #expect(throws: PlayerError.self) { try validate(wrongName) }

        let nonExecutable = folder.appending(path: "nonexec/avo-vmm-dev")
        try FileManager.default.createDirectory(
          at: nonExecutable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: nonExecutable)
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o644], ofItemAtPath: nonExecutable.path)
        #expect(throws: PlayerError.self) { try validate(nonExecutable) }

        let directory = folder.appending(path: "dir/avo-vmm-dev", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(throws: PlayerError.self) { try validate(directory) }

        let target = try makeExecutable(named: "avo-vmm", in: folder)
        let linkDir = folder.appending(path: "link", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: linkDir, withIntermediateDirectories: true)
        let link = linkDir.appending(path: "avo-vmm-dev")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: PlayerError.self) { try validate(link) }
      }
    }

    @Test func keepsExistingValidationsWithDeveloperEngine() throws {
      try withTemporaryDir { folder in
        let images = folder.appending(path: "images", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        let developer = try makeExecutable(named: "avo-vmm-dev", in: folder)

        var missingImages = RuntimeConfiguration()
        missingImages.executable = developer
        #expect(throws: PlayerError.self) { try missingImages.validate() }

        var badCPUs = RuntimeConfiguration()
        badCPUs.executable = developer
        badCPUs.images = images
        badCPUs.cpus = 0
        #expect(throws: PlayerError.self) { try badCPUs.validate() }

        var badRefresh = RuntimeConfiguration()
        badRefresh.executable = developer
        badRefresh.images = images
        badRefresh.refreshRate = 10
        #expect(throws: PlayerError.self) { try badRefresh.validate() }

        var badDataSize = RuntimeConfiguration()
        badDataSize.executable = developer
        badDataSize.images = images
        badDataSize.dataSizeGiB = 0
        #expect(throws: PlayerError.self) { try badDataSize.validate() }
      }
    }
  }

  private func makeExecutable(named name: String, in folder: URL) throws -> URL {
    let url = folder.appending(path: name)
    try Data("#!/bin/sh\n".utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
  }

  private func withTemporaryDir(_ body: (URL) throws -> Void) throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appending(
      path: "dev-engine-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try files.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: folder) }
    try body(folder)
  }
#endif
