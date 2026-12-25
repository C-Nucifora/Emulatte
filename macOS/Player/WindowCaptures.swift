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
  private var recordingSource: (any AndroidRedactedFrames)?
  private var recorder: WindowRecorder?
  /// The app's name, which leads the file names.
  var appName = ""
  /// A recording started or stopped.
  var onChange: (() -> Void)?
  var onError: ((any Error, String) -> Void)?
  /// When the recording started, on the `CACurrentMediaTime` clock, or nil.
  private(set) var recordingSince: TimeInterval?

  var isRecording: Bool { recorder != nil }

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
    guard recorder == nil, size.width >= 1, size.height >= 1 else { return }
    guard let source = frames.captureSource else {
      onError?(PlayerError(Self.unavailable), "Cannot start recording")
      return
    }
    do {
      let url = CaptureName.recordingURL(in: Self.folder, appName: appName)
      let recorder = try WindowRecorder(
        url: url, width: Int(size.width), height: Int(size.height),
        onFailure: { [weak self] error in
          Task { @MainActor in self?.failed(error, url: url) }
        })
      let append: @Sendable (LentFrame) -> Void = { frame in
        guard
          let picture = try? CaptureFrame(
            pixels: frame.pixels, width: frame.width, height: frame.height,
            bytesPerRow: frame.bytesPerRow)
        else { return }
        // A frame the writer refuses is left out. A writer that fails says so once.
        try? recorder.append(picture, at: frame.time)
      }
      // The movie begins with the picture the window shows now, then takes each
      // frame as it is drawn. Both run on the render queue, in this order.
      source.lendStill { frame in
        if let frame { append(frame) }
      }
      source.onFrame = append
      recordingSource = source
      self.recorder = recorder
      recordingSince = CACurrentMediaTime()
      onChange?()
    } catch {
      onError?(error, "Cannot start recording")
    }
  }

  /// Finishes the file in the background. `reveal` shows it in the Finder.
  func stopRecording(reveal: Bool = true) {
    guard let recorder else { return }
    forget()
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
    if paused { recorder?.pause() } else { recorder?.resume() }
  }

  /// The window is closing. The file is finished without a word. If the app
  /// quits next, the recorder itself holds the quit up until the file is
  /// written, for ten seconds at most.
  func close() {
    isClosed = true
    copies.cancel()
    stopRecording(reveal: false)
  }

  private func failed(_ error: CaptureError, url: URL) {
    guard recorder?.url == url else { return }
    forget()
    onError?(error, "The recording stopped")
  }

  private func forget() {
    recordingSource?.onFrame = nil
    recordingSource = nil
    recorder = nil
    recordingSince = nil
    onChange?()
  }
}
