import CryptoKit
import Darwin
import Foundation
import Testing

@testable import ImageStore

let base = URL(string: "https://example.invalid/release/")!

final class Fixture: Sendable {
  let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
  let key = P256.Signing.PrivateKey()
  var storeRoot: URL { root.appending(path: "Store") }

  init() throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    try Data(key.pemRepresentation.utf8).write(to: root.appending(path: "key.pem"))
  }

  deinit { try? FileManager.default.removeItem(at: root) }

  func canCloneImages(in images: URL? = nil) throws -> Bool {
    let source = (images ?? storeRoot.appending(path: "Images")).appending(path: "super.img")
    let probe = root.appending(path: UUID().uuidString)
    try #require(FileManager.default.fileExists(atPath: source.path))
    guard clonefile(source.path, probe.path, 0) == 0 else { return false }
    try FileManager.default.removeItem(at: probe)
    return true
  }

  func signature(_ bytes: Data) throws -> Data {
    let sign: (Data) throws -> P256.Signing.ECDSASignature = key.signature(for:)
    return try sign(bytes).derRepresentation
  }

  func run(_ args: [String]) throws {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/env")
    process.arguments = args
    process.currentDirectoryURL = root
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
  }

  private static let repository = URL(filePath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
  private static let tool = repository.appending(path: "Tools/Release/image-package.py")

  // Compress each common package once per process. Only unsigned bytes outlive the builder.
  private static let first = Result { try Fixture().template(1) }
  private static let second = Result { try Fixture().template(2) }

  private func template(_ sequence: Int) throws -> [String: Data] {
    try build(sequence, superImage: nil)
    let chunks = "package-\(sequence)/chunks"
    let names = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: chunks).path)
    var paths = ["source-\(sequence).facts.json", "package-\(sequence)/manifest.json"]
    paths += Manifest.names.map { "source-\(sequence)/\($0)" }
    paths += names.map { "\(chunks)/\($0)" }
    var bytes = [String: Data]()
    for path in paths { bytes[path] = try Data(contentsOf: root.appending(path: path)) }
    return bytes
  }

  private func build(_ sequence: Int, superImage: Data?) throws {
    let images = root.appending(path: "source-\(sequence)")
    try FileManager.default.createDirectory(at: images, withIntermediateDirectories: false)
    for name in Manifest.names {
      try Data("\(name) \(sequence)".utf8).write(to: images.appending(path: name))
    }
    try run(["python3", "-B", "-c", """
      import os, pathlib, sys
      folder = pathlib.Path(sys.argv[1])
      noise = os.urandom(1 << 20)
      (folder / 'super.img').write_bytes(noise + bytes(1 << 20) + noise + b'tail')
      (folder / 'userdata.img').write_bytes(bytes(2 << 20))
      """, images.path])
    if let superImage { try superImage.write(to: images.appending(path: "super.img")) }
    let facts = root.appending(path: "source-\(sequence).facts.json")
    let helper = Self.repository.appending(path: "Tests/Fixtures/image_fixture.py")
    try run(["python3", "-B", helper.path, images.path, facts.path, String(1000 + sequence)])
    let folder = root.appending(path: "package-\(sequence)")
    try run([
      "python3", "-B", Self.tool.path, "build", images.path, folder.path, "--key", "key.pem",
      "--sequence", String(sequence), "--version", "test-\(sequence)", "--min-app-version", "1.2",
      "--chunk-mib", "1", "--facts", facts.path, "--replaces-from", "1",
    ])
  }

  func make(_ sequence: Int = 1, superImage: Data? = nil) throws -> Server {
    let folder = root.appending(path: "package-\(sequence)")
    let chunks = folder.appending(path: "chunks")
    if superImage == nil, sequence == 1 || sequence == 2 {
      let bytes = try (sequence == 1 ? Self.first : Self.second).get()
      for directory in [root.appending(path: "source-\(sequence)"), folder, chunks] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      }
      for (path, data) in bytes { try data.write(to: root.appending(path: path)) }
      try run(["python3", "-B", "-c", """
        import runpy, sys
        sign = runpy.run_path(sys.argv[1])["sign"]
        sign(sys.argv[2], sys.argv[2] + ".sig", "key.pem")
        """, Self.tool.path, folder.appending(path: "manifest.json").path])
    } else {
      try build(sequence, superImage: superImage)
    }
    var files = [String: Data]()
    for url in try FileManager.default.contentsOfDirectory(at: chunks, includingPropertiesForKeys: nil) {
      files[url.lastPathComponent] = try Data(contentsOf: url)
    }
    for name in ["manifest.json", "manifest.json.sig"] {
      files[name] = try Data(contentsOf: folder.appending(path: name))
    }
    return Server(files: files)
  }

  func renumber(_ server: Server, to sequence: Int) throws -> Server {
    var copy = server
    copy.requests = Requests()
    let bytes = try #require(server.files["manifest.json"])
    var manifest = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    manifest["sequence"] = sequence
    let updated = try JSONSerialization.data(withJSONObject: manifest)
    copy.files["manifest.json"] = updated
    copy.files["manifest.json.sig"] = try signature(updated)
    return copy
  }

  func store(_ server: Server, at folder: URL? = nil) -> ImageStore {
    var store = ImageStore(
      root: folder ?? storeRoot, keys: [key.publicKey], appVersion: "1.2.0", transport: server)
    store.backoff = { _ in try Task.checkCancellation() }
    return store
  }

  func check(_ store: ImageStore, sequence: Int) throws {
    let release = try #require(try store.installed())
    #expect(release.version == "test-\(sequence)")
    #expect(release.sequence == sequence)
    #expect(release.hashes.count == 9)
    for name in Manifest.names {
      let expected = root.appending(path: "source-\(sequence)").appending(path: name)
      let actual = store.images.appending(path: name)
      #expect(FileManager.default.contentsEqual(atPath: expected.path, andPath: actual.path))
      let hash = SHA256.hash(data: try Data(contentsOf: actual)).hex
      #expect(release.hashes[name] == hash)
    }
  }
}

actor Requests {
  var all = [URLRequest]()
  func record(_ request: URLRequest) { all.append(request) }
  var chunks: [URLRequest] { all.filter { $0.url?.pathExtension == "xz" } }
}

/// Answers every request with one status, or fails it with one connection error.
struct Refusing: ImageTransport {
  var status: Int?
  var code: URLError.Code?
  var requests = Requests()

  func get(
    _ request: URLRequest, response: (HTTPURLResponse) throws -> Int,
    body: (Data) throws -> Void
  ) async throws {
    await requests.record(request)
    if let code { throw URLError(code) }
    let url = try #require(request.url)
    let answer = try #require(status)
    let reply = try #require(HTTPURLResponse(
      url: url, statusCode: answer, httpVersion: nil, headerFields: nil))
    _ = try response(reply)
  }
}

struct Server: ImageTransport {
  var files: [String: Data]
  var requests = Requests()
  var ignoreRange = false
  var pause: AsyncStream<Void>.Continuation?
  var truncate = false
  var disconnect = false
  var interruptFirstDownload = false
  var errorAfterPrefix: URLError?
  var firstChunk: String {
    let json = try! JSONSerialization.jsonObject(with: files["manifest.json"]!) as! [String: Any]
    let files = json["files"] as! [[String: Any]]
    let chunks = files[0]["chunks"] as! [[String: Any]]
    return (chunks[0]["compressedSha256"] as! String) + ".xz"
  }

  func get(
    _ request: URLRequest, response: (HTTPURLResponse) throws -> Int,
    body: (Data) throws -> Void
  ) async throws {
    await requests.record(request)
    let url = try #require(request.url)
    var data = try #require(files[url.lastPathComponent])
    let range = request.value(forHTTPHeaderField: "Range")
    var headers = [String: String]()
    if !ignoreRange, let range, let start = Int(range.dropFirst(6).dropLast()) {
      headers["Content-Range"] = "bytes \(start)-\(data.count - 1)/\(data.count)"
      data = Data(data.dropFirst(start))
    }
    let reply = try #require(HTTPURLResponse(
      url: url, statusCode: headers.isEmpty ? 200 : 206, httpVersion: nil, headerFields: headers))
    _ = try response(reply)
    if url.pathExtension == "xz" {
      if disconnect { throw ImageStoreError.download }
      if let errorAfterPrefix {
        try body(data.prefix(10))
        throw errorAfterPrefix
      }
      if interruptFirstDownload {
        let attempt = await requests.chunks.count
        if attempt == 1 { try body(data.prefix(10)) }
        if attempt <= DownloadRetry.otherTries { throw ImageStoreError.download }
      }
      if let pause {
        try body(data.prefix(10))
        pause.yield(())
        let (wait, finish) = AsyncStream.makeStream(of: Void.self)
        defer { finish.finish() }
        for await _ in wait {}
        try Task.checkCancellation()
      }
      if truncate { data = Data(data.dropLast()) }
    }
    try body(data)
  }
}
