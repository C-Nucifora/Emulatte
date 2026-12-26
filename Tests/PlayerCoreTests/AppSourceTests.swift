#if os(macOS)
  import CryptoKit
  import Foundation
  import Synchronization
  import Testing
  import TestSupport

  @testable import APKInspector
  @testable import PlayerCore

  private let publisher = Data("the publisher's certificate".utf8)
  private let stranger = Data("somebody else's certificate".utf8)
  private let v2: UInt32 = 0x7109_871a
  private let v3: UInt32 = 0xf053_68c0
  private let v31: UInt32 = 0x1b93_ad61
  private let v32: UInt32 = 0x70e1_c89f
  private let padding: UInt32 = 0x4272_6577

  private func source(
    _ url: String = "https://app.test/App.apk", maximumBytes: Int64 = 1 << 20
  ) -> AppSource {
    AppSource(
      url: URL(string: url)!, fileName: "App.apk",
      certificateSHA256: SHA256.hash(data: publisher).map { String(format: "%02x", $0) }.joined(),
      minimumVersionCode: 7, maximumBytes: maximumBytes)
  }

  // MARK: A synthetic signing block

  private func prefixed(_ parts: Data...) -> Data {
    let value = parts.reduce(Data(), +)
    var data = Data()
    data.append32(value.count)
    return data + value
  }

  /// The signers of one scheme. Only the certificates matter to the check.
  private func scheme(_ id: UInt32, _ certificates: [Data]) -> (UInt32, Data) {
    var range = Data()
    if id != v2 {
      range.append32(24)
      range.append32(Int(Int32.max))
    }
    let signers = certificates.map { certificate in
      let signedData = prefixed(Data()) + prefixed(prefixed(certificate)) + range + prefixed(Data())
      return prefixed(prefixed(signedData), range, prefixed(Data()), prefixed(Data("key".utf8)))
    }
    return (id, prefixed(signers.reduce(Data(), +)))
  }

  private func little64(_ value: Int) -> Data {
    var data = Data()
    data.append32(value)
    data.append32(value >> 32)
    return data
  }

  private func signingBlock(_ pairs: [(UInt32, Data)]) -> Data {
    var body = Data()
    for (id, value) in pairs {
      body += little64(value.count + 4)
      body.append32(Int(id))
      body += value
    }
    let size = little64(body.count + 24)
    return size + body + size + Data("APK Sig Block 42".utf8)
  }

  /// Puts a signing block before the central directory of a ZIP without a comment.
  private func inserting(_ block: Data, into apk: Data) -> Data {
    let end = apk.count - 22
    let directory = apk[(end + 16)..<(end + 20)].reversed().reduce(0) { $0 << 8 | Int($1) }
    var record = Data(apk[end...])
    var offset = Data()
    offset.append32(directory + block.count)
    record.replaceSubrange(16..<20, with: offset)
    return Data(apk[..<directory]) + block + Data(apk[directory..<end]) + record
  }

  private func signedAPK(_ pairs: [(UInt32, Data)]) throws -> Data {
    try inserting(signingBlock(pairs), into: makeAPK("org.example.app"))
  }

  private func goodAPK() throws -> Data {
    try signedAPK([scheme(v2, [publisher]), scheme(v3, [publisher]), (padding, Data(count: 64))])
  }

  private func check(_ apk: Data, against pin: AppSource = source()) throws {
    try withFiles([("App.apk", apk)]) { urls in
      try AppSourceSignature.check(urls[0], certificateSHA256: pin.certificateSHA256)
    }
  }

  private func failure(_ reason: AppSourceCheckFailure) -> AppSourceError { .checkFailed(reason) }

  // MARK: Downloads without a network

  private struct FakeTransport: AppSourceTransport {
    let save: @Sendable (URL) async throws -> Void

    func download(
      _ url: URL, to destination: URL, limit: Int64,
      progress: @escaping @Sendable (AppSourceProgress) -> Void
    ) async throws {
      try await save(destination)
    }
  }

  private func serving(_ data: Data) -> AppSourceDownloader {
    AppSourceDownloader(transport: FakeTransport { try data.write(to: $0) })
  }

  private func names(in folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
  }

  /// Answers for app.test so that the URLSession transport runs offline.
  private final class StubProtocol: URLProtocol {
    static let starts = Mutex<[URL: AsyncStream<Void>.Continuation]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
      guard let client, let url = request.url else { return }
      switch url.path {
      case "/offline":
        client.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
      case "/hang":
        // Signal entry without sending a response. URLSession can buffer a partial body.
        let started = Self.starts.withLock { $0.removeValue(forKey: url) }
        started?.yield()
      case "/announced", "/endless":
        // Neither body ever ends, so only the limit can stop these.
        let announced = url.path == "/announced"
        let response = HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: "HTTP/1.1",
          headerFields: announced ? ["Content-Length": "\(Int64(1) << 40)"] : [:])!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // URLSession reports a response only once its first bytes are there.
        for _ in 0..<(announced ? 1 : 8) { client.urlProtocol(self, didLoad: Data(count: 1024)) }
      default:
        let body = Data("body".utf8)
        let response = HTTPURLResponse(
          url: url, statusCode: url.path == "/missing" ? 404 : 200, httpVersion: "HTTP/1.1",
          headerFields: ["Content-Length": "\(body.count)"])!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: body)
        client.urlProtocolDidFinishLoading(self)
      }
    }
  }

  private func stubbedTransport() -> URLSessionAppSourceTransport {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    return URLSessionAppSourceTransport(configuration: configuration)
  }

  @Suite(.timeLimit(.minutes(1)))
  struct AppSourceTests {
    @Test func acceptsThePublishersSignature() throws {
      try check(goodAPK())
      try check(signedAPK([scheme(v2, [publisher])]))
      try check(signedAPK([scheme(v3, [publisher])]))
      try check(signedAPK([scheme(v3, [publisher]), scheme(v31, [publisher])]))
      // The installer can still read a signed package.
      try withFiles([("App.apk", goodAPK())]) { urls in
        let package = try PackageArchive(url: urls[0]).summary.packageName
        #expect(package == "org.example.app")
      }
    }

    @Test func refusesAnyOtherSigner() throws {
      let cases = [
        [scheme(v2, [stranger]), scheme(v3, [stranger])],
        [scheme(v2, [publisher]), scheme(v3, [stranger])],
        [scheme(v2, [stranger]), scheme(v3, [publisher])],
        [scheme(v3, [publisher]), scheme(v31, [stranger])],
        [scheme(v2, [publisher, stranger])],
        // A second block of the same scheme.
        [scheme(v2, [publisher]), scheme(v2, [stranger])],
      ]
      for pairs in cases {
        #expect(throws: failure(.otherSigner)) { try check(signedAPK(pairs)) }
      }
      #expect(throws: failure(.otherSigner)) { try check(goodAPK(), against: .fdroid) }
    }

    @Test func checksEveryOneOfThousandsOfSigners() throws {
      let many = Array(repeating: publisher, count: 2000)
      try check(signedAPK([scheme(v2, many)]))
      #expect(throws: failure(.otherSigner)) {
        try check(signedAPK([scheme(v2, many + [stranger])]))
      }
    }

    @Test func refusesASchemeItCannotCheck() throws {
      let apk = try signedAPK([scheme(v3, [publisher]), scheme(v32, [publisher, stranger])])
      #expect(throws: failure(.unsupportedScheme)) { try check(apk) }
    }

    @Test func refusesAnOversizedBlock() throws {
      #expect(AppSourceSignature.maximumBlockBytes == 16_777_216)
      let signer = scheme(v3, [publisher])
      let limit = Int(AppSourceSignature.maximumBlockBytes)
      // The length and ID in front of the padding take 12 bytes.
      let room = limit - signingBlock([signer]).count - 12
      let largest = signingBlock([signer, (padding, Data(count: room))])
      #expect(largest.count == limit)
      let plain = try makeAPK("org.example.app")
      try check(inserting(largest, into: plain))
      let oversized = signingBlock([signer, (padding, Data(count: room + 1))])
      #expect(throws: failure(.oversizedBlock)) { try check(inserting(oversized, into: plain)) }
    }

    @Test func refusesAMissingSignature() throws {
      let unsigned = try [
        makeAPK("org.example.app"),
        signedAPK([(padding, Data(count: 64))]),
        signedAPK([scheme(v31, [publisher])]),
      ]
      for apk in unsigned {
        #expect(throws: failure(.unsigned)) { try check(apk) }
      }
    }

    @Test func refusesATruncatedFile() throws {
      let apk = try goodAPK()
      for length in [0, 10, 21, apk.count / 2, apk.count - 1] {
        #expect(throws: failure(.damaged)) { try check(Data(apk.prefix(length))) }
      }
    }

    @Test func refusesAMalformedBlock() throws {
      let plain = try makeAPK("org.example.app")
      let good = signingBlock([scheme(v3, [publisher])])

      var sizes = good
      sizes[0] &+= 1
      var pairLength = good
      pairLength[8] &+= 1
      var signersLength = good
      signersLength[20 + 3] = 0x7f
      for block in [sizes, pairLength, signersLength] {
        #expect(throws: failure(.damaged)) { try check(inserting(block, into: plain)) }
      }
      #expect(throws: failure(.damaged)) { try check(signedAPK([scheme(v3, [])])) }
      #expect(throws: failure(.damaged)) { try check(signedAPK([(v2, Data([1, 2]))])) }

      // A ZIP64 locator would send Android to another central directory.
      var zip64 = try goodAPK()
      let locator = zip64.count - 22 - 20
      zip64.replaceSubrange(locator..<(locator + 4), with: [0x50, 0x4b, 0x06, 0x07])
      #expect(throws: failure(.damaged)) { try check(zip64) }
    }

    @Test func keepsOnlyACheckedDownload() async throws {
      try await withTemporaryFolder { root in
        let folder = root.appending(path: "downloads")
        let apk = try goodAPK()
        let file = try await serving(apk).fetch(source(), into: folder) { _ in }
        #expect(try Data(contentsOf: file) == apk)
        #expect(try names(in: folder) == ["App.apk"])

        let other = try signedAPK([scheme(v3, [stranger])])
        await #expect(throws: failure(.otherSigner)) {
          _ = try await serving(other).fetch(source(), into: folder) { _ in }
        }
        // The earlier good file is untouched and the refused one is gone.
        #expect(try Data(contentsOf: file) == apk)
        #expect(try names(in: folder) == ["App.apk"])
      }
    }

    /// Anybody can copy the publisher's signing block. A file without a manifest
    /// opens as a bundle, and Android then sees only the APK inside it.
    @Test func refusesASignedWrapperAroundAnotherAPK() async throws {
      let inner = try signedAPK([scheme(v2, [stranger]), scheme(v3, [stranger])])
      let wrapper = try inserting(
        signingBlock([scheme(v2, [publisher]), scheme(v3, [publisher])]),
        into: zip([ZipFile("base.apk", inner)]))
      try withFiles([("App.apk", wrapper)]) { urls in
        let package = try PackageArchive(url: urls[0])
        #expect(package.summary.packageName == "org.example.app")
        #expect(package.summary.parts.map(\.entryPath) == ["base.apk"])
      }
      try await withTemporaryFolder { folder in
        await #expect(throws: failure(.notAnAPK)) {
          _ = try await serving(wrapper).fetch(source(), into: folder) { _ in }
        }
        let left = try names(in: folder)
        #expect(left.isEmpty)
      }
    }

    @Test func refusesAnOutdatedRelease() async throws {
      #expect(AppSource.fdroid.minimumVersionCode == 2_000_053)
      func apk(_ version: Int?) throws -> Data {
        try inserting(
          signingBlock([scheme(v3, [publisher])]),
          into: makeAPK("org.example.app", version: version))
      }
      try await withTemporaryFolder { folder in
        for version in [nil, 0, 6] {
          let old = try apk(version)
          await #expect(throws: failure(.outdated)) {
            _ = try await serving(old).fetch(source(), into: folder) { _ in }
          }
        }
        let left = try names(in: folder)
        #expect(left.isEmpty)
        for version in [7, 8] {
          _ = try await serving(apk(version)).fetch(source(), into: folder) { _ in }
        }
      }
    }

    @Test func cancelsADownload() async throws {
      try await withTemporaryFolder { folder in
        let (started, signal) = AsyncStream<Void>.makeStream()
        let downloader = AppSourceDownloader(
          transport: FakeTransport { destination in
            try Data("half".utf8).write(to: destination)
            signal.yield()
            try await Task.sleep(for: .seconds(50))
            Issue.record("Cancellation never reached the transport.")
          })
        let download = Task {
          defer { signal.finish() }
          return try await downloader.fetch(source(), into: folder) { _ in }
        }
        var entries = started.makeAsyncIterator()
        try #require(await entries.next() != nil)
        download.cancel()
        await #expect(throws: CancellationError.self) { _ = try await download.value }
        // A `try` inside the macro alone does not make this closure a throwing one.
        let left = try names(in: folder)
        #expect(left.isEmpty)
      }
    }

    @Test func explainsFailures() async throws {
      let cases: [(any Error, AppSourceError)] = [
        (URLError(.notConnectedToInternet), .noNetwork),
        (URLError(.cannotFindHost), .noNetwork),
        (URLError(.serverCertificateUntrusted), .noSecureConnection),
        (URLError(.cannotWriteToFile), .notEnoughSpace),
        (POSIXError(.ENOSPC), .notEnoughSpace),
        (CocoaError(.fileWriteOutOfSpace), .notEnoughSpace),
        (
          NSError(
            domain: NSURLErrorDomain, code: NSURLErrorUnknown,
            userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC) as NSError]),
          .notEnoughSpace
        ),
      ]
      try await withTemporaryFolder { folder in
        for (error, expected) in cases {
          let cause = error as NSError
          let downloader = AppSourceDownloader(transport: FakeTransport { _ in throw cause })
          await #expect(throws: expected) {
            _ = try await downloader.fetch(source(), into: folder) { _ in }
          }
        }
      }
    }

    @Test func downloadsWithURLSession() async throws {
      try await withTemporaryFolder { folder in
        let transport = stubbedTransport()
        let file = folder.appending(path: "file")
        try await transport.download(
          URL(string: "https://app.test/file")!, to: file, limit: 4
        ) { _ in }
        #expect(try Data(contentsOf: file) == Data("body".utf8))

        let downloader = AppSourceDownloader(transport: transport)
        for (path, expected) in [
          ("missing", AppSourceError.server(404)), ("offline", .noNetwork),
        ] {
          await #expect(throws: expected) {
            _ = try await downloader.fetch(source("https://app.test/\(path)"), into: folder) { _ in }
          }
        }
        #expect(try names(in: folder) == ["file"])
      }
    }

    @Test func stopsATransferAtTheLimit() async throws {
      #expect(AppSource.fdroid.maximumBytes == 268_435_456)
      try await withTemporaryFolder { folder in
        let saved = Mutex<Int64>(0)
        let downloader = AppSourceDownloader(transport: stubbedTransport())
        for (path, limit) in [("announced", 4096), ("endless", 4096), ("file", 3)] {
          let large = source("https://app.test/\(path)", maximumBytes: Int64(limit))
          await #expect(throws: AppSourceError.tooLarge) {
            _ = try await downloader.fetch(large, into: folder) { progress in
              saved.withLock { $0 = max($0, progress.received) }
            }
          }
        }
        #expect(saved.withLock { $0 } <= 4096)
        let left = try names(in: folder)
        #expect(left.isEmpty)
      }
    }

    @Test func cancelsAURLSessionDownload() async throws {
      try await withTemporaryFolder { folder in
        let downloader = AppSourceDownloader(transport: stubbedTransport())
        for waitForStart in [false, true] {
          // A late start from the immediately cancelled request must not wake the next one.
          let request = source("https://app.test/hang?\(UUID().uuidString)")
          let (started, signal) = AsyncStream<Void>.makeStream()
          StubProtocol.starts.withLock { $0[request.url] = signal }
          defer { StubProtocol.starts.withLock { $0[request.url] = nil } }
          let download = Task {
            defer { signal.finish() }
            return try await downloader.fetch(request, into: folder) { _ in }
          }
          let result = try await bounded {
            if waitForStart {
              var entries = started.makeAsyncIterator()
              #expect(await entries.next() != nil)
            }
            download.cancel()
            return await download.result
          }
          #expect(throws: CancellationError.self) { _ = try result.get() }
        }
        // The transport alone, cancelled before it starts.
        let early = Task {
          let stalled = AsyncStream<Void> { _ in }
          for await _ in stalled {}
          try await stubbedTransport().download(
            URL(string: "https://app.test/hang")!, to: folder.appending(path: "file"), limit: 4
          ) { _ in }
        }
        early.cancel()
        do {
          try await bounded { try await early.value }
          Issue.record("The cancelled transfer completed.")
        } catch let error as URLError {
          #expect(error.code == .cancelled)
        }
        let left = try names(in: folder)
        #expect(left.isEmpty)
      }
    }

    @Test func theGuestKnowsWhichAppsCameWithAndroid() {
      let bundled = GuestApp(package: "org.example.browser", activity: ".Main", label: "Web", system: true)
      let added = GuestApp(package: "com.android.extra", activity: ".Main", label: "Extra", system: false)
      #expect(!AppSourceLibrary.hasAddedApp([bundled]))
      #expect(AppSourceLibrary.hasAddedApp([bundled, added]))
    }

    @Test func noticesAnAddedAppOnOlderGuests() {
      func app(_ package: String) -> GuestApp {
        GuestApp(package: package, activity: package + ".Main", label: package)
      }
      let builtIn = [
        "com.android.settings", "org.chromium.webview_shell", "com.google.android.gms",
      ].map(app)
      #expect(!AppSourceLibrary.hasAddedApp([]))
      #expect(!AppSourceLibrary.hasAddedApp(builtIn))
      #expect(AppSourceLibrary.hasAddedApp(builtIn + [app("org.fdroid.fdroid")]))
      #expect(AppSourceLibrary.hasAddedApp([app("com.androidx.example")]))
    }
  }
#endif
