import AVFoundation
import AppKit
import QuartzCore
import VideoToolbox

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
/// Every method is safe to call from any thread. `append` copies and may scale
/// the frame on the calling thread, so keep it off the main thread.
///
/// Times are seconds on the `CACurrentMediaTime` clock.
public final class WindowRecorder: @unchecked Sendable {
  static let timescale: CMTimeScale = 90_000
  /// How long the closing repeat of the last picture stays up, 1/60 s.
  static let finalFrameTicks: Int64 = 1_500
  private static let retryMilliseconds = 5
  private static let firstFragmentSeconds = 1.0
  private static let fragmentSeconds = 10.0

  public let url: URL
  /// The movie's size in pixels.
  public let width: Int
  public let height: Int

  /// The result, which can outlive the recorder.
  let ending: RecordingEnding
  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private let adaptor: AVAssetWriterInputPixelBufferAdaptor
  private let buffers: FrameBuffers
  private let now: @Sendable () -> TimeInterval
  private let inputGate: @Sendable () -> Bool
  private let onFailure: (@Sendable (CaptureError) -> Void)?

  private let lock = NSLock()
  // Everything below is guarded by `lock`.
  private var origin: TimeInterval?
  private var pauseStart: TimeInterval?
  private var pausedTotal: TimeInterval = 0
  private var pausedPicture: CVPixelBuffer?
  private var pending: (buffer: CVPixelBuffer, ticks: Int64)?
  private var shown: CVPixelBuffer?
  private var lastTicks: Int64 = -1
  private var written = 0
  private var dropped = 0
  private var retrying = false
  /// True once nothing more goes into the movie.
  private var closed = false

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
    inputGate: @escaping @Sendable () -> Bool
  ) throws {
    let edges = 1...CaptureFrame.maximumEdge
    guard edges.contains(width), edges.contains(height), options.bitRate.map({ $0 > 0 }) ?? true
    else { throw CaptureError.invalidSize }
    let width = width + width % 2
    let height = height + height % 2
    if options.requiresHardwareEncoder,
      !Self.hasHardwareEncoder(options.codec, width: width, height: height)
    {
      throw CaptureError.hardwareEncoderUnavailable
    }

    // Set up in locals. A throw before every property is set skips `deinit`,
    // which must never touch a file that this recorder did not create.
    let buffers = try FrameBuffers(width: width, height: height)
    let writer: AVAssetWriter
    do {
      writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    } catch {
      throw CaptureError.writerFailed(error.localizedDescription)
    }
    let settings = Self.settings(options, width: width, height: height)
    guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
      throw CaptureError.invalidSize
    }
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    input.expectsMediaDataInRealTime = true
    input.mediaTimeScale = Self.timescale
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: input, sourcePixelBufferAttributes: nil)
    guard writer.canAdd(input) else { throw CaptureError.invalidSize }
    writer.add(input)
    writer.movieTimeScale = Self.timescale
    // Fragments keep the file playable if the process dies or writing fails.
    writer.initialMovieFragmentInterval = CMTime(
      seconds: Self.firstFragmentSeconds, preferredTimescale: Self.timescale)
    writer.movieFragmentInterval = CMTime(
      seconds: Self.fragmentSeconds, preferredTimescale: Self.timescale)
    guard writer.startWriting() else {
      throw CaptureError.writerFailed(writer.error?.localizedDescription ?? "")
    }
    writer.startSession(atSourceTime: .zero)

    self.url = url
    self.width = width
    self.height = height
    self.writer = writer
    self.input = input
    self.adaptor = adaptor
    self.buffers = buffers
    self.now = now
    self.inputGate = inputGate
    self.onFailure = onFailure
    let ending = RecordingEnding(writer: writer, notifications: notifications)
    self.ending = ending

    // AppKit posts this on the main thread just before the process exits, so
    // the handler blocks until the file is finished. It also waits for a
    // recorder that was released moments ago and is still writing.
    ending.observer = notifications.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: nil
    ) { [weak self, ending] _ in
      if let self { self.close(at: self.now()) }
      ending.wait()
    }
  }

  /// Starts finishing the file without waiting for it. Call `stop` to learn
  /// when it is done.
  deinit {
    close(at: now())
  }

  /// False once the recording has stopped or failed.
  public var isRecording: Bool { lock.withLock { !closed } }
  public var isPaused: Bool { lock.withLock { pauseStart != nil } }
  public var frameCount: Int { lock.withLock { written } }
  public var droppedFrames: Int { lock.withLock { dropped } }

  /// Adds the picture that appeared at `time`. Does nothing after the recording
  /// has stopped or failed. While paused the picture is only remembered, so
  /// that `resume` can show what the window looks like by then.
  public func append(_ frame: CaptureFrame, at time: TimeInterval) throws {
    guard time.isFinite else { throw CaptureError.invalidFrame }
    try lock.withLock {
      guard !closed else { return }
      let buffer = try buffers.buffer(for: frame)
      if pauseStart != nil {
        pausedPicture = buffer
        return
      }
      if origin == nil { origin = time }
      enqueue(buffer, ticks: ticks(at: time))
    }
  }

  public func pause(at time: TimeInterval? = nil) {
    let time = time ?? now()
    lock.withLock {
      guard !closed, pauseStart == nil, time.isFinite else { return }
      pauseStart = time
    }
  }

  public func resume(at time: TimeInterval? = nil) {
    let time = time ?? now()
    lock.withLock {
      guard !closed, let start = pauseStart, time.isFinite else { return }
      pauseStart = nil
      if origin != nil {
        pausedTotal += max(0, time - start)
      } else if pausedPicture != nil {
        origin = time
      }
      if let picture = pausedPicture {
        pausedPicture = nil
        enqueue(picture, ticks: ticks(at: time))
      }
    }
  }

  /// Finishes the file. Calling it again returns the same result. Throws
  /// `noFrames`, and removes the file, if nothing was ever appended.
  public func stop(at time: TimeInterval? = nil) async throws -> RecordingSummary {
    let end = time ?? now()
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      // Closing can wait for the encoder, so it stays off the caller's thread.
      DispatchQueue.global(qos: .userInitiated).async {
        self.close(at: end)
        continuation.resume()
      }
    }
    return try await ending.value()
  }

  /// Seals the movie and asks the writer to finish it. `ending` gets the
  /// result, later if the writer has to write.
  private func close(at time: TimeInterval) {
    lock.withLock {
      guard !closed else { return }
      if origin != nil, pending != nil {
        waitForInput()
        writePending()
        // A failed write has closed the recording already.
        if closed { return }
      }
      closed = true
      seal(at: time.isFinite ? time : now())
      releaseBuffers()
    }
  }

  private func seal(at time: TimeInterval) {
    guard origin != nil else {
      writer.cancelWriting()
      return ending.resolve(.failure(.noFrames))
    }
    guard writer.status == .writing, let shown else {
      return ending.resolve(.failure(writerError))
    }

    let end = max(ticks(at: pauseStart ?? time), lastTicks + Self.finalFrameTicks)
    let repeatTicks = end - Self.finalFrameTicks
    if repeatTicks > lastTicks {
      waitForInput()
      guard adaptor.append(shown, withPresentationTime: Self.time(repeatTicks)) else {
        return ending.resolve(.failure(writerError))
      }
      written += 1
    }
    writer.endSession(atSourceTime: Self.time(end))
    input.markAsFinished()
    ending.finishWriting(
      RecordingSummary(
        url: url, duration: Double(end) / Double(Self.timescale), frameCount: written,
        droppedFrames: dropped))
  }

  /// Only the newest picture waits for the encoder. One that it replaces never
  /// reaches the movie and is counted.
  private func enqueue(_ buffer: CVPixelBuffer, ticks: Int64) {
    if pending != nil { dropped += 1 }
    // The movie always starts with a picture.
    pending = (buffer, written == 0 ? 0 : ticks)
    writePending()
  }

  private func writePending() {
    guard !closed, let next = pending else { return }
    guard writer.status == .writing else { return fail() }
    guard isInputReady else { return scheduleRetry() }
    let ticks = max(next.ticks, lastTicks + 1)
    guard adaptor.append(next.buffer, withPresentationTime: Self.time(ticks)) else {
      return fail()
    }
    pending = nil
    shown = next.buffer
    lastTicks = ticks
    written += 1
  }

  /// A still window sends no further frame to push the waiting one through.
  private func scheduleRetry() {
    guard !retrying else { return }
    retrying = true
    DispatchQueue.global(qos: .userInitiated).asyncAfter(
      deadline: .now() + .milliseconds(Self.retryMilliseconds)
    ) { [weak self] in
      guard let self else { return }
      self.lock.withLock {
        self.retrying = false
        self.writePending()
      }
    }
  }

  private var isInputReady: Bool { inputGate() && input.isReadyForMoreMediaData }

  private func waitForInput() {
    while !isInputReady, writer.status == .writing {
      Thread.sleep(forTimeInterval: Double(Self.retryMilliseconds) / 1_000)
    }
  }

  /// The writer cannot finish a file after an error. The fragments already on
  /// disk stay.
  private func fail() {
    let error = writerError
    closed = true
    ending.resolve(.failure(error))
    releaseBuffers()
    if let onFailure {
      DispatchQueue.global(qos: .userInitiated).async { onFailure(error) }
    }
  }

  private func releaseBuffers() {
    pending = nil
    shown = nil
    pausedPicture = nil
  }

  private var writerError: CaptureError {
    .writerFailed(writer.error?.localizedDescription ?? "")
  }

  private func ticks(at time: TimeInterval) -> Int64 {
    guard let origin else { return 0 }
    return Int64((max(0, time - origin - pausedTotal) * Double(Self.timescale)).rounded())
  }

  private static func time(_ ticks: Int64) -> CMTime {
    CMTime(value: ticks, timescale: timescale)
  }

  private static func settings(
    _ options: RecordingOptions, width: Int, height: Int
  ) -> [String: Any] {
    // Without reordering, samples are written in the order they are shown.
    var compression: [String: Any] = [AVVideoAllowFrameReorderingKey: false]
    if let bitRate = options.bitRate { compression[AVVideoAverageBitRateKey] = bitRate }
    var settings: [String: Any] = [
      AVVideoCodecKey: options.codec == .h264 ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
      AVVideoWidthKey: width,
      AVVideoHeightKey: height,
      AVVideoColorPropertiesKey: [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
      ],
      AVVideoCompressionPropertiesKey: compression,
    ]
    if options.requiresHardwareEncoder {
      settings[AVVideoEncoderSpecificationKey] = hardwareOnly
    }
    return settings
  }

  private static var hardwareOnly: [String: Any] {
    [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]
  }

  /// The asset writer reports a missing encoder only once frames arrive. Ask
  /// VideoToolbox first, so that starting fails instead.
  private static func hasHardwareEncoder(
    _ codec: RecordingOptions.Codec, width: Int, height: Int
  ) -> Bool {
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(
      allocator: nil, width: Int32(width), height: Int32(height),
      codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
      encoderSpecification: hardwareOnly as CFDictionary, imageBufferAttributes: nil,
      compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
      compressionSessionOut: &session)
    guard let session else { return false }
    VTCompressionSessionInvalidate(session)
    return status == noErr
  }
}
