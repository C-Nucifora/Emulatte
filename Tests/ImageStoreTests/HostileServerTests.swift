import Foundation
import Security
import Synchronization
import Testing

@testable import ImageStore

/// Trusts the certificate made for this test by making it an anchor.
private final class TrustTestServer: NSObject, URLSessionTaskDelegate {
  let certificate: Data
  init(_ certificate: Data) { self.certificate = certificate }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    guard let trust = challenge.protectionSpace.serverTrust,
      let anchor = SecCertificateCreateWithData(nil, certificate as CFData),
      SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
      SecTrustEvaluateWithError(trust, nil)
    else { return completionHandler(.cancelAuthenticationChallenge, nil) }
    completionHandler(.useCredential, URLCredential(trust: trust))
  }
}

/// Keeps the connection errors that the session reports. The downloader folds them all into one
/// error, as does a server that closes a stalled connection, so without them the test could not
/// tell a client that gave up from a server that did.
private final class Recording: ImageTransport {
  private let session: ImageSession
  private let seen = Mutex<[URLError.Code]>([])
  var codes: [URLError.Code] { seen.withLock { $0 } }

  init(_ session: URLSession) { self.session = ImageSession(session) }

  func get(
    _ request: URLRequest, response: (HTTPURLResponse) throws -> Int,
    body: (Data) throws -> Void
  ) async throws {
    do {
      try await session.get(request, response: response, body: body)
    } catch let error as URLError {
      seen.withLock { $0.append(error.code) }
      throw error
    }
  }
}

@Suite("Hostile HTTPS server")
struct HostileServerTests {
  @Test func shortDisconnectDeliversTheBufferedBytesOnce() async throws {
    let (stream, sender) = AsyncThrowingStream.makeStream(of: UInt8.self)
    sender.yield(42)
    sender.yield(17)
    sender.finish(throwing: URLError(.networkConnectionLost))
    var received = [Data]()
    await #expect(throws: URLError(.networkConnectionLost)) {
      try await ImageSession.receive(stream, limit: 3) { received.append($0) }
    }
    #expect(received == [Data([42, 17])])
  }

  @Test func aFailedWriteDoesNotReplayTheBuffer() async throws {
    let (stream, sender) = AsyncThrowingStream.makeStream(of: UInt8.self)
    sender.yield(42)
    sender.finish()
    var writes = 0
    await #expect(throws: URLError(.timedOut)) {
      try await ImageSession.receive(stream, limit: 1) { _ in
        writes += 1
        throw URLError(.timedOut)
      }
    }
    #expect(writes == 1)
  }

  @Test(arguments: [1, bufferSize + 1])
  func cancellationStopsBeforeTheNextRead(limit: Int) async {
    struct Bytes: AsyncSequence, AsyncIteratorProtocol {
      func makeAsyncIterator() -> Self { self }
      func next() async throws -> UInt8? {
        if Task.isCancelled { throw ImageStoreError.download }
        return 42
      }
    }
    let task = Task {
      try await ImageSession.receive(Bytes(), limit: limit) { _ in
        withUnsafeCurrentTask { $0?.cancel() }
      }
    }
    await #expect(throws: CancellationError.self) { try await task.value }
  }

  @Test func overflowDeliversOnlyOneExtraByte() async {
    let (stream, sender) = AsyncStream.makeStream(of: UInt8.self)
    for byte in [1, 2, 3, 4] as [UInt8] { sender.yield(byte) }
    sender.finish()
    var received = [Data]()
    await #expect(throws: ImageStoreError.tooLarge) {
      try await ImageSession.receive(stream, limit: 2) { received.append($0) }
    }
    #expect(received == [Data([1, 2]), Data([3])])
  }

  private func startServer(in fixture: Fixture, input: Pipe? = nil) throws -> (Process, Int, Data) {
    try fixture.run([
      "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "tls.pem", "-out",
      "cert.pem", "-subj", "/CN=localhost", "-days", "2", "-addext",
      "subjectAltName=IP:127.0.0.1", "-addext", "extendedKeyUsage=serverAuth",
    ])
    try fixture.run(["openssl", "x509", "-in", "cert.pem", "-outform", "DER", "-out", "cert.der"])
    let certificate = try Data(contentsOf: fixture.root.appending(path: "cert.der"))
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(filePath: "/usr/bin/env")
    process.arguments = ["python3", "-B", "-c", Self.server]
    process.currentDirectoryURL = fixture.root
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
    guard let port = Int(line.trimmingCharacters(in: .whitespacesAndNewlines)) else {
      if process.isRunning { process.terminate() }
      throw ImageStoreError.download
    }
    return (process, port, certificate)
  }

  @Test func interruptedInstallResumesOverHTTPS() async throws {
    let fixture = try Fixture()
    _ = try fixture.make()
    let received = Pipe()
    let (process, port, certificate) = try startServer(in: fixture, input: received)
    defer { process.terminate() }
    let session = URLSession(
      configuration: ImageSession.configuration, delegate: TrustTestServer(certificate),
      delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let url = try #require(URL(string: "https://127.0.0.1:\(port)/package/"))
    let store = ImageStore(
      root: fixture.storeRoot, keys: [fixture.key.publicKey], appVersion: "1.2.0",
      transport: ImageSession(session))
    let offer = try await store.release(at: url)
    // A server that closes immediately can beat URLSession's first delivery.
    // Wait for the store to write the first half of the large chunk before disconnecting.
    let (events, sink) = AsyncStream.makeStream(of: ImageProgress.self)
    let acknowledge = Task {
      defer { try? received.fileHandleForWriting.close() }
      for await event in events where event.step == .downloading && event.bytesDone >= 512 << 10 {
        try received.fileHandleForWriting.write(contentsOf: Data([1]))
        return
      }
    }
    defer { acknowledge.cancel() }
    let installed = try await store.install(from: url, expecting: offer, progress: sink)
    try await acknowledge.value
    #expect(installed == offer)
    try fixture.check(store, sequence: 1)
    // A successful full restart would also produce the right images. Check the wire.
    let reply = try String(contentsOf: fixture.root.appending(path: "resumed"), encoding: .utf8)
    let offset = try #require(Int(reply))
    #expect(offset == 512 << 10)
  }

  // About 8 s, and 35 s with one thread for Swift tasks. Only the stall has a short timeout, 2 s.
  // Slow connecting or slow headers end in that same timeout, and the server closes only after
  // 30 s, so load would have to delay the timeout by 28 s. The other routes keep the app's 60 s.
  @Test(.timeLimit(.minutes(2))) func repliesStayBounded() async throws {
    let fixture = try Fixture()
    let (process, port, certificate) = try startServer(in: fixture)
    defer { process.terminate() }
    let session = URLSession(
      configuration: ImageSession.configuration, delegate: TrustTestServer(certificate),
      delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let configuration = ImageSession.configuration
    configuration.timeoutIntervalForRequest = 2
    let impatient = URLSession(
      configuration: configuration, delegate: TrustTestServer(certificate), delegateQueue: nil)
    defer { impatient.invalidateAndCancel() }
    let cookies = try #require(URL(string: "https://127.0.0.1:\(port)/cookie/x"))
    for _ in 0..<2 {
      var body = Data()
      try await ImageSession(session).get(URLRequest(url: cookies)) { _ in 100 } body: { body += $0 }
      #expect(String(decoding: body, as: UTF8.self) == "none")
    }
    let size = 1 << 20
    let chunk = Manifest.Chunk(
      size: size, compressedSize: size, digest: String(repeating: "0", count: 64))
    // A redirect that leaves HTTPS is not followed, so its 302 status is the answer.
    for (route, expected) in [
      ("http", .download), ("file", .download), ("loop", .download), ("short", .download),
      ("stall", .download), ("html", .damagedChunk), ("gzip", .damagedChunk),
      ("endless", .damagedChunk),
    ] as [(String, ImageStoreError)] {
      // Each try of a stall costs a real timeout, and one shows that it ends. `InstallTests`
      // counts the tries of a timeout without waiting. The other routes get three.
      let longestWait: Duration = route == "stall" ? .zero : .seconds(2)
      let transport = Recording(route == "stall" ? impatient : session)
      let downloader = Downloader(
        base: try #require(URL(string: "https://127.0.0.1:\(port)/\(route)")),
        transport: transport,
        backoff: { if $0 > longestWait { throw ImageStoreError.download } })
      let url = fixture.root.appending(path: route + ".xz")
      await #expect(throws: expected, "\(route)") {
        try await downloader.download(chunk, to: url) { _ in }
      }
      let part = try Data(contentsOf: url.appendingPathExtension("part"))
      #expect(part.count <= size, "\(route)")
      #expect(!FileManager.default.fileExists(atPath: url.path))
      // The client's own timeout, not the close that the server sends later.
      if route == "stall" { #expect(transport.codes == [.timedOut]) }
    }
  }

  private static let server = """
    import gzip, http.server, re, ssl, sys, time
    from pathlib import Path

    # Made before the server listens, so that no request waits for it.
    compressed = gzip.compress(bytes(64 << 20))

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_): pass

        def do_GET(self):
            route = self.path.split("/")[1]
            def reply(status, *headers):
                self.send_response(status)
                for name, value in headers: self.send_header(name, value)
                self.end_headers()
            if route == "package":
                name = self.path[len("/package/"):]
                if not re.fullmatch("manifest[.]json([.]sig)?|chunks/[0-9a-f]{64}[.]xz", name):
                    return self.send_error(404)
                data = (Path("package-1") / name).read_bytes()
                if len(data) <= 512 << 10:
                    reply(200, ("Content-Length", str(len(data))))
                    self.wfile.write(data)
                elif "Range" not in self.headers:
                    # Close the connection halfway through the large super.img chunk.
                    reply(200, ("Content-Length", str(len(data))))
                    self.wfile.write(data[:512 << 10])
                    if sys.stdin.buffer.read(1) == bytes([1]):
                        Path("interrupted").touch()
                    self.close_connection = True
                else:
                    match = re.fullmatch("bytes=([0-9]+)-", self.headers["Range"])
                    if not Path("interrupted").exists() or not match or int(match[1]) != 512 << 10:
                        return self.send_error(416)
                    start = int(match[1])
                    Path("resumed").write_text(str(start))
                    reply(206, ("Content-Range", f"bytes {start}-{len(data)-1}/{len(data)}"),
                          ("Content-Length", str(len(data)-start)))
                    self.wfile.write(data[start:])
            elif route == "cookie":
                seen = (self.headers.get("Cookie") or "none").encode()
                reply(200, ("Set-Cookie", "id=1; Max-Age=9999"), ("Content-Length", str(len(seen))))
                self.wfile.write(seen)
            elif route == "http": reply(302, ("Location", "http://localhost:%d/cookie/x" % port), ("Content-Length", "0"))
            elif route == "file": reply(302, ("Location", "file:///etc/hosts"), ("Content-Length", "0"))
            elif route == "loop": reply(302, ("Location", self.path), ("Content-Length", "0"))
            elif route == "gzip":
                reply(200, ("Content-Encoding", "gzip"), ("Content-Length", str(len(compressed))))
                self.wfile.write(compressed)
            elif route == "endless":
                reply(200)
                while True: self.wfile.write(bytes(1 << 16))
            elif route == "short":
                reply(200, ("Content-Length", "100"))
                self.wfile.write(b"0123456789")
            elif route == "html":
                page = b"<html>error</html>"
                reply(200, ("Content-Type", "text/html"), ("Content-Length", str(len(page))))
                self.wfile.write(page)
            elif route == "stall":
                reply(200, ("Content-Length", "100"))
                time.sleep(30)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    server.handle_error = lambda *_: None
    port = server.server_address[1]
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("cert.pem", "tls.pem")
    server.socket = context.wrap_socket(server.socket, server_side=True)
    print(port, flush=True)
    server.serve_forever()
    """
}
