import AVFoundation
import AppKit
import VideoToolbox

/// The movie behind a `WindowRecorder`. No method waits for the encoder while
/// it holds the lock, so a slow encoder never holds up the render queue, the
/// main thread or a thread of Swift's concurrency pool.
final class MovieFile: @unchecked Sendable {
  static let timescale: CMTimeScale = 90_000
  /// How long the closing repeat of the last picture stays up, 1/60 s.
  static let finalFrameTicks: Int64 = 1_500
  /// A picture that stays up longer is written again, once an hour. The writer
  /// fails when one sample has to last for half a day.
  static let longestSampleTicks: Int64 = 3_600 * 90_000
  /// How long quitting waits for one recording to finish. After that the file
  /// stays as it is on disk.
  static let quitSeconds: TimeInterval = 10
  private static let retryMilliseconds = 5
  private static let firstFragmentSeconds = 1.0
  private static let fragmentSeconds = 10.0

  let url: URL
  let width: Int
  let height: Int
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
  /// When the movie ends, once somebody has asked for that. Nothing more is
  /// accepted, but the encoder may still have to take the last pictures.
  private var endTime: TimeInterval?
  /// True once nothing more goes into the movie.
  private var closed = false

  init(
    url: URL, width: Int, height: Int, options: RecordingOptions,
    onFailure: (@Sendable (CaptureError) -> Void)?,
    now: @escaping @Sendable () -> TimeInterval, notifications: NotificationCenter,
    inputGate: @escaping @Sendable () -> Bool, quitLimit: TimeInterval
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

    // Set up in locals. A throw must never touch a file that this recorder
    // did not create.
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
    // the handler blocks until the file is finished or the limit is reached. It
    // also waits for a recorder that was released moments ago and is still
    // writing.
    ending.observer = notifications.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: nil
    ) { [weak self, ending] _ in
      let time = now()
      if let self {
        // Off this thread, because an encoder that hangs may hold the lock.
        DispatchQueue.global(qos: .userInitiated).async { self.close(at: time) }
      }
      ending.wait(atMost: quitLimit)
    }
  }

  var isRecording: Bool { lock.withLock { isOpen } }
  var isPaused: Bool { lock.withLock { pauseStart != nil } }
  var frameCount: Int { lock.withLock { written } }
  var droppedFrames: Int { lock.withLock { dropped } }

  private var isOpen: Bool { !closed && endTime == nil }

  func append(_ frame: CaptureFrame, at time: TimeInterval) throws {
    guard time.isFinite else { throw CaptureError.invalidFrame }
    try lock.withLock {
      guard isOpen else { return }
      let buffer = try buffers.buffer(for: frame)
      if pauseStart != nil {
        pausedPicture = buffer
        return
      }
      if origin == nil { origin = time }
      enqueue(buffer, ticks: ticks(at: time))
    }
  }

  func pause(at time: TimeInterval? = nil) {
    let time = time ?? now()
    lock.withLock {
      guard isOpen, pauseStart == nil, time.isFinite else { return }
      pauseStart = time
    }
  }

  func resume(at time: TimeInterval? = nil) {
    let time = time ?? now()
    lock.withLock {
      guard isOpen, let start = pauseStart, time.isFinite else { return }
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

  /// Asks for the end of the movie. `ending` gets the result once the encoder
  /// has taken the last pictures and the writer has finished.
  func close(at time: TimeInterval? = nil) {
    let time = time ?? now()
    lock.withLock {
      guard isOpen else { return }
      endTime = time.isFinite ? time : now()
      advance()
    }
  }

  /// Writes the waiting picture, then ends the movie if that is due. Called
  /// again by the retry until the encoder has taken everything.
  private func advance() {
    writePending()
    guard !closed, pending == nil, let endTime else { return }
    seal(at: endTime)
  }

  private func seal(at time: TimeInterval) {
    guard origin != nil else {
      writer.cancelWriting()
      return finish(.failure(.noFrames))
    }
    // An append raises an exception while the input is not ready, and it never
    // is again after a failure. Check both each time.
    guard writer.status == .writing, let shown else { return finish(.failure(writerError)) }

    let end = max(ticks(at: pauseStart ?? time), lastTicks + Self.finalFrameTicks)
    let repeatTicks = end - Self.finalFrameTicks
    guard fillStill(until: repeatTicks) else { return }
    if repeatTicks > lastTicks {
      guard isInputReady else { return scheduleRetry() }
      guard adaptor.append(shown, withPresentationTime: Self.time(repeatTicks)) else {
        return finish(.failure(writerError))
      }
      written += 1
    }
    writer.endSession(atSourceTime: Self.time(end))
    input.markAsFinished()
    closed = true
    ending.finishWriting(
      RecordingSummary(
        url: url, duration: Double(end) / Double(Self.timescale), frameCount: written,
        droppedFrames: dropped))
    releaseBuffers()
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
    guard fillStill(until: next.ticks) else { return }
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

  /// Repeats the picture on screen while the next one is further away than one
  /// sample may last. False if the encoder is busy, which schedules a retry, or
  /// if writing failed.
  private func fillStill(until ticks: Int64) -> Bool {
    while let shown, ticks - lastTicks > Self.longestSampleTicks {
      guard isInputReady else {
        scheduleRetry()
        return false
      }
      let next = lastTicks + Self.longestSampleTicks
      guard adaptor.append(shown, withPresentationTime: Self.time(next)) else {
        fail()
        return false
      }
      lastTicks = next
      written += 1
    }
    return true
  }

  /// A still window sends no further frame to push the waiting one through.
  /// The retry keeps the movie alive, because its recorder may be gone.
  private func scheduleRetry() {
    guard !retrying else { return }
    retrying = true
    DispatchQueue.global(qos: .userInitiated).asyncAfter(
      deadline: .now() + .milliseconds(Self.retryMilliseconds)
    ) { [self] in
      lock.withLock {
        retrying = false
        advance()
      }
    }
  }

  private var isInputReady: Bool { inputGate() && input.isReadyForMoreMediaData }

  /// The writer cannot finish a file after an error. The fragments already on
  /// disk stay.
  private func fail() {
    let error = writerError
    finish(.failure(error))
    if let onFailure {
      DispatchQueue.global(qos: .userInitiated).async { onFailure(error) }
    }
  }

  private func finish(_ result: Result<RecordingSummary, CaptureError>) {
    closed = true
    ending.resolve(result)
    releaseBuffers()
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
    } else if options.usesSoftwareEncoder {
      settings[AVVideoEncoderSpecificationKey] = [
        kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false
      ]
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
