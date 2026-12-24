import APKInspector
import Darwin
import Foundation
import Synchronization

public struct AppSourceProgress: Equatable, Sendable {
  public let received: Int64
  /// Nil if the server did not say how big the file is.
  public let total: Int64?

  public init(received: Int64, total: Int64?) {
    self.received = received
    self.total = total
  }
}

public protocol AppSourceTransport: Sendable {
  /// Saves the body of a successful response at `destination`. Cancelling the
  /// task stops the transfer.
  func download(
    _ url: URL, to destination: URL,
    progress: @escaping @Sendable (AppSourceProgress) -> Void
  ) async throws
}

public struct AppSourceDownloader: Sendable {
  private let transport: any AppSourceTransport

  public init(transport: any AppSourceTransport = URLSessionAppSourceTransport()) {
    self.transport = transport
  }

  /// Downloads `source` into `folder` and checks who signed it and how old it is.
  /// The file gets its real name only if it passes, so a returned file has always
  /// been checked.
  public func fetch(
    _ source: AppSource, into folder: URL,
    progress: @escaping @Sendable (AppSourceProgress) -> Void
  ) async throws -> URL {
    do {
      try PlayerPaths.privateDirectory(folder)
      let destination = folder.appending(path: source.fileName)
      let partial = folder.appending(path: "\(UUID().uuidString).partial")
      defer { try? FileManager.default.removeItem(at: partial) }
      try await transport.download(source.url, to: partial, progress: progress)
      try Task.checkCancellation()
      try AppSourceSignature.check(partial, certificateSHA256: source.certificateSHA256)
      let version = try Self.versionOfAPK(partial)
      guard version >= source.minimumVersionCode else {
        throw AppSourceError.checkFailed(.outdated)
      }
      try Task.checkCancellation()
      guard rename(partial.path, destination.path) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      return destination
    } catch {
      if Task.isCancelled { throw CancellationError() }
      throw AppSourceError.explaining(error)
    }
  }
}

extension AppSourceDownloader {
  /// The installer opens a file without a manifest as a bundle and installs the
  /// APKs inside it. Android then never sees the outer file, so the certificate
  /// checked there would say nothing about what gets installed.
  private static func versionOfAPK(_ file: URL) throws -> Int64 {
    guard let package = try? PackageArchive(url: file), package.summary.format == .apk else {
      throw AppSourceError.checkFailed(.notAnAPK)
    }
    return package.summary.versionCode
  }
}

/// Downloads with URLSession, which follows redirects and keeps its own timeouts.
/// The ephemeral configuration stores no cookies or cache.
public struct URLSessionAppSourceTransport: AppSourceTransport {
  private let configuration: URLSessionConfiguration

  public init(configuration: URLSessionConfiguration = .ephemeral) {
    self.configuration = configuration
  }

  public func download(
    _ url: URL, to destination: URL,
    progress: @escaping @Sendable (AppSourceProgress) -> Void
  ) async throws {
    let receiver = Receiver(destination: destination, progress: progress)
    let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let task = session.downloadTask(with: url)
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        receiver.wait(continuation)
        task.resume()
      }
    } onCancel: {
      task.cancel()
    }
  }

  private final class Receiver: NSObject, URLSessionDownloadDelegate {
    private struct State {
      var waiting: CheckedContinuation<Void, any Error>?
      var failure: (any Error)?
      /// Set once. A task cancelled early can finish before anyone waits for it.
      var result: Result<Void, any Error>?
    }

    private let destination: URL
    private let progress: @Sendable (AppSourceProgress) -> Void
    private let state = Mutex(State())

    init(destination: URL, progress: @escaping @Sendable (AppSourceProgress) -> Void) {
      self.destination = destination
      self.progress = progress
    }

    func wait(_ continuation: CheckedContinuation<Void, any Error>) {
      let finished = state.withLock { state in
        if state.result == nil { state.waiting = continuation }
        return state.result
      }
      if let finished { continuation.resume(with: finished) }
    }

    func urlSession(
      _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
      totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
      progress(
        AppSourceProgress(
          received: totalBytesWritten,
          total: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil))
    }

    /// The file at `location` is gone when this returns.
    func urlSession(
      _ session: URLSession, downloadTask: URLSessionDownloadTask,
      didFinishDownloadingTo location: URL
    ) {
      do {
        if let response = downloadTask.response as? HTTPURLResponse, response.statusCode != 200 {
          throw AppSourceError.server(response.statusCode)
        }
        try FileManager.default.moveItem(at: location, to: destination)
      } catch {
        state.withLock { $0.failure = error }
      }
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
    ) {
      let (waiting, result) = state.withLock { state in
        let result: Result<Void, any Error> =
          if let failure = error ?? state.failure { .failure(failure) } else { .success(()) }
        state.result = result
        return (state.waiting.take(), result)
      }
      waiting?.resume(with: result)
    }
  }
}
