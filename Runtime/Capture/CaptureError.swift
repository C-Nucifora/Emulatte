import Foundation

public enum CaptureError: Error, Equatable, LocalizedError {
  case invalidFrame
  case invalidSize
  case unreadableFrame
  case imageEncodingFailed
  case pasteboardRejected
  case hardwareEncoderUnavailable
  case writerFailed(String)
  case noFrames

  public var errorDescription: String? {
    switch self {
    case .invalidFrame: "The frame is not a single BGRA image that can be captured."
    case .invalidSize: "The movie size is not valid."
    case .unreadableFrame: "The frame's memory could not be read."
    case .imageEncodingFailed: "The screenshot could not be encoded."
    case .pasteboardRejected: "The screenshot could not be put on the pasteboard."
    case .hardwareEncoderUnavailable: "This Mac has no hardware encoder for a movie of this size."
    case .writerFailed(let reason): "The recording could not be written. \(reason)"
    case .noFrames: "The recording stopped before it received a frame."
    }
  }
}
