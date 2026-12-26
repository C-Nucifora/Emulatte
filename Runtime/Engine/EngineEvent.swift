/// Where a display's frames are and how they are laid out.
///
/// Map the memory again for every layout event, even when the generation and
/// name look familiar: both start over when the guest reboots. Opening the name
/// can fail with `ENOENT` if a newer layout has already replaced this one. In
/// that case wait for the next layout event.
public struct EngineFrameLayout: Equatable, Sendable {
  public enum PixelFormat: UInt32, Sendable {
    case bgra = 0
    case rgba = 1
  }

  public let display: Int
  public let generation: UInt32
  public let width: Int
  public let height: Int
  public let bytesPerRow: Int
  public let pixelFormat: PixelFormat
  /// The name to pass to `shm_open`, including the leading slash.
  public let sharedMemoryName: String

  public init(
    display: Int, generation: UInt32, width: Int, height: Int,
    bytesPerRow: Int, pixelFormat: PixelFormat, sharedMemoryName: String
  ) {
    self.display = display
    self.generation = generation
    self.width = width
    self.height = height
    self.bytesPerRow = bytesPerRow
    self.pixelFormat = pixelFormat
    self.sharedMemoryName = sharedMemoryName
  }
}

public enum EngineCamera: String, Codable, Sendable {
  case back, front

  var index: UInt32 { self == .back ? 0 : 1 }
}

/// Only accept the discrete MJPEG modes offered by virtio/media.rs. These
/// dimensions also bound the host's image allocation before capture starts.
public struct EngineCameraFormat: Equatable, Sendable {
  public let width: Int
  public let height: Int
  public let fps: Int

  public init?(width: Int, height: Int, fps: Int) {
    guard fps == 15 || fps == 30 else { return nil }
    switch (width, height) {
    case (640, 480), (1280, 720), (1920, 1080): break
    default: return nil
    }
    self.width = width
    self.height = height
    self.fps = fps
  }

  /// V4L2 sizeimage is smaller than the feed's 16 MiB packet limit.
  public var maximumJPEGBytes: Int { width * height * 3 / 2 }
}

public enum EngineEvent: Equatable, Sendable {
  /// A display has a new layout. It replaces any earlier one.
  case layout(EngineFrameLayout)
  case surfacePool(EngineSurfacePool)
  case surfaceFrame(EngineSurfaceFrame)
  /// A frame is ready in the display's current layout. The sequence starts
  /// at 1 for each layout.
  case frame(display: Int, sequence: UInt64)
  /// The display was unplugged and its shared memory name removed.
  case framesOff(display: Int)
  /// The engine replays each camera's latest state. A nil format means stream off.
  case camera(EngineCamera, EngineCameraFormat?)
  case paused
  /// The guest runs again after standing still for this long.
  case resumed(after: Duration)
  /// The subscription skipped an oversized line and remains connected.
  case replyTooLarge
  /// A line this module does not interpret, such as `gpu active <device>`.
  case other(String)
}

extension EngineEvent {
  init(line: String) throws(EngineError) {
    // The shared memory location comes last and is kept whole.
    let fields = line.split(separator: " ", maxSplits: 7, omittingEmptySubsequences: false)
    let event: EngineEvent? =
      switch fields.first {
      case "surfaces", "surface": Self.surfaceEvent(fields, line: line)
      case "frames": Self.layout(fields)
      case "frame": Self.frame(fields)
      case "frames-off": Self.display(fields, count: 2).map { .framesOff(display: $0) }
      case "camera": Self.cameraEvent(fields)
      case "paused": fields.count == 1 ? .paused : nil
      case "resumed": Self.resumed(fields)
      default: .other(line)
      }
    guard let event else { throw .protocolViolation(line: line) }
    self = event
  }

  private static func display(_ fields: [Substring], count: Int) -> Int? {
    guard fields.count == count, let index = Int(fields[1]),
      EngineCommand.displays.contains(index)
    else { return nil }
    return index
  }

  private static func layout(_ fields: [Substring]) -> EngineEvent? {
    guard let display = display(fields, count: 8),
      let generation = UInt32(fields[2]),
      let width = UInt32(fields[3]), width > 0,
      let height = UInt32(fields[4]), height > 0,
      let bytesPerRow = UInt32(fields[5]), Int(bytesPerRow) >= Int(width) * 4,
      let format = UInt32(fields[6]).flatMap(EngineFrameLayout.PixelFormat.init),
      fields[7].hasPrefix("shm:/"), fields[7].utf8.count > 5, !fields[7].utf8.contains(0)
    else { return nil }
    return .layout(
      EngineFrameLayout(
        display: display, generation: generation, width: Int(width), height: Int(height),
        bytesPerRow: Int(bytesPerRow), pixelFormat: format,
        sharedMemoryName: String(fields[7].dropFirst("shm:".count))))
  }

  private static func frame(_ fields: [Substring]) -> EngineEvent? {
    guard let display = display(fields, count: 3), let sequence = UInt64(fields[2]), sequence > 0
    else {
      return nil
    }
    return .frame(display: display, sequence: sequence)
  }

  private static func cameraEvent(_ fields: [Substring]) -> EngineEvent? {
    guard fields.count == 3 || fields.count == 6,
      fields[1] == "0" || fields[1] == "1"
    else { return nil }
    let camera: EngineCamera = fields[1] == "0" ? .back : .front
    if fields.count == 3 { return fields[2] == "off" ? .camera(camera, nil) : nil }
    guard fields[2] == "on", let width = Int(fields[3]), let height = Int(fields[4]),
      let fps = Int(fields[5]),
      let format = EngineCameraFormat(width: width, height: height, fps: fps)
    else { return nil }
    return .camera(camera, format)
  }

  private static func resumed(_ fields: [Substring]) -> EngineEvent? {
    guard fields.count == 2, let milliseconds = Int64(fields[1]), milliseconds >= 0 else {
      return nil
    }
    return .resumed(after: .milliseconds(milliseconds))
  }
}
