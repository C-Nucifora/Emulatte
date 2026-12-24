import AppKit
import QuartzCore

/// Records one window's frames to an `.mp4` file.
///
/// The movie's size is fixed when recording starts. Later frames of another
/// size, after a resize or a rotation, are scaled to fit inside it and centred
/// on black. The picture is never cropped or stretched.
///
/// The movie has a variable frame rate. Each frame keeps its own time and stays
/// on screen until the next one, so a still window costs nothing. `stop` repeats
/// the last picture to carry the movie to the stop time.
///
/// Every method is safe to call from any thread, and none waits for the encoder.
/// `append` copies and may scale the frame on the calling thread, so keep it off
/// the main thread.
///
/// Times are seconds on the `CACurrentMediaTime` clock.
public final class WindowRecorder: Sendable {
  /// Does the work, and outlives the recorder until the file is finished.
  private let movie: MovieFile

  public var url: URL { movie.url }
  /// The movie's size in pixels.
  public var width: Int { movie.width }
  public var height: Int { movie.height }
  /// The result, which can outlive the recorder.
  var ending: RecordingEnding { movie.ending }

  /// Creates the file and starts recording. The movie begins with the first
  /// frame appended, so append the window's current picture straight away.
  ///
  /// - Parameters:
  ///   - url: a file that does not exist yet. See `CaptureName.recordingURL`.
  ///   - width: the movie's width in pixels, rounded up to an even number.
  ///   - height: the movie's height, rounded the same way.
  ///   - onFailure: called once, on a background queue, if writing fails.
  public convenience init(
    url: URL, width: Int, height: Int, options: RecordingOptions = RecordingOptions(),
    onFailure: (@Sendable (CaptureError) -> Void)? = nil
  ) throws {
    try self.init(
      url: url, width: width, height: height, options: options, onFailure: onFailure,
      now: { CACurrentMediaTime() }, notifications: .default, inputGate: { true })
  }

  init(
    url: URL, width: Int, height: Int, options: RecordingOptions,
    onFailure: (@Sendable (CaptureError) -> Void)?,
    now: @escaping @Sendable () -> TimeInterval, notifications: NotificationCenter,
    inputGate: @escaping @Sendable () -> Bool, quitLimit: TimeInterval = MovieFile.quitSeconds
  ) throws {
    movie = try MovieFile(
      url: url, width: width, height: height, options: options, onFailure: onFailure, now: now,
      notifications: notifications, inputGate: inputGate, quitLimit: quitLimit)
  }

  /// Starts finishing the file without waiting for it. Call `stop` to learn
  /// when it is done.
  deinit {
    movie.close()
  }

  /// False once the recording has stopped or failed.
  public var isRecording: Bool { movie.isRecording }
  public var isPaused: Bool { movie.isPaused }
  public var frameCount: Int { movie.frameCount }
  public var droppedFrames: Int { movie.droppedFrames }

  /// Adds the picture that appeared at `time`. Does nothing after the recording
  /// has stopped or failed. While paused the picture is only remembered, so
  /// that `resume` can show what the window looks like by then.
  public func append(_ frame: CaptureFrame, at time: TimeInterval) throws {
    try movie.append(frame, at: time)
  }

  public func pause(at time: TimeInterval? = nil) { movie.pause(at: time) }
  public func resume(at time: TimeInterval? = nil) { movie.resume(at: time) }

  /// Finishes the file. Calling it again returns the same result. Throws
  /// `noFrames`, and removes the file, if nothing was ever appended.
  public func stop(at time: TimeInterval? = nil) async throws -> RecordingSummary {
    movie.close(at: time)
    return try await ending.value()
  }
}
