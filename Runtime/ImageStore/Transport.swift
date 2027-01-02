import CryptoKit
import Darwin
import Foundation
import RecordIO

/// Call response once to get the expected body limit. Deliver at most one
/// extra byte to signal overflow. Stop if either callback throws.
public protocol ImageTransport: Sendable {
  func get(
    _ request: URLRequest, response: (HTTPURLResponse) throws -> Int,
    body: (Data) throws -> Void
  ) async throws
}

private final class SecureRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(request.url?.scheme == "https" ? request : nil)
  }
}

public struct ImageSession: ImageTransport {
  // The shared session would keep the server's cookies, look up saved logins and
  // cache every response on disk. Nothing in a package needs any of them.
  static var configuration: URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    return configuration
  }

  private static let clean = URLSession(configuration: configuration)
  private let session: URLSession

  public init() { self.init(Self.clean) }

  public init(_ session: URLSession) {
    self.session = session
  }

  public func get(
    _ request: URLRequest, response: (HTTPURLResponse) throws -> Int,
    body: (Data) throws -> Void
  ) async throws {
    let (bytes, reply) = try await session.bytes(for: request, delegate: SecureRedirects())
    defer { bytes.task.cancel() }
    guard let http = reply as? HTTPURLResponse, http.url?.scheme == "https"
    else { throw ImageStoreError.insecureURL }
    try await Self.receive(bytes, limit: response(http), body: body)
  }

  static func receive<Bytes: AsyncSequence>(
    _ bytes: Bytes, limit: Int, body: (Data) throws -> Void
  ) async throws where Bytes.Element == UInt8 {
    var remaining = limit
    guard remaining >= 0 else { throw ImageStoreError.tooLarge }
    var buffer = [UInt8]()
    buffer.reserveCapacity(min(bufferSize, remaining))
    var iterator = bytes.makeAsyncIterator()
    while true {
      try Task.checkCancellation()
      // Once the body reaches its limit, read at most one more byte to detect overflow.
      let target = remaining == 0 ? 1 : min(bufferSize, remaining)
      do {
        while let byte = try await iterator.next() {
          buffer.append(byte)
          if buffer.count == target { break }
        }
      } catch let error as URLError where DownloadRetry.passingCodes.contains(error.code) {
        // Even a connection that drops before one full buffer can advance a
        // range request. Never retry a failed body callback here.
        try Task.checkCancellation()
        if !buffer.isEmpty { try body(Data(buffer)) }
        throw error
      }
      try Task.checkCancellation()
      guard !buffer.isEmpty else { return }
      try body(Data(buffer))
      if remaining == 0 { throw ImageStoreError.tooLarge }
      if buffer.count < target { return }
      remaining -= target
      buffer.removeAll(keepingCapacity: true)
    }
  }
}

struct Downloader: Sendable {
  let base: URL
  let transport: any ImageTransport
  let backoff: @Sendable (Duration) async throws -> Void

  func manifest(keys: [P256.Signing.PublicKey], appVersion: String) async throws -> Manifest {
    guard base.scheme == "https", base.host != nil else { throw ImageStoreError.insecureURL }
    // A release can change between the two requests.
    for attempt in 0...1 {
      let bytes = try await fetch("manifest.json", limit: Manifest.maxBytes)
      let signature = try await fetch("manifest.json.sig", limit: Manifest.maxSignature)
      try Task.checkCancellation()
      do {
        return try Manifest(bytes: bytes, signature: signature, keys: keys, appVersion: appVersion)
      } catch ImageStoreError.badSignature where attempt == 0 {
        continue
      }
    }
    throw ImageStoreError.badSignature
  }

  private func fetch(_ name: String, limit: Int) async throws -> Data {
    try await retry(passingTries: DownloadRetry.otherTries) {
      var data = Data()
      try await get(name, offset: 0) { reply in
        guard reply.statusCode == 200 else { throw Self.refusal(reply.statusCode) }
        guard reply.expectedContentLength <= limit else { throw ImageStoreError.tooLarge }
        return limit
      } body: { bytes in
        try Task.checkCancellation()
        guard bytes.count <= limit - data.count else { throw ImageStoreError.tooLarge }
        data.append(bytes)
      }
      return data
    }
  }

  func download(
    _ chunk: Manifest.Chunk, to url: URL, in folders: InstallFolders? = nil, progress: (Int) -> Void
  ) async throws {
    let fd = folders?.cache.fileDescriptor ?? AT_FDCWD
    let name = folders == nil ? url.path : url.lastPathComponent
    let part = name + ".part"
    try await retry(passingTries: DownloadRetry.chunkTries) {
      try folders?.check()
      let output = try openPartial(part, in: fd)
      defer { try? output.close() }
      let saved = Int(try output.seekToEnd())
      guard saved <= chunk.compressedSize else { throw ImageStoreError.damagedChunk }
      progress(saved)
      var count = saved
      if count < chunk.compressedSize {
        try await get("chunks/" + url.lastPathComponent, offset: count) { reply in
          switch reply.statusCode {
          case 200:
            // The server ignored Range. Overwrite the prefix as data arrives
            // so another disconnect doesn't erase the progress already on disk.
            try output.seek(toOffset: 0)
            count = 0
          case 206:
            let expected = "bytes \(count)-\(chunk.compressedSize - 1)/\(chunk.compressedSize)"
            guard reply.value(forHTTPHeaderField: "Content-Range") == expected else {
              throw ImageStoreError.damagedChunk
            }
          case 416:
            throw ImageStoreError.damagedChunk
          default:
            throw Self.refusal(reply.statusCode)
          }
          return chunk.compressedSize - count
        } body: { bytes in
          try Task.checkCancellation()
          guard bytes.count <= chunk.compressedSize - count else {
            throw ImageStoreError.damagedChunk
          }
          try output.write(contentsOf: bytes)
          count += bytes.count
          if count > saved { progress(count) }
        }
      }
      try Task.checkCancellation()
      guard count == chunk.compressedSize else { throw ImageStoreError.damagedChunk }
      guard try matches(output, size: count, digest: chunk.digest) else {
        throw ImageStoreError.damagedChunk
      }
      try output.synchronize()
      try folders?.check()
      guard renameatx_np(fd, part, fd, name, UInt32(RENAME_EXCL)) == 0 else {
        throw FullDisk.isCause(errno) ? ImageStoreError.diskFull : ImageStoreError.storage
      }
    }
  }

  private func get(
    _ name: String, offset: Int, response: (HTTPURLResponse) throws -> Int,
    body: (Data) throws -> Void
  ) async throws {
    var request = URLRequest(url: base.appending(path: name), cachePolicy: .reloadIgnoringLocalCacheData)
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
    do {
      try await transport.get(request, response: response, body: body)
    } catch let error as URLError {
      try Task.checkCancellation()
      if FullDisk.isCause(of: error) { throw ImageStoreError.diskFull }
      if DownloadRetry.passingCodes.contains(error.code) { throw PassingFailure() }
      throw ImageStoreError.download
    }
  }

  private static func refusal(_ status: Int) -> any Error {
    DownloadRetry.passes(status: status) ? PassingFailure() : ImageStoreError.download
  }

  /// Report exhausted network retries as a download failure. Pass storage errors through.
  private func retry<T>(
    passingTries: Int, _ operation: () async throws -> T
  ) async throws -> T {
    do {
      return try await DownloadRetry.run(
        passingTries: passingTries, backoff: backoff,
        isOther: { $0 as? ImageStoreError == .download }, operation)
    } catch is PassingFailure {
      throw ImageStoreError.download
    }
  }
}
