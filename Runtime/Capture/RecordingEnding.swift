import AVFoundation

/// The result of one recording, set once. It holds what finishing needs, so a
/// recorder can be released while the writer is still at work.
///
/// Waiting never ties up a thread of Swift's concurrency pool. A wait there can
/// keep the writer's completion handler from ever running.
final class RecordingEnding: @unchecked Sendable {
  private let writer: AVAssetWriter
  private let notifications: NotificationCenter
  /// Set once, before the recorder is shared.
  var observer: (any NSObjectProtocol)?
  private let group = DispatchGroup()
  /// Written once before `group` empties and only read after that.
  private var result: Result<RecordingSummary, CaptureError>?

  init(writer: AVAssetWriter, notifications: NotificationCenter) {
    self.writer = writer
    self.notifications = notifications
    group.enter()
  }

  func finishWriting(_ summary: RecordingSummary) {
    writer.finishWriting { [self] in
      resolve(
        writer.status == .completed
          ? .success(summary)
          : .failure(.writerFailed(writer.error?.localizedDescription ?? "")))
    }
  }

  /// Must be called exactly once.
  func resolve(_ result: Result<RecordingSummary, CaptureError>) {
    self.result = result
    if let observer { notifications.removeObserver(observer) }
    observer = nil
    group.leave()
  }

  /// Blocks the calling thread until the result is there or `seconds` have
  /// passed. Only for quitting, on the main thread.
  func wait(atMost seconds: TimeInterval) {
    _ = group.wait(timeout: .now() + seconds)
  }

  func value() async throws -> RecordingSummary {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      group.notify(queue: .global(qos: .userInitiated)) { continuation.resume() }
    }
    guard let result else { throw CaptureError.writerFailed("") }
    return try result.get()
  }
}
