import Foundation

public struct RecordingOptions: Sendable, Equatable {
  public enum Codec: Sendable {
    case h264, hevc
  }

  public var codec: Codec
  /// Average bits per second. Nil leaves the rate to the encoder.
  public var bitRate: Int?
  /// When false, VideoToolbox may encode in software.
  public var requiresHardwareEncoder: Bool
  /// Keeps VideoToolbox off the hardware, which all processes on a Mac share.
  /// Only the tests set this.
  var usesSoftwareEncoder = false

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
