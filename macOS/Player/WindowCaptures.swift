import AppKit
import FrameDisplay
import PlayerCore
import QuartzCore
import WindowCapture

/// Screenshots and recordings of one app window.
///
/// Both need a separate source that Android has already redacted. The
/// window's title bar and the letterbox bars are not part of them. Files go to
/// the Desktop under names like `Maps Screenshot 2026-03-01 at 14.05.09.png`.
@MainActor
final class WindowCaptures {
  enum Destination: Sendable { case pasteboard, file }
  static let unavailable =
    "Android must hide protected content before Emulatte can capture this display."

  private enum Shot: Sendable {
    case png(Data)
    case file(URL)
  }

  private let frames: FrameDisplayView
  private var isClosed = false
  private var copies = PasteboardCopies()
  private let recording = WindowRecording()
  private var recordingSource: (any AndroidRedactedFrames)?
  private var recorder: WindowRecorder?
  /// The app's name, which leads the file names.
  var appName = ""
  /// A recording started or stopped.
  var onChange: (() -> Void)?
  var onError: ((any Error, String) -> Void)?
  /// When the recording started, on the `CACurrentMediaTime` clock, or nil.
  var recordingSince: TimeInterval? { recording.since }

  var isRecording: Bool { recording.request != nil }

  init(frames: FrameDisplayView) {
    self.frames = frames
  }

  /// The Desktop, where macOS puts its own captures by default.
  private nonisolated static var folder: URL {
    FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
      ?? FileManager.default.homeDirectoryForCurrentUser
  }

  // MARK: - Screenshots

  func screenshot(to destination: Destination) {
    guard !isClosed else { return }
    guard let source = frames.captureSource else {
      onError?(PlayerError(Self.unavailable), "Cannot take a screenshot")
      return
    }
    let name = appName
    let copy =
      destination == .pasteboard
      ? copies.begin(changeCount: NSPasteboard.general.changeCount) : nil
    source.lendStill { [weak self, weak source] frame in
      guard let source else { return }
      // On the render queue. Copy the frame and encode it elsewhere.
      let still = frame.map(FrameSnapshot.init)
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        let shot = Result<Shot, any Error> {
          guard let still else { throw PlayerError("There is no picture to capture yet.") }
          return try still.pixels.withUnsafeBytes { buffer -> Shot in
            guard let base = buffer.baseAddress else { throw CaptureError.unreadableFrame }
            let picture = try CaptureFrame(
              pixels: base, width: still.width, height: still.height, bytesPerRow: still.bytesPerRow
            )
            switch destination {
            case .pasteboard: return .png(try Screenshot.pngData(picture))
            case .file: return .file(try Screenshot.save(picture, to: Self.folder, appName: name))
            }
          }
        }
        Task { @MainActor [weak self] in self?.finished(shot, copy: copy, source: source) }
      }
    }
  }

  private func finished(
    _ shot: Result<Shot, any Error>, copy: PasteboardCopies.Request?,
    source: any AndroidRedactedFrames
  ) {
    guard !isClosed, source === frames.captureSource else { return }
    if let copy, !copies.finish(copy, changeCount: NSPasteboard.general.changeCount) { return }
    do {
      guard case .png(let data) = try shot.get(), copy != nil else { return }
      let pasteboard = NSPasteboard.general
      pasteboard.clearContents()
      guard pasteboard.setData(data, forType: .png) else { throw CaptureError.pasteboardRejected }
    } catch {
      onError?(error, "Cannot take a screenshot")
    }
  }

  // MARK: - Recording

  /// `size` is the display's size in pixels, which stays the movie's size.
  func startRecording(size: CGSize) {
    guard !isClosed, size.width >= 1, size.height >= 1 else { return }
    guard let source = frames.captureSource else {
      onError?(PlayerError(Self.unavailable), "Cannot start recording")
      return
    }
    guard let request = recording.begin() else { return }
    let name = appName
    // The first Desktop access can bring up a permission prompt for this
    // launcher. Even checking whether a file exists belongs off the main thread.
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard request.isOpening else { return }
      let url = CaptureName.recordingURL(in: Self.folder, appName: name)
      guard request.isOpening else { return }
      let result = Result {
        try WindowRecorder(
          url: url, width: Int(size.width), height: Int(size.height),
          onFailure: { [weak self] error in
            Task { @MainActor [weak self] in self?.failed(error, request: request) }
          })
      }
      Task { @MainActor [weak self] in
        self?.opened(result, request: request, source: source)
      }
    }
  }

  private func opened(
    _ result: Result<WindowRecorder, any Error>, request: WindowRecording.Request,
    source: any AndroidRedactedFrames
  ) {
    guard recording.request === request else { return }
    guard source === frames.captureSource else { return forget() }
    do {
      let recorder = try result.get()
      guard recording.start(request, at: CACurrentMediaTime()) else { return }
      self.recorder = recorder
      recordingSource = source
      let append: @Sendable (LentFrame, Bool) -> Void = { frame, initial in
        guard request.takeFrame(initial: initial),
          let picture = try? CaptureFrame(
            pixels: frame.pixels, width: frame.width, height: frame.height,
            bytesPerRow: frame.bytesPerRow)
        else { return }
        try? recorder.append(picture, at: frame.time)
      }
      // The source serializes these callbacks on its render queue. A live
      // frame can satisfy the refresh before the initial still arrives.
      source.onFrame = { append($0, false) }
      source.lendStill { frame in
        if let frame { append(frame, true) }
      }
      onChange?()
    } catch {
      forget()
      onError?(error, "Cannot start recording")
    }
  }

  /// Finishes the file in the background. `reveal` shows it in the Finder.
  func stopRecording(reveal: Bool = true) {
    guard isRecording else { return }
    let recorder = recorder
    forget()
    guard let recorder else { return }
    Task { [weak self] in
      do {
        let summary = try await recorder.stop()
        if reveal { NSWorkspace.shared.activateFileViewerSelecting([summary.url]) }
      } catch {
        self?.onError?(error, "Cannot finish the recording")
      }
    }
  }

  /// Android stands still while paused, so that time is left out of the movie.
  func setPaused(_ paused: Bool) {
    let time = CACurrentMediaTime()
    recording.setPaused(paused, at: time)
    if paused { recorder?.pause(at: time) } else { recorder?.resume(at: time) }
    onChange?()
  }

  /// The window is closing. The file is finished without a word. If the app
  /// quits next, the recorder itself holds the quit up until the file is
  /// written, for ten seconds at most.
  func close() {
    isClosed = true
    copies.cancel()
    stopRecording(reveal: false)
  }

  private func failed(_ error: CaptureError, request: WindowRecording.Request) {
    guard recording.request === request else { return }
    forget()
    onError?(error, "The recording stopped")
  }

  private func forget() {
    recording.stop()
    recordingSource?.onFrame = nil
    recordingSource = nil
    recorder = nil
    onChange?()
  }
}
