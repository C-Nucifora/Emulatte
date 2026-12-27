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
  // About 8 s, and 35 s with one thread for Swift tasks. Only the stall has a short timeout, 2 s.
  // Slow connecting or slow headers end in that same timeout, and the server closes only after
  // 30 s, so load would have to delay the timeout by 28 s. The other routes keep the app's 60 s.
  @Test(.timeLimit(.minutes(2))) func repliesStayBounded() async throws {
    let fixture = try Fixture()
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
    process.standardOutput = output
    try process.run()
    defer { process.terminate() }
    let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
    let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))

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
    import gzip, http.server, ssl, sys, time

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
            if route == "cookie":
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
