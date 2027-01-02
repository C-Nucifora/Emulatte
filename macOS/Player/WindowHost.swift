import AppKit
import ColorSync
import PlayerCore
import PlayerWindows

extension NSScreen {
  fileprivate var placementScreen: WindowScreen {
    let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32
    let uuid = number.flatMap { CGDisplayCreateUUIDFromDisplayID($0)?.takeRetainedValue() }
    let id = uuid.map { CFUUIDCreateString(nil, $0) as String } ?? localizedName
    return WindowScreen(id: id, visible: visibleFrame)
  }
}

private final class DensityField: NSTextField {
  weak var applyButton: NSButton?

  override func textDidChange(_ notification: Notification) {
    super.textDidChange(notification)
    applyButton?.isEnabled = InterfaceSize(dpi: stringValue) != nil
  }
}

@MainActor
final class WindowHost: NSWindow, NSWindowRestoration, NSMenuDelegate {
  private var placementStore: WindowPlacementStore?
  private var lockedAspect: CGSize?
  private var alwaysOnTop = false
  private var placement: WindowPlacement? {
    didSet {
      if let placement, placement != oldValue { placementStore?.save(placement) }
    }
  }
  private(set) var interfaceSize = InterfaceSize.standard
  var reportedDPI: Int?
  private var confirmedSize: InterfaceSize? {
    interfaceSize.confirmed(reportedDPI: reportedDPI, scale: backingScaleFactor)
  }

  var onInterfaceSizeChange: (() -> Void)? {
    didSet { Self.interfaceMenu.isHidden = onInterfaceSizeChange == nil }
  }

  static let interfaceMenu: NSMenuItem = {
    let menu = NSMenu(title: "Interface Size")
    let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
    for size in InterfaceSize.presets {
      menu.addItem(
        withTitle: size.rawValue, action: #selector(WindowHost.chooseInterfaceSize(_:)),
        keyEquivalent: ""
      ).representedObject = size
    }
    menu.addItem(
      withTitle: InterfaceSize.standard.customTitle, action: #selector(WindowHost.customDensity(_:)),
      keyEquivalent: "")
    item.submenu = menu
    item.isHidden = true
    return item
  }()

  static let sizeMenu: NSMenuItem = {
    let item = NSMenuItem(title: "Size", action: nil, keyEquivalent: "")
    let menu = NSMenu(title: item.title)
    for preset in DisplayPreset.windowSizes(landscape: false) {
      menu.addItem(
        withTitle: preset.title, action: #selector(WindowHost.chooseSize(_:)), keyEquivalent: ""
      ).representedObject = preset
    }
    menu.addItem(
      withTitle: "Dimmed sizes don't fit this screen or the locked aspect ratio.",
      action: nil, keyEquivalent: ""
    ).isEnabled = false
    item.submenu = menu
    return item
  }()

  var guestPixels = CGSize.zero
  var resizeState = DisplayResize()
  var rotation = DisplayRotation()
  var canRotateDisplay: (() -> Bool)?

  private var titleHeight: CGFloat { frame.height - contentRect(forFrameRect: frame).height }

  func prepare(for appID: String) {
    guard let bundleID = Bundle.main.bundleIdentifier else { return }
    let store = WindowPlacementStore(
      appID: appID, bundleID: bundleID, support: PlayerPaths.support,
      preservePreference: { value in
        RecoveredSettings.preserve(value, record: "Placement-" + bundleID,
          message: "Emulatte couldn’t read the previous window position.") != nil
      }
    ) { file in
      try RecoveredSettings.moveLargeFile(file, record: "Window-" + bundleID, support: PlayerPaths.support)
    }
    let key = WindowStateKeys.placement(for: appID)
    identifier = NSUserInterfaceItemIdentifier(key)
    isRestorable = true
    disableSnapshotRestoration()
    restorationClass = WindowHost.self
    let saved = store.load()
    alwaysOnTop = saved?.alwaysOnTop ?? false
    interfaceSize = saved?.interfaceSize ?? .standard
    if let saved, let main = NSScreen.main,
      let restored = saved.restoredFrame(
        screens: NSScreen.screens.map(\.placementScreen), main: main.placementScreen,
        titleHeight: titleHeight)
    {
      setFrame(restored, display: false)
      lockedAspect = saved.lockedAspect
      applyAspect()
    } else {
      // Pick up the previous launcher's AppKit autosave on the first run.
      setFrameUsingName(WindowStateKeys.legacyFrame(for: bundleID))
    }
    if let visible = (screen ?? NSScreen.main)?.visibleFrame {
      setFrame(
        WindowGeometry.cascaded(
          frame, among: Self.otherAppFrames(), in: visible, titleHeight: titleHeight,
          alwaysOnTop: alwaysOnTop), display: false)
    }
    placementStore = store
    Self.sizeMenu.submenu?.delegate = self
    rememberFrame()
    applyWindowLevel()
  }

  /// The Android app windows on screen. Each belongs to a process of its own, so
  /// AppKit's cascading never sees them. Window bounds need no permission.
  private static func otherAppFrames() -> [(frame: CGRect, alwaysOnTop: Bool)] {
    let windows =
      CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[CFString: Any]] ?? []
    // Core Graphics counts down from the top of the first screen.
    guard let top = NSScreen.screens.first?.frame.maxY else { return [] }
    return windows.compactMap { window in
      guard let layer = window[kCGWindowLayer] as? Int,
        layer == NSWindow.Level.normal.rawValue || layer == NSWindow.Level.floating.rawValue,
        let pid = window[kCGWindowOwnerPID] as? pid_t, pid != getpid(),
        let app = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
        app.hasPrefix(PlayerPaths.identifier + ".launcher."),
        let bounds = window[kCGWindowBounds] as? NSDictionary,
        let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary)
      else { return nil }
      let rect = CGRect(
        x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
      return (rect, layer == NSWindow.Level.floating.rawValue)
    }
  }

  /// AppKit may never report the end of a drag that sleep interrupts, so ask it for
  /// the current state instead of tracking the notifications.
  func updateLiveResize() { resizeState.live = inLiveResize }

  func rememberFrame() {
    guard placementStore != nil, let screen, resizeState.canSaveFrame,
      !styleMask.contains(.fullScreen), !inLiveResize, !isMiniaturized
    else { return }
    placement = WindowPlacement(
      frame: frame, screen: screen.placementScreen, lockedAspect: lockedAspect,
      interfaceSize: interfaceSize, alwaysOnTop: alwaysOnTop)
  }

  func finishPlacement() -> Task<Void, Never>? {
    updateLiveResize()
    rememberFrame()
    defer { placementStore = nil }
    return placementStore?.finish()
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
      identifier.rawValue.utf8.elementsEqual(WindowStateKeys.placement(for: package + "/" + activity).utf8),
      pendingRestore == nil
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

  private var canToggleAlwaysOnTop: Bool {
    placementStore != nil && resizeState.phase == .windowed && !styleMask.contains(.fullScreen)
  }

  @objc func toggleAlwaysOnTop(_ sender: Any?) {
    guard canToggleAlwaysOnTop else { return }
    alwaysOnTop.toggle()
    applyWindowLevel()
    rememberFrame()
  }

  func applyWindowLevel() {
    guard placementStore != nil else { return }
    // Give AppKit a normal window before it enters full screen or Split View.
    // The saved choice still belongs to the windowed Space.
    if resizeState.phase == .entering {
      if level == .floating { level = .normal }
    } else if canToggleAlwaysOnTop {
      level = alwaysOnTop ? .floating : .normal
    }
  }

  @objc private func chooseInterfaceSize(_ sender: NSMenuItem) {
    guard let size = sender.representedObject as? InterfaceSize else { return }
    applyInterfaceSize(size)
  }

  @objc private func customDensity(_ sender: NSMenuItem) {
    guard onInterfaceSizeChange != nil, attachedSheet == nil else { return }
    let alert = NSAlert()
    let range = InterfaceSize.dpiRange
    alert.messageText = "Custom interface size"
    alert.informativeText = """
      Enter a whole number from \(range.lowerBound) to \(range.upperBound) dpi. \
      Custom density stays fixed when you move this window between screens.
      """
    let field = DensityField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    field.cell?.usesSingleLineMode = true
    field.cell?.isScrollable = true
    field.stringValue = String(interfaceSize.density(scale: backingScaleFactor))
    field.setAccessibilityLabel("Display density in dpi")
    alert.accessoryView = field
    alert.addActions(primary: "Apply")
    field.applyButton = alert.buttons.first
    field.applyButton?.isEnabled = InterfaceSize(dpi: field.stringValue) != nil
    alert.window.initialFirstResponder = field
    alert.beginSheetModal(for: self) { [weak self] response in
      guard response == .alertFirstButtonReturn, let size = InterfaceSize(dpi: field.stringValue)
      else { return }
      self?.applyInterfaceSize(size)
    }
  }

  private func applyInterfaceSize(_ size: InterfaceSize) {
    guard size != interfaceSize, let onInterfaceSizeChange else { return }
    interfaceSize = size
    // In full screen the saved frame still belongs to the windowed Space.
    placement?.interfaceSize = size
    onInterfaceSizeChange()
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    updateLiveResize()
    let content = contentRect(forFrameRect: frame).size
    let sizes = DisplayPreset.windowSizes(landscape: content.width > content.height)
    for (item, preset) in zip(menu.items, sizes) {
      item.title = preset.title
      item.representedObject = preset
      item.state = preset.size == content ? .on : .off
    }
    menu.items.last?.isHidden = sizes.allSatisfy { presetFrame(for: $0) != nil }
  }

  private func presetFrame(for preset: DisplayPreset) -> CGRect? {
    guard !hasFixedDisplay, let screen, resizeState.canSaveFrame,
      !styleMask.contains(.fullScreen), !isMiniaturized
    else { return nil }
    return preset.frame(
      from: frame, in: screen.visibleFrame, titleHeight: titleHeight,
      lockedAspect: lockedAspect, minimum: minSize, maximum: maxSize)
  }

  @objc private func chooseSize(_ sender: NSMenuItem) {
    updateLiveResize()
    guard let preset = sender.representedObject as? DisplayPreset,
      preset.size != contentRect(forFrameRect: frame).size, let target = presetFrame(for: preset)
    else { return }
    setFrame(target, display: true)
  }

  private func turnedFrame() -> CGRect? {
    guard let screen else { return nil }
    return WindowGeometry.turnedFrame(
      frame, in: screen.visibleFrame, titleHeight: titleHeight, lockedAspect: lockedAspect,
      minimum: minSize, maximum: maxSize)
  }

  private var manualTurn: CGRect? {
    guard !hasFixedDisplay, !styleMask.contains(.fullScreen), !isMiniaturized,
      canRotateDisplay?() == true
    else { return nil }
    return turnedFrame()
  }

  @objc func rotateWindow(_ sender: Any?) {
    updateLiveResize()
    guard let target = manualTurn else { return }
    // Let the normal resize path send the mode. A fixed-orientation app can
    // still request one corrective turn through the display watch.
    turn(to: target)
  }

  func followRotation(mode: DisplayMode) -> Bool {
    guard screen != nil else { return false }
    var target: CGRect?
    let turned = rotation.takeTurn(mode: mode, resize: resizeState) {
      target = turnedFrame()
      return target != nil
    }
    // Full screen changes the content inside the tile without moving the window.
    guard turned, let target else { return turned }
    turn(to: target)
    resizeState.stopSettling()
    return true
  }

  private func turn(to target: CGRect) {
    if let aspect = lockedAspect {
      lockedAspect = CGSize(width: aspect.height, height: aspect.width)
      applyAspect()
    }
    setFrame(target, display: true)
  }

  @objc func toggleAspectLock(_ sender: Any?) {
    guard resizeState.canSaveFrame, let contentView, !contentView.bounds.isEmpty else { return }
    lockedAspect = lockedAspect == nil ? contentView.bounds.size : nil
    applyAspect()
    rememberFrame()
  }

  func standardFrame(in visible: CGRect) -> CGRect {
    let shown = guestPixels == .zero ? contentRect(forFrameRect: frame).size : guestPixels
    return WindowGeometry.fit(lockedAspect ?? shown, in: visible, titleHeight: titleHeight)
  }

  @objc func fitToScreen(_ sender: Any?) {
    guard resizeState.canSaveFrame, let screen else { return }
    setFrame(standardFrame(in: screen.visibleFrame), display: true)
  }

  /// Android matches an app's display to its window, so an app is always at its
  /// actual size. Only Android System keeps a size of its own.
  private var hasFixedDisplay: Bool { placementStore == nil }

  @objc func actualSize(_ sender: Any?) {
    guard hasFixedDisplay, resizeState.canSaveFrame, let screen, guestPixels != .zero
    else { return }
    let target = WindowGeometry.actualSize(
      guestPixels, scale: backingScaleFactor, frame: frame, visible: screen.visibleFrame,
      titleHeight: titleHeight)
    setFrame(target, display: true)
  }

  override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
    updateLiveResize()
    switch item.action {
    case #selector(chooseSize(_:)):
      guard let preset = (item as? NSMenuItem)?.representedObject as? DisplayPreset else { return false }
      return presetFrame(for: preset) != nil
    case #selector(customDensity(_:)):
      guard let menuItem = item as? NSMenuItem else { return false }
      menuItem.title = interfaceSize.customTitle
      menuItem.state = confirmedSize?.isCustom == true ? .on : .off
      return onInterfaceSizeChange != nil && attachedSheet == nil
    case #selector(chooseInterfaceSize(_:)):
      guard let menuItem = item as? NSMenuItem, let size = menuItem.representedObject as? InterfaceSize
      else { return false }
      menuItem.state = size == confirmedSize ? .on : .off
      return onInterfaceSizeChange != nil
    case #selector(toggleAspectLock(_:)):
      (item as? NSMenuItem)?.state = lockedAspect == nil ? .off : .on
      return resizeState.canSaveFrame
    case #selector(rotateWindow(_:)):
      return manualTurn != nil
    case #selector(toggleAlwaysOnTop(_:)):
      (item as? NSMenuItem)?.state = alwaysOnTop ? .on : .off
      return canToggleAlwaysOnTop
    case #selector(actualSize(_:)):
      return hasFixedDisplay && resizeState.canSaveFrame && guestPixels != .zero
    case #selector(fitToScreen(_:)):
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
    let tile = WindowGeometry.fullScreenContent(bounds, safeFrame: localSafe)
    return WindowGeometry.orientedContent(tile, landscape: rotation.fullScreenLandscape)
  }
}
