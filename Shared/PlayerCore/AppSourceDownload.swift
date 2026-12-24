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
  /// task stops the transfer. So does a body of more than `limit` bytes, which
  /// throws `AppSourceError.tooLarge` without waiting for the rest.
  func download(
    _ url: URL, to destination: URL, limit: Int64,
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
      try await transport.download(
        source.url, to: partial, limit: source.maximumBytes, progress: progress)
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
/// The ephemeral configuration stores no cookies. A data task hands over each
/// decoded piece before it reaches the disk, so a compressed body cannot get past
/// the limit.
public struct URLSessionAppSourceTransport: AppSourceTransport {
  private let configuration: URLSessionConfiguration

  public init(configuration: URLSessionConfiguration = .ephemeral) {
    configuration.urlCache = nil
    self.configuration = configuration
  }

  public func download(
    _ url: URL, to destination: URL, limit: Int64,
    progress: @escaping @Sendable (AppSourceProgress) -> Void
  ) async throws {
    let file = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let receiver = Receiver(file: file, limit: limit, progress: progress)
    let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let task = session.dataTask(with: url)
    do {
      // The task has completed by then, so nothing writes any more.
      defer { close(file) }
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          receiver.wait(continuation)
          task.resume()
        }
      } onCancel: {
        task.cancel()
      }
    } catch {
      unlink(destination.path)
      throw error
    }
  }

  private final class Receiver: NSObject, URLSessionDataDelegate {
    private struct State {
      var waiting: CheckedContinuation<Void, any Error>?
      var received: Int64 = 0
      /// Why this side ended the transfer. URLSession only calls it cancelled.
      var failure: (any Error)?
      /// Set once. A task cancelled early can finish before anyone waits for it.
      var result: Result<Void, any Error>?
    }

    private let file: Int32
    private let limit: Int64
    private let progress: @Sendable (AppSourceProgress) -> Void
    private let state = Mutex(State())

    init(
      file: Int32, limit: Int64, progress: @escaping @Sendable (AppSourceProgress) -> Void
    ) {
      self.file = file
      self.limit = limit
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
      _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse
    ) async -> URLSession.ResponseDisposition {
      let failure: AppSourceError
      if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
        failure = .server(status)
      } else if response.expectedContentLength > limit {
        failure = .tooLarge
      } else {
        return .allow
      }
      state.withLock { $0.failure = failure }
      return .cancel
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      let received: Int64? = state.withLock { state in
        guard state.failure == nil else { return nil }
        guard Int64(data.count) <= limit - state.received else {
          state.failure = AppSourceError.tooLarge
          return nil
        }
        do {
          try FileHandle(fileDescriptor: file).write(contentsOf: data)
        } catch {
          state.failure = error
          return nil
        }
        state.received += Int64(data.count)
        return state.received
      }
      guard let received else { return dataTask.cancel() }
      let total = dataTask.countOfBytesExpectedToReceive
      progress(AppSourceProgress(received: received, total: total > 0 ? total : nil))
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
    ) {
      let (waiting, result) = state.withLock { state in
        let result: Result<Void, any Error> =
          if let failure = state.failure ?? error { .failure(failure) } else { .success(()) }
        state.result = result
        return (state.waiting.take(), result)
      }
      waiting?.resume(with: result)
    }
  }
}
