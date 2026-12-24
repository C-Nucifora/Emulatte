import AVFoundation
import Foundation
import Synchronization
import Testing

@testable import WindowCapture

/// A movie read back with `AVAssetReader`.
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
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let (size, formats) = try await track.load(.naturalSize, .formatDescriptions)
    let duration = try await asset.load(.duration).seconds
    let codec = CMFormatDescriptionGetMediaSubType(try #require(formats.first))

    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(output)
    let decoder = Decoder(reader: reader, output: output)
    // Reading blocks, and the decoder needs threads of its own to get on. A
    // serial queue keeps that off Swift's small concurrency pool.
    let frames: [Frame] = try await withCheckedThrowingContinuation { continuation in
      DispatchQueue(label: "CaptureTests.decode").async {
        continuation.resume(with: Result { try decoder.frames() })
      }
    }
    return Movie(
      width: Int(size.width), height: Int(size.height), duration: duration, codec: codec,
      frames: frames)
  }

  private struct Decoder: @unchecked Sendable {
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput

    func frames() throws -> [Frame] {
      #expect(reader.startReading())
      var frames: [Frame] = []
      while let sample = output.copyNextSampleBuffer() {
        guard let image = CMSampleBufferGetImageBuffer(sample) else { continue }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(image)
        let height = CVPixelBufferGetHeight(image)
        let base = try #require(CVPixelBufferGetBaseAddress(image))
        frames.append(
          Frame(
            time: CMSampleBufferGetPresentationTimeStamp(sample).seconds,
            width: CVPixelBufferGetWidth(image), height: height, bytesPerRow: stride,
            bytes: [UInt8](UnsafeRawBufferPointer(start: base, count: stride * height))))
      }
      #expect(reader.status == .completed)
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

final class Flag: Sendable {
  private let storage: Mutex<Bool>
  init(_ value: Bool) { storage = Mutex(value) }
  var value: Bool {
    get { storage.withLock { $0 } }
    set { storage.withLock { $0 = newValue } }
  }
}

/// Hosted runners are virtual machines and may have no hardware encoder. The
/// tests use hardware when there is one and say so when they fall back.
enum TestEncoder {
  static let hardware: [RecordingOptions.Codec: Bool] = [
    .h264: probe(.h264), .hevc: probe(.hevc),
  ]

  static func options(_ codec: RecordingOptions.Codec = .h264) -> RecordingOptions {
    RecordingOptions(codec: codec, requiresHardwareEncoder: hardware[codec] == true)
  }

  private static func probe(_ codec: RecordingOptions.Codec) -> Bool {
    guard let folder = try? TestFolder() else { return false }
    do {
      _ = try WindowRecorder(
        url: folder.file(), width: 320, height: 240,
        options: RecordingOptions(codec: codec))
      print("CaptureTests: \(codec) uses the hardware encoder")
      return true
    } catch {
      print("CaptureTests: no hardware \(codec) encoder, falling back to software. \(error)")
      return false
    }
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
  /// Appends and waits until the encoder has taken the frame, so that the
  /// speed of the machine cannot turn it into a drop.
  func appendAndSettle(_ pixels: Pixels, at time: TimeInterval) async throws {
    let before = frameCount
    try pixels.withFrame { try append($0, at: time) }
    try await waitForFrames(before + 1)
  }

  func waitForFrames(_ count: Int) async throws {
    let limit = ContinuousClock.now + .seconds(30)
    while frameCount < count, isRecording, ContinuousClock.now < limit {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(frameCount >= count, "the encoder did not take the frame")
  }
}
