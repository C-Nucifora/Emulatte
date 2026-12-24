import Foundation

public struct RecordingOptions: Sendable, Equatable {
  public enum Codec: Sendable {
    case h264, hevc
  }

  public var codec: Codec
  /// Average bits per second. Nil leaves the rate to the encoder.
  public var bitRate: Int?
  /// When false, VideoToolbox may encode in software. The tests use this on
  /// machines without a hardware encoder.
  public var requiresHardwareEncoder: Bool

  public init(codec: Codec = .h264, bitRate: Int? = nil, requiresHardwareEncoder: Bool = true) {
    self.codec = codec
    self.bitRate = bitRate
    self.requiresHardwareEncoder = requiresHardwareEncoder
  }
}

public struct RecordingSummary: Sendable, Equatable {
  public let url: URL
  /// Length of the movie in seconds, without the paused stretches.
  public let duration: TimeInterval
  /// Samples written. This includes the closing repeat of the last picture and
  /// the hourly repeats of a still one.
  public let frameCount: Int
  /// Frames that back pressure kept out of the movie.
  public let droppedFrames: Int
}
