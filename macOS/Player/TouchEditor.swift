import AppKit
import Carbon.HIToolbox
import PlayerInput

/// Edits which key touches which spot, on top of the running picture.
///
/// Add this above the InputView as its sibling with the same frame, because an
/// InputView takes every click on its own subviews. Make it first responder. It
/// calls `completion` once, with nil on cancel, and leaves its removal to the
/// owner.
@MainActor
final class TouchEditor: NSView {
  /// The display's size in pixels. Spots cannot be placed while it is zero.
  var sourceSize: CGSize {
    didSet {
      guard sourceSize != oldValue else { return }
      if videoRect.isEmpty { drag = nil }
      refresh()
    }
  }

  private enum Selection: Equatable {
    case none
    /// A new spot, in source coordinates, that still needs a key.
    case spot(CGPoint)
    case binding(Int)
  }

  private struct Drag {
    let start: CGPoint
    /// From the marker's center to the pointer, so the marker does not jump.
    let grip: CGVector
    var hasMoved = false
  }

  private let original: [TouchBinding]
  private var bindings: [TouchBinding]
  private var completion: (([TouchBinding]?) -> Void)?
  private var selection = Selection.none
  private var drag: Drag?
  private var conflicts: Set<Int> = []
  private var notice: String?

  private let picture = NSView()
  private var markers: [TouchMarker] = []
  private let bar = EditorBar()
  private let hint = NSTextField(wrappingLabelWithString: "")
  private let remove = NSButton()
  private let clear = NSButton()
  private let move = NSButton()
  private let cancel = NSButton()
  private let save = NSButton()
  private var isBarAtBottom = false

  init(
    frame: NSRect, sourceSize: CGSize, bindings: [TouchBinding],
    completion: @escaping ([TouchBinding]?) -> Void
  ) {
    self.sourceSize = sourceSize
    original = bindings
    self.bindings = bindings.map {
      var binding = $0
      binding.x = Self.unit(binding.x)
      binding.y = Self.unit(binding.y)
      return binding
    }
    self.completion = completion
    super.init(frame: frame)
    appearance = NSAppearance(named: .darkAqua)
    wantsLayer = true
    layer?.masksToBounds = true
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Game controls editor")

    picture.wantsLayer = true
    picture.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.2).cgColor
    addSubview(picture)
    setUpBar()
    refresh()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("TouchEditor needs its bindings and a completion")
  }

  private func setUpBar() {
    bar.material = .hudWindow
    bar.blendingMode = .withinWindow
    bar.state = .active
    bar.wantsLayer = true
    bar.layer?.cornerRadius = 12
    bar.layer?.cornerCurve = .continuous
    bar.layer?.masksToBounds = true
    addSubview(bar)

    hint.font = .systemFont(ofSize: 12, weight: .medium)
    hint.textColor = .labelColor
    hint.alignment = .center
    hint.isSelectable = false
    hint.maximumNumberOfLines = 3
    hint.cell?.truncatesLastVisibleLine = true
    bar.addSubview(hint)

    setUp(remove, "Remove", symbol: "trash", action: #selector(removeSelected(_:)))
    setUp(clear, "Clear All", symbol: "xmark.bin", action: #selector(removeAll(_:)))
    setUp(move, "Move Bar", symbol: "arrow.up.arrow.down", action: #selector(moveBar(_:)))
    setUp(cancel, "Cancel", symbol: "xmark", action: #selector(cancelEditing(_:)))
    setUp(save, "Save", symbol: "checkmark", action: #selector(saveBindings(_:)))
    save.bezelColor = .controlAccentColor
  }

  private func setUp(_ button: NSButton, _ title: String, symbol: String, action: Selector) {
    button.title = title
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
    button.bezelStyle = .push
    button.target = self
    button.action = action
    button.toolTip = title
    button.setAccessibilityLabel(title)
    // The keyboard stays with the editor, which is waiting for a key.
    button.refusesFirstResponder = true
    bar.addSubview(button)
  }

  // MARK: - Geometry

  /// Source coordinates start at the top left, and so do these.
  override var isFlipped: Bool { true }

  /// Where the display appears: aspect fitted and centered, as in InputView.
  private var videoRect: CGRect {
    guard sourceSize.width > 0, sourceSize.height > 0 else { return .zero }
    let scale = min(bounds.width / sourceSize.width, bounds.height / sourceSize.height)
    let size = CGSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
    return CGRect(
      x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
      width: size.width, height: size.height)
  }

  private static func unit(_ value: Double) -> Double {
    value.isFinite ? min(max(value, 0), 1) : 0.5
  }

  private func source(at point: CGPoint) -> CGPoint {
    let video = videoRect
    return CGPoint(
      x: Self.unit((point.x - video.minX) / video.width),
      y: Self.unit((point.y - video.minY) / video.height))
  }

  private func center(ofMarker index: Int) -> CGPoint {
    var spot = CGPoint.zero
    if bindings.indices.contains(index) {
      spot = CGPoint(x: bindings[index].x, y: bindings[index].y)
    } else if case .spot(let new) = selection {
      spot = new
    }
    let video = videoRect
    return CGPoint(x: video.minX + spot.x * video.width, y: video.minY + spot.y * video.height)
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    needsLayout = true
  }

  /// Frames are set by hand because constraints could stop the window from
  /// becoming smaller than the bar.
  override func layout() {
    super.layout()
    picture.frame = videoRect
    for (index, marker) in markers.enumerated() {
      let center = center(ofMarker: index)
      let size = marker.fittingSize
      marker.frame = CGRect(
        x: center.x - size.width / 2, y: center.y - size.height / 2,
        width: size.width, height: size.height)
    }
    layoutBar()
    window?.invalidateCursorRects(for: self)
  }

  private func layoutBar() {
    let margin: CGFloat = 8
    let gap: CGFloat = 6
    let available = max(0, min(440, bounds.width - margin * 2))
    let inner = max(0, available - margin * 2)
    let buttons = [remove, clear, move, cancel, save]

    var widths = buttonWidths(buttons, compact: false)
    if widths.reduce(gap * 4, +) > inner {
      let share = max(0, (inner - gap * 4) / CGFloat(buttons.count))
      widths = buttonWidths(buttons, compact: true).map { min($0, share) }
    }

    let hintLimit = NSSize(width: inner, height: 1000)
    let hintHeight = hint.sizeThatFits(hintLimit).height.rounded(.up)
    let buttonHeight = save.intrinsicContentSize.height
    let height = hintHeight + buttonHeight + gap * 3 + 2
    bar.frame = CGRect(
      x: ((bounds.width - available) / 2).rounded(),
      y: isBarAtBottom ? max(margin, bounds.height - margin - height) : margin,
      width: available, height: height)
    hint.frame = CGRect(x: margin, y: gap + 1, width: inner, height: hintHeight)

    let y = hint.frame.maxY + gap
    var left = margin
    for (button, width) in zip(buttons, widths).prefix(3) {
      button.frame = CGRect(x: left, y: y, width: width, height: buttonHeight)
      left += width + gap
    }
    var right = max(available - margin, left + widths[3] + gap + widths[4])
    for (button, width) in zip(buttons, widths).suffix(2).reversed() {
      button.frame = CGRect(x: right - width, y: y, width: width, height: buttonHeight)
      right -= width + gap
    }
  }

  private func buttonWidths(_ buttons: [NSButton], compact: Bool) -> [CGFloat] {
    buttons.map { button in
      button.imagePosition = compact || button === move ? .imageOnly : .noImage
      return button.intrinsicContentSize.width.rounded(.up)
    }
  }

  // MARK: - Content

  private func refresh() {
    let isWaiting = if case .spot = selection { true } else { false }
    let count = bindings.count + (isWaiting ? 1 : 0)
    while markers.count > count { markers.removeLast().removeFromSuperview() }
    while markers.count < count {
      let marker = TouchMarker()
      markers.append(marker)
      addSubview(marker, positioned: .below, relativeTo: bar)
    }
    let hasPicture = !videoRect.isEmpty
    for (index, marker) in markers.enumerated() {
      marker.isHidden = !hasPicture
      if bindings.indices.contains(index) {
        marker.show(
          bindings[index].label, isSelected: selection == .binding(index),
          hasConflict: conflicts.contains(index))
        marker.onPress = { [weak self] in self?.select(.binding(index)) }
      } else {
        marker.show(nil, isSelected: true, hasConflict: false)
        marker.onPress = nil
      }
    }
    remove.isEnabled = selection != .none
    clear.isEnabled = !bindings.isEmpty
    let text = notice ?? prompt
    if hint.stringValue != text {
      hint.stringValue = text
      if window != nil {
        NSAccessibility.post(
          element: NSApplication.shared, notification: .announcementRequested,
          userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue,
          ])
      }
    }
    needsLayout = true
  }

  private var prompt: String {
    if videoRect.isEmpty { return "Waiting for the Android picture…" }
    switch selection {
    case .none where bindings.isEmpty: return "Click where a key should touch."
    case .none: return "Click a spot to add a key. Click or drag a key to change it."
    case .spot: return "Press a key for this spot, or Esc to drop it."
    case .binding(let index):
      return "Press a new key for \(bindings[index].label), drag it, or press Delete to remove it."
    }
  }

  private func select(_ new: Selection, notice: String? = nil) {
    selection = new
    self.notice = notice
    conflicts = []
    refresh()
  }

  /// Says why a key did nothing, without losing the selection.
  private func refuse(_ reason: String, conflicts: Set<Int> = []) {
    NSSound.beep()
    notice = reason
    self.conflicts = conflicts
    refresh()
  }

  // MARK: - Mouse

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    drag = nil
    let video = videoRect
    guard !video.isEmpty else { return }
    let point = convert(event.locationInWindow, from: nil)
    if let index = marker(at: point) {
      let center = center(ofMarker: index)
      drag = Drag(start: point, grip: CGVector(dx: point.x - center.x, dy: point.y - center.y))
      select(bindings.indices.contains(index) ? .binding(index) : selection)
    } else if video.contains(point) {
      drag = Drag(start: point, grip: .zero)
      select(.spot(source(at: point)))
    } else {
      select(.none)
    }
  }

  override func mouseDragged(with event: NSEvent) {
    guard var drag else { return }
    let point = convert(event.locationInWindow, from: nil)
    // A click that wobbles must not move a key.
    guard drag.hasMoved || hypot(point.x - drag.start.x, point.y - drag.start.y) >= 3 else {
      return
    }
    drag.hasMoved = true
    self.drag = drag
    let spot = source(at: CGPoint(x: point.x - drag.grip.dx, y: point.y - drag.grip.dy))
    switch selection {
    case .none: return
    case .spot: selection = .spot(spot)
    case .binding(let index):
      bindings[index].x = spot.x
      bindings[index].y = spot.y
    }
    // Shows the picture below the bar while a key moves under it.
    bar.alphaValue = 0.35
    needsLayout = true
  }

  override func mouseUp(with event: NSEvent) {
    drag = nil
    bar.alphaValue = 1
  }

  /// The selected marker wins where two overlap, then the one drawn on top.
  private func marker(at point: CGPoint) -> Int? {
    let hits = markers.indices.filter { markers[$0].frame.contains(point) }
    if case .binding(let index) = selection, hits.contains(index) { return index }
    return hits.last
  }

  override func resetCursorRects() {
    let video = videoRect.intersection(bounds)
    if !video.isEmpty { addCursorRect(video, cursor: .crosshair) }
  }

  // MARK: - Keyboard

  override var acceptsFirstResponder: Bool { true }

  override func keyDown(with event: NSEvent) {
    guard !event.modifierFlags.contains(.command) else { return super.keyDown(with: event) }
    // Holding a key must not also act on whatever comes next.
    guard !event.isARepeat, drag == nil else { return }
    let key = Int(event.keyCode)
    if key == kVK_Escape { return escape() }
    switch selection {
    case .none:
      if key == kVK_Return || key == kVK_ANSI_KeypadEnter {
        saveBindings(nil)
      } else {
        refuse("Click a spot or a key first, then press the key to use.")
      }
    case .binding where key == kVK_Delete || key == kVK_ForwardDelete:
      removeSelected(nil)
    case .spot, .binding:
      assign(event.keyCode, label: Self.label(for: event))
    }
  }

  /// InputView touches only for keys that send a key down, and modifiers do
  /// not. Shift-W still picks W, so this explains without a beep.
  override func flagsChanged(with event: NSEvent) {
    guard selection != .none, drag == nil,
      !event.modifierFlags.isDisjoint(with: [.shift, .control, .option])
    else { return }
    notice = "Shift, Control and Option cannot touch a spot. Press another key."
    conflicts = []
    refresh()
  }

  private func escape() {
    if selection != .none {
      select(.none)
    } else if bindings != original {
      refuse("You have unsaved changes. Click Save to keep them or Cancel to discard them.")
    } else {
      finish(nil)
    }
  }

  private func assign(_ keyCode: UInt16, label: String) {
    let own: Int? = if case .binding(let index) = selection { index } else { nil }
    if let other = bindings.indices.first(where: { $0 != own && bindings[$0].keyCode == keyCode }) {
      return refuse("\(label) already has a spot. Press another key.", conflicts: [other])
    }
    switch selection {
    case .none: return
    case .spot(let spot):
      bindings.append(TouchBinding(keyCode: keyCode, label: label, x: spot.x, y: spot.y))
    case .binding(let index):
      bindings[index].keyCode = keyCode
      bindings[index].label = label
    }
    select(.none, notice: "\(label) is set. Click another spot, or save.")
  }

  /// Keys that type nothing visible, or the same character as another key.
  private static let keyNames: [Int: String] = [
    kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete",
    kVK_ForwardDelete: "Fwd Del", kVK_Help: "Help", kVK_ContextualMenu: "Menu",
    kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
    kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "Pg Up", kVK_PageDown: "Pg Dn",
    kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
    kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17",
    kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    kVK_ANSI_Keypad0: "Num 0", kVK_ANSI_Keypad1: "Num 1", kVK_ANSI_Keypad2: "Num 2",
    kVK_ANSI_Keypad3: "Num 3", kVK_ANSI_Keypad4: "Num 4", kVK_ANSI_Keypad5: "Num 5",
    kVK_ANSI_Keypad6: "Num 6", kVK_ANSI_Keypad7: "Num 7", kVK_ANSI_Keypad8: "Num 8",
    kVK_ANSI_Keypad9: "Num 9", kVK_ANSI_KeypadDecimal: "Num .", kVK_ANSI_KeypadPlus: "Num +",
    kVK_ANSI_KeypadMinus: "Num -", kVK_ANSI_KeypadMultiply: "Num *",
    kVK_ANSI_KeypadDivide: "Num /", kVK_ANSI_KeypadEquals: "Num =",
    kVK_ANSI_KeypadEnter: "Enter", kVK_ANSI_KeypadClear: "Clear",
  ]

  private static func label(for event: NSEvent) -> String {
    if let name = keyNames[Int(event.keyCode)] { return name }
    let hidden = CharacterSet.controlCharacters.union(.whitespacesAndNewlines)
    let typed = (event.characters(byApplyingModifiers: []) ?? "").trimmingCharacters(in: hidden)
    // A dead key types nothing by itself.
    return typed.isEmpty ? "Key \(event.keyCode)" : typed.uppercased()
  }

  // MARK: - Actions

  @objc private func removeSelected(_ sender: Any?) {
    if case .binding(let index) = selection { bindings.remove(at: index) }
    select(.none)
  }

  @objc private func removeAll(_ sender: Any?) {
    bindings = []
    select(.none, notice: "All keys removed. Save to keep this, or Cancel to undo it.")
  }

  @objc private func moveBar(_ sender: Any?) {
    isBarAtBottom.toggle()
    needsLayout = true
  }

  @objc private func cancelEditing(_ sender: Any?) { finish(nil) }

  @objc private func saveBindings(_ sender: Any?) {
    // Only bindings that arrived this way can still share a key.
    let sharing = Dictionary(grouping: bindings.indices) { bindings[$0].keyCode }
      .values.filter { $0.count > 1 }.joined()
    guard let first = sharing.min() else { return finish(bindings) }
    select(.none)
    refuse(
      "\(bindings[first].label) has more than one spot. Change or remove the red keys.",
      conflicts: Set(sharing))
  }

  private func finish(_ result: [TouchBinding]?) {
    let completion = completion
    self.completion = nil
    completion?(result)
  }
}

/// Keeps clicks between the buttons from placing a spot.
private final class EditorBar: NSVisualEffectView {
  override var isFlipped: Bool { true }
  override func mouseDown(with event: NSEvent) {}
  override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
}

/// One key on the picture, centered on the point it touches. The editor
/// handles its mouse events.
private final class TouchMarker: NSView {
  var onPress: (() -> Void)?
  /// Nil for a spot that still needs a key.
  private var label: String?
  private var isSelected = false
  private var hasConflict = false

  func show(_ label: String?, isSelected: Bool, hasConflict: Bool) {
    self.label = label
    self.isSelected = isSelected
    self.hasConflict = hasConflict
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(label.map { "\($0) key" } ?? "New spot")
    setAccessibilitySelected(isSelected)
    needsDisplay = true
  }

  private var text: NSAttributedString {
    let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    return NSAttributedString(
      string: label ?? "?", attributes: [.font: font, .foregroundColor: NSColor.white])
  }

  override var fittingSize: NSSize {
    NSSize(width: min(160, max(40, text.size().width.rounded(.up) + 22)), height: 40)
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

  override func accessibilityPerformPress() -> Bool {
    onPress?()
    return onPress != nil
  }

  override func draw(_ dirtyRect: NSRect) {
    let shape = bounds.insetBy(dx: 3, dy: 3)
    let path = NSBezierPath(
      roundedRect: shape, xRadius: shape.height / 2, yRadius: shape.height / 2)
    let tint: NSColor = hasConflict ? .systemRed : .controlAccentColor
    let fill: NSColor =
      isSelected || hasConflict ? tint.withAlphaComponent(0.6) : .black.withAlphaComponent(0.5)
    fill.setFill()
    path.fill()
    // A dark edge under the white one keeps the ring visible on a white picture.
    NSColor.black.withAlphaComponent(0.45).setStroke()
    path.lineWidth = 4
    path.stroke()
    NSColor.white.withAlphaComponent(isSelected ? 1 : 0.8).setStroke()
    path.lineWidth = isSelected ? 2.5 : 1.5
    if label == nil { path.setLineDash([5, 3], count: 2, phase: 0) }
    path.stroke()

    let text = text
    let size = text.size()
    let width = min(size.width, shape.width - 8)
    text.draw(
      with: CGRect(
        x: bounds.midX - width / 2, y: bounds.midY - size.height / 2,
        width: width, height: size.height),
      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
  }
}
