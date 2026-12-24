import AppKit
import ColorSync
import PlayerWindows

extension NSScreen {
  fileprivate var placementScreen: WindowScreen {
    let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32
    let uuid = number.flatMap { CGDisplayCreateUUIDFromDisplayID($0)?.takeRetainedValue() }
    let id = uuid.map { CFUUIDCreateString(nil, $0) as String } ?? localizedName
    return WindowScreen(id: id, visible: visibleFrame)
  }
}

@MainActor
final class WindowHost: NSWindow, NSWindowRestoration {
  private var preferenceKey: String?
  private var lockedAspect: CGSize?
  var guestPixels = CGSize.zero
  var resizeState = DisplayResize()

  private var titleHeight: CGFloat { frame.height - contentRect(forFrameRect: frame).height }

  func prepare(for appID: String) {
    let key = "Display." + appID
    identifier = NSUserInterfaceItemIdentifier(key)
    isRestorable = true
    restorationClass = WindowHost.self
    if let data = UserDefaults.standard.data(forKey: key),
      let saved = try? JSONDecoder().decode(WindowPlacement.self, from: data),
      let main = NSScreen.main,
      let restored = saved.restoredFrame(
        screens: NSScreen.screens.map(\.placementScreen), main: main.placementScreen,
        titleHeight: titleHeight)
    {
      setFrame(restored, display: false)
      lockedAspect = saved.lockedAspect
      applyAspect()
    } else if let bundleID = Bundle.main.bundleIdentifier {
      // Pick up the previous launcher's AppKit autosave on the first run.
      setFrameUsingName("Display-" + bundleID)
    }
    preferenceKey = key
  }

  func rememberFrame() {
    guard let preferenceKey, let screen, resizeState.canSaveFrame,
      !styleMask.contains(.fullScreen), !inLiveResize, !isMiniaturized
    else { return }
    let placement = WindowPlacement(
      frame: frame, screen: screen.placementScreen, lockedAspect: lockedAspect)
    if let data = try? JSONEncoder().encode(placement) {
      UserDefaults.standard.set(data, forKey: preferenceKey)
    }
  }

  // AppKit asks before the launcher has a display lease. Give it the same
  // window the launcher creates once the Android session is ready.
  private static var pendingRestore: ((NSWindow?, Error?) -> Void)?

  static func restoreWindow(
    withIdentifier identifier: NSUserInterfaceItemIdentifier, state: NSCoder,
    completionHandler: @escaping (NSWindow?, Error?) -> Void
  ) {
    let info = Bundle.main.infoDictionary
    guard let package = info?["PlayerPackage"] as? String,
      let activity = info?["PlayerActivity"] as? String,
      identifier.rawValue == "Display." + package + "/" + activity, pendingRestore == nil
    else {
      completionHandler(nil, nil)
      return
    }
    pendingRestore = completionHandler
    NotificationCenter.default.addObserver(
      self, selector: #selector(cancelRestoration(_:)),
      name: NSApplication.willTerminateNotification, object: NSApp)
  }

  @objc private static func cancelRestoration(_ notification: Notification) {
    pendingRestore?(nil, nil)
    pendingRestore = nil
  }

  func finishRestoration() -> Bool {
    guard let restore = Self.pendingRestore else { return false }
    Self.pendingRestore = nil
    restore(self, nil)
    return true
  }

  func applyAspect() {
    if resizeState.phase == .windowed, let lockedAspect {
      contentAspectRatio = lockedAspect
    } else {
      // Setting the default increments clears AppKit's aspect constraint.
      contentResizeIncrements = NSSize(width: 1, height: 1)
    }
  }

  @objc func toggleAspectLock(_ sender: Any?) {
    guard resizeState.canSaveFrame, let contentView, !contentView.bounds.isEmpty else { return }
    lockedAspect = lockedAspect == nil ? contentView.bounds.size : nil
    applyAspect()
    rememberFrame()
  }

  func standardFrame(in visible: CGRect) -> CGRect {
    let aspect = guestPixels == .zero ? contentRect(forFrameRect: frame).size : guestPixels
    return WindowGeometry.fit(aspect, in: visible, titleHeight: titleHeight)
  }

  @objc func fitToScreen(_ sender: Any?) {
    guard resizeState.canSaveFrame, let screen else { return }
    setFrame(standardFrame(in: screen.visibleFrame), display: true)
  }

  @objc func actualSize(_ sender: Any?) {
    guard resizeState.canSaveFrame, let screen, guestPixels != .zero else { return }
    let target = WindowGeometry.actualSize(
      guestPixels, scale: backingScaleFactor, frame: frame, visible: screen.visibleFrame,
      titleHeight: titleHeight)
    setFrame(target, display: true)
  }

  override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
    switch item.action {
    case #selector(toggleAspectLock(_:)):
      (item as? NSMenuItem)?.state = lockedAspect == nil ? .off : .on
      return resizeState.canSaveFrame
    case #selector(actualSize(_:)), #selector(fitToScreen(_:)):
      return resizeState.canSaveFrame && guestPixels != .zero
    default:
      return super.validateUserInterfaceItem(item)
    }
  }

  var displayRect: CGRect {
    guard let contentView else { return .zero }
    let bounds = contentView.bounds
    guard resizeState.phase == .fullScreen, let screen else { return bounds }
    let insets = screen.safeAreaInsets
    let safe = CGRect(
      x: screen.frame.minX + insets.left, y: screen.frame.minY + insets.bottom,
      width: screen.frame.width - insets.left - insets.right,
      height: screen.frame.height - insets.top - insets.bottom)
    let localSafe = contentView.convert(convertFromScreen(safe), from: nil)
    return WindowGeometry.fullScreenContent(bounds, safeFrame: localSafe)
  }
}
