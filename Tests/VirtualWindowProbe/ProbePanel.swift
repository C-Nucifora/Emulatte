import AppKit
import PlayerCore
import PlayerInput
import PlayerWindows

struct Picture {
  let id: VirtualWindowID
  let image: CGImage

  init(_ frame: VirtualWindowFrame) throws {
    let info = CGBitmapInfo.byteOrder32Little.union(
      CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
    guard let provider = CGDataProvider(data: frame.bgra as CFData),
      let image = CGImage(
        width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: frame.bytesPerRow, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info,
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { throw ProbeError("Could not display the Android frame.") }
    id = frame.id
    self.image = image
  }
}

@MainActor
final class ProbePanel: NSObject, NSWindowDelegate {
  let number: Int64
  unowned let session: ProbeSession
  private(set) var window: NSWindow?
  private var canvas: Canvas?
  private var settle: Task<Void, Never>?
  private(set) var picture: Picture?
  private(set) var drawn: VirtualWindowID?
  var id: VirtualWindowID?
  var desired = VirtualWindowGeometry(width: 180, height: 320, density: 160)
  var geometry: VirtualWindowGeometry
  var resizing = false
  var closing = false
  var touching = false
  var keys = VirtualKeyPresses()
  var scroll = VirtualScroll()

  init(number: Int64, session: ProbeSession) {
    self.number = number
    self.session = session
    geometry = desired
  }

  var isKey: Bool {
    guard let window else { return false }
    return !closing && window.isKeyWindow && window.isVisible && !window.isMiniaturized
      && window.occlusionState.contains(.visible)
  }

  var content: CGRect {
    guard let image = picture?.image else { return .zero }
    let size = CGSize(width: image.width, height: image.height)
    return WindowGeometry.fit(
      size, in: canvas?.bounds ?? CGRect(origin: .zero, size: size), titleHeight: 0)
  }

  func show(_ title: String) {
    let rect = CGRect(x: 0, y: 0, width: 360, height: 640)
    let window = NSWindow(
      contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.title = title
    window.collectionBehavior = [.fullScreenPrimary]
    window.backgroundColor = .black
    window.isRestorable = false
    let canvas = Canvas(frame: rect)
    canvas.panel = self
    self.window = window
    self.canvas = canvas
    window.contentView = canvas
    window.center()
    if let visible = window.screen?.visibleFrame {
      let others = session.panels.values.compactMap { $0 === self ? nil : $0.window?.frame }
      let frame = window.constrainFrameRect(window.frame, to: window.screen)
      window.setFrame(WindowGeometry.cascaded(frame, among: others, in: visible), display: false)
    }
    window.delegate = self
    window.makeFirstResponder(canvas)
    window.makeKeyAndOrderFront(nil)
    measure()
  }

  func present(_ frame: VirtualWindowFrame) throws {
    picture = try Picture(frame)
    canvas?.needsDisplay = true
  }

  func draw(in context: CGContext, bounds: CGRect) {
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.fill(bounds)
    guard let picture else { return }
    context.draw(picture.image, in: content)
    if drawn != picture.id {
      drawn = picture.id
      session.updateFocus()
    }
  }

  func resetInput() {
    canvas?.resetModifiers()
    scroll.reset()
    touching = false
    keys.reset()
  }

  func blank() {
    resetInput()
    picture = nil
    drawn = nil
    canvas?.needsDisplay = true
  }

  func remove() {
    settle?.cancel()
    blank()
    window?.delegate = nil
    window?.close()
    window = nil
    canvas = nil
  }

  private func measure() {
    guard let canvas, let window, !closing, !canvas.bounds.isEmpty else { return }
    let size = canvas.convertToBacking(canvas.bounds).size
    desired = VirtualWindowGeometry(
      width: Int(size.width.rounded()), height: Int(size.height.rounded()),
      density: Int((160 * window.backingScaleFactor).rounded()))
    session.resize(self)
  }

  func windowDidResize(_ notification: Notification) {
    settle?.cancel()
    guard window?.inLiveResize == false else { return }
    settle = Task { [weak self] in
      try? await Task.sleep(for: DisplayResize.settleDelay)
      if !Task.isCancelled { self?.measure() }
    }
  }

  func windowDidChangeBackingProperties(_ notification: Notification) {
    windowDidResize(notification)
  }

  func windowDidEndLiveResize(_ notification: Notification) { measure() }
  func windowDidBecomeKey(_ notification: Notification) { session.updateFocus() }
  func windowDidResignKey(_ notification: Notification) { session.updateFocus() }
  func windowDidChangeOcclusionState(_ notification: Notification) { session.updateFocus() }
  func windowDidMiniaturize(_ notification: Notification) { session.updateFocus() }
  func windowDidDeminiaturize(_ notification: Notification) { session.updateFocus() }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    session.close(self)
    sender.orderOut(nil)
    return false
  }
}
