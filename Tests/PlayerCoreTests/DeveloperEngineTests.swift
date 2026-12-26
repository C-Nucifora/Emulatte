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
        #expect(throws: PlayerError.self) { try settings.validate() }
        let key = folder.appending(path: "test.avbpubkey")
        try Data("public key".utf8).write(to: key)
        settings.avbKey = key
        try settings.validate()
        #expect(!settings.isDeveloperEngine)

        let developer = try makeExecutable(named: "avo-vmm-dev", in: folder)
        #expect(settings.engine(with: nil) == standard)
        settings.avbKey = nil
        // A developer engine that appears beside the chosen one changes nothing.
        #expect(settings.engine(with: nil) == standard)
        #expect(!settings.isDeveloperEngine)
        #expect(throws: PlayerError.self) { try settings.validate() }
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
          let key = folder.appending(path: "test.avbpubkey")
          try Data("public key".utf8).write(to: key)
          settings.avbKey = key
          try settings.validate()
        }

        let wrongName = try makeExecutable(named: "avo-vmm-debug", in: folder)
        expectRejection(engineName) { try validate(wrongName) }

        let nonExecutable = folder.appending(path: "nonexec/avo-vmm-dev")
        try FileManager.default.createDirectory(
          at: nonExecutable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: nonExecutable)
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o644], ofItemAtPath: nonExecutable.path)
        expectRejection(engineName) { try validate(nonExecutable) }

        let directory = folder.appending(path: "dir/avo-vmm-dev", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        expectRejection(engineName) { try validate(directory) }

        let target = try makeExecutable(named: "avo-vmm", in: folder)
        let linkDir = folder.appending(path: "link", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: linkDir, withIntermediateDirectories: true)
        let link = linkDir.appending(path: "avo-vmm-dev")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        expectRejection(engineName) { try validate(link) }
        // The same settings pass with a good engine, so nothing else was rejected.
        try validate(target)
      }
    }

    @Test func keepsExistingValidationsWithDeveloperEngine() throws {
      try withTemporaryDir { folder in
        let images = folder.appending(path: "images", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        let developer = try makeExecutable(named: "avo-vmm-dev", in: folder)

        var missingImages = RuntimeConfiguration()
        missingImages.executable = developer
        expectRejection("Choose the folder containing the Android images.") {
          try missingImages.validate()
        }

        var badCPUs = RuntimeConfiguration()
        badCPUs.executable = developer
        badCPUs.images = images
        badCPUs.cpus = 0
        let maximum = try #require(RuntimeConfiguration.maximumCPUs)
        expectRejection(
          "Set Virtual CPUs to a number between 1 and \(maximum) on this Mac."
        ) { try badCPUs.validate() }

        var badRefresh = RuntimeConfiguration()
        badRefresh.executable = developer
        badRefresh.images = images
        badRefresh.refreshRate = 10
        expectRejection("Choose a width and height between 64 and 8,192 pixels and a refresh rate between 24 and 240 Hz.") {
          try badRefresh.validate()
        }

        var badDataSize = RuntimeConfiguration()
        badDataSize.executable = developer
        badDataSize.images = images
        badDataSize.dataSizeGiB = 0
        expectRejection(
          "Choose a positive whole number of GiB that fits a 64-bit file size."
        ) { try badDataSize.validate() }
      }
    }
  }

  private let engineName = "Choose a trusted, executable copy of avo-vmm or avo-vmm-dev."

  /// Several checks run in order, so match the message to prove which one failed.
  private func expectRejection(
    _ message: String, sourceLocation: SourceLocation = #_sourceLocation, from work: () throws -> Void
  ) {
    let error = #expect(throws: PlayerError.self, sourceLocation: sourceLocation) { try work() }
    #expect(error?.message == message, sourceLocation: sourceLocation)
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
