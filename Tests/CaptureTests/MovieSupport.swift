import AVFoundation
import Foundation
import Synchronization
import Testing
import TestSupport
import VideoToolbox

@testable import WindowCapture

/// A movie read back sample by sample.
struct Movie {
  struct Frame {
    let time: Double
    let width, height, bytesPerRow: Int
    let bytes: [UInt8]

    func color(_ x: Int, _ y: Int) -> Color {
      let at = y * bytesPerRow + x * 4
      return Color(r: bytes[at + 2], g: bytes[at + 1], b: bytes[at])
    }
  }

  let width, height: Int
  let duration: Double
  let codec: FourCharCode
  let frames: [Frame]

  static func read(_ url: URL) async throws -> Movie {
    try await bounded { try await decode(url) }
  }

  private static func decode(_ url: URL) async throws -> Movie {
    let asset = AVURLAsset(url: url)
    // A thrown error leaves callers free to try an unfinished file again.
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
      throw ReadFailure(step: "Finding a video track", frameCount: 0, cause: nil)
    }
    let (size, formats) = try await track.load(.naturalSize, .formatDescriptions)
    let duration = try await asset.load(.duration).seconds
    let codec = CMFormatDescriptionGetMediaSubType(try #require(formats.first))

    let decoder = Decoder(asset: asset, track: track)
    // Reading blocks. A serial queue keeps that off Swift's small concurrency pool.
    let frames: [Frame] = try await withCheckedThrowingContinuation { continuation in
      DispatchQueue(label: "CaptureTests.decode").async {
        continuation.resume(with: Result { try decoder.frames() })
      }
    }
    return Movie(
      width: Int(size.width), height: Int(size.height), duration: duration, codec: codec,
      frames: frames)
  }

  /// Says why a movie could not be read to its end.
  struct ReadFailure: Error, CustomStringConvertible {
    let step: String
    let frameCount: Int
    let cause: NSError?

    var description: String {
      let underlying = cause?.userInfo[NSUnderlyingErrorKey].map { " because of \($0)" } ?? ""
      let reason = cause.map { "\($0.domain) \($0.code) \($0.localizedDescription)" } ?? "no error"
      return "\(step) failed after \(frameCount) frames: \(reason)\(underlying)"
    }
  }

  /// Decodes in software. All processes on a Mac share its hardware decoder, and
  /// `AVAssetReader` fails on a good movie when too many of them use it at once.
  private struct Decoder: @unchecked Sendable {
    private final class Output: @unchecked Sendable {
      var status: OSStatus = noErr
      var image: CVImageBuffer?
    }

    let asset: AVAsset
    let track: AVAssetTrack

    func frames() throws -> [Frame] {
      var frames: [Frame] = []
      func check(_ step: String, _ status: OSStatus) throws {
        guard status != noErr else { return }
        throw ReadFailure(
          step: step, frameCount: frames.count,
          cause: NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
      }

      let reader = try AVAssetReader(asset: asset)
      // Without output settings the samples come as they are in the file.
      let samples = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
      reader.add(samples)
      reader.startReading()
      var session: VTDecompressionSession?
      defer { if let session { VTDecompressionSessionInvalidate(session) } }
      while let sample = samples.copyNextSampleBuffer() {
        guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
        if session == nil {
          let format = try #require(CMSampleBufferGetFormatDescription(sample))
          let software = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: false
          ]
          let pixels = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
          try check(
            "Opening the decoder",
            VTDecompressionSessionCreate(
              allocator: nil, formatDescription: format,
              decoderSpecification: software as CFDictionary,
              imageBufferAttributes: pixels as CFDictionary, outputCallback: nil,
              decompressionSessionOut: &session))
        }
        let decoder = try #require(session)
        let output = Output()
        let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        let details = "\(CMSampleBufferGetTotalSampleSize(sample)) bytes at \(time)s"
        try check(
          "Submitting \(details)",
          VTDecompressionSessionDecodeFrame(
            decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil
          ) { status, _, image, _, _ in
            output.status = status
            output.image = image
          })
        try check("Waiting for \(details)", VTDecompressionSessionWaitForAsynchronousFrames(decoder))
        try check("Decoder callback for \(details)", output.status)
        let image = try #require(output.image)
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(image)
        let height = CVPixelBufferGetHeight(image)
        let base = try #require(CVPixelBufferGetBaseAddress(image))
        frames.append(
          Frame(
            time: time,
            width: CVPixelBufferGetWidth(image), height: height, bytesPerRow: stride,
            bytes: [UInt8](UnsafeRawBufferPointer(start: base, count: stride * height))))
      }
      guard reader.status == .completed else {
        throw ReadFailure(
          step: "Reading", frameCount: frames.count, cause: reader.error as NSError?)
      }
      return frames
    }
  }

  func expectTimes(_ expected: [Double], sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(frames.count == expected.count, sourceLocation: sourceLocation)
    for (frame, time) in zip(frames, expected) {
      #expect(abs(frame.time - time) < 0.002, sourceLocation: sourceLocation)
    }
  }

  func expectColors(
    _ expected: [Color], sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(frames.count == expected.count, sourceLocation: sourceLocation)
    for (frame, color) in zip(frames, expected) {
      let actual = frame.color(frame.width / 2, frame.height / 2)
      #expect(actual.isClose(to: color), "\(actual)", sourceLocation: sourceLocation)
    }
  }
}

/// Ends a test that hangs. Nothing is measured against it, so a slow machine
/// cannot fail a test that would have finished.
let hangGuard: TimeInterval = 300

final class Flag: Sendable {
  private let storage: Mutex<Bool>
  init(_ value: Bool) { storage = Mutex(value) }
  var value: Bool {
    get { storage.withLock { $0 } }
    set { storage.withLock { $0 = newValue } }
  }
}

/// A Mac has a fixed number of hardware encoder sessions for all its processes,
/// 32 on the hosted runners. The suite alone comes close to that, so the tests
/// encode in software. `recordsOnTheHardwareEncoder` covers the hardware.
enum TestEncoder {
  static func options(_ codec: RecordingOptions.Codec = .h264) -> RecordingOptions {
    var options = RecordingOptions(codec: codec, requiresHardwareEncoder: false)
    options.usesSoftwareEncoder = true
    return options
  }
}

func makeRecorder(
  _ url: URL, width: Int = 320, height: Int = 240,
  options: RecordingOptions = TestEncoder.options(),
  now: @escaping @Sendable () -> TimeInterval = { 1_000 },
  notifications: NotificationCenter = NotificationCenter(),
  inputGate: @escaping @Sendable () -> Bool = { true },
  quitLimit: TimeInterval = MovieFile.quitSeconds
) throws -> WindowRecorder {
  try WindowRecorder(
    url: url, width: width, height: height, options: options, onFailure: nil, now: now,
    notifications: notifications, inputGate: inputGate, quitLimit: quitLimit)
}

extension WindowRecorder {
  func stopAndWait(at time: TimeInterval? = nil) async throws -> RecordingSummary {
    try await bounded { try await self.stop(at: time) }
  }

  /// Appends and waits until the encoder has taken the frame, so that the
  /// speed of the machine cannot turn it into a drop.
  func appendAndSettle(_ pixels: Pixels, at time: TimeInterval) async throws {
    let before = frameCount
    try pixels.withFrame { try append($0, at: time) }
    try await waitForFrames(before + 1)
  }

  func waitForFrames(_ count: Int) async throws {
    let limit = ContinuousClock.now + .seconds(hangGuard)
    while frameCount < count, isRecording, ContinuousClock.now < limit {
      try await Task.sleep(for: .milliseconds(5))
    }
    // A recorder that failed says why.
    if frameCount < count, !isRecording { _ = try await stopAndWait() }
    try #require(frameCount >= count, "the encoder did not take the frame")
  }
}
