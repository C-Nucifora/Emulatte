import AppKit
import Carbon.HIToolbox
import CoreGraphics
import GameControls
import SwiftUI

/// A sibling of InputView. The only thing we need from the display is the
/// rectangle occupied by its picture, in the content view's coordinates.
@MainActor
final class ControlsPlacementView: NSView, NSMenuItemValidation {
  let model: ControlsEditorModel
  private let canvas: NSHostingView<ControlsEditorCanvas>
  private let done = NSButton(title: "Done", target: nil, action: nil)
  private let moveBar = NSButton(title: "", target: nil, action: nil)
  private let bar = NSStackView()
  private var barEdge: NSLayoutConstraint?
  private let finish: () -> Void
  private var drag: (target: PlacementTarget, origin: CGPoint)?

  var announce: @MainActor (NSView, String) -> Void = { view, message in
    NSAccessibility.post(
      element: view.window ?? view, notification: .announcementRequested,
      userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
  }

  init(model: ControlsEditorModel, finish: @escaping () -> Void) {
    self.model = model
    self.finish = finish
    canvas = NSHostingView(rootView: ControlsEditorCanvas(model: model, live: true))
    super.init(frame: .zero)
    wantsLayer = true
    autoresizingMask = [.width, .height]
    canvas.sizingOptions = []
    canvas.autoresizingMask = []
    canvas.safeAreaRegions = []
    addSubview(canvas)

    let title = NSTextField(labelWithString: "Editing Game Controls")
    title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
    title.textColor = .white
    title.lineBreakMode = .byTruncatingTail
    title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    done.target = self
    done.action = #selector(leave)
    done.refusesFirstResponder = true
    done.setAccessibilityLabel("Done editing game controls")
    moveBar.target = self
    moveBar.action = #selector(moveEditingBar)
    moveBar.refusesFirstResponder = true
    moveBar.imagePosition = .imageOnly
    moveBar.bezelStyle = .push
    bar.addArrangedSubview(title)
    bar.addArrangedSubview(done)
    bar.addArrangedSubview(moveBar)
    bar.orientation = .horizontal
    bar.toolTip = "Press Tab to select a handle, then use the arrow keys to move it."
    bar.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 6)
    bar.wantsLayer = true
    bar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
    bar.layer?.cornerRadius = 10
    bar.translatesAutoresizingMaskIntoConstraints = false
    addSubview(bar)
    placeBar(atTop: true)
    NSLayoutConstraint.activate([
      bar.centerXAnchor.constraint(equalTo: centerXAnchor),
      bar.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -12),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  @objc private func moveEditingBar() {
    placeBar(atTop: barEdge?.firstAttribute == .bottom)
  }

  private func placeBar(atTop: Bool) {
    barEdge?.isActive = false
    barEdge =
      atTop
      ? bar.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 8)
      : bar.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -8)
    barEdge?.isActive = true
    let label = atTop ? "Move Editing Bar to Bottom" : "Move Editing Bar to Top"
    moveBar.image = NSImage(
      systemSymbolName: atTop ? "arrow.down" : "arrow.up",
      accessibilityDescription: label)
    moveBar.setAccessibilityLabel(label)
    moveBar.toolTip = label
  }

  func align(to picture: CGRect, displaySize: CGSize? = nil) {
    let aspect = model.aspect
    model.followPicture(displaySize ?? picture.size, displayed: picture.size)
    guard canvas.frame != picture || model.aspect != aspect else { return }
    endDrag()
    canvas.frame = picture
  }

  private var layoutGeometry: ControlPlacement {
    ControlPlacement(size: canvas.frame.size, aspect: model.aspect)
  }

  override var acceptsFirstResponder: Bool { true }

  // Keep all buttons, the margins and unbound input out of the guest.
  // The SwiftUI markers expose their own accessibility actions.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let hit = super.hitTest(point) else { return nil }
    for button in [done, moveBar] where hit === button || hit.isDescendant(of: button) {
      return hit
    }
    return self
  }

  private func location(_ event: NSEvent) -> CGPoint {
    let point = convert(event.locationInWindow, from: nil)
    return CGPoint(x: point.x - canvas.frame.minX, y: canvas.frame.maxY - point.y)
  }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    endDrag()
    guard model.document.pending == nil else { return }
    let point = location(event)
    let hit = layoutGeometry.hitTest(point, in: model.draft, sizes: model.markerSizes)
    model.select(hit)
    if let hit { drag = (hit, point) }
  }

  override func mouseDragged(with event: NSEvent) {
    guard let drag, model.document.pending == nil else { return }
    let point = location(event)
    model.drag(
      drag.target.id, drag.target.handle,
      by: CGSize(width: point.x - drag.origin.x, height: point.y - drag.origin.y),
      in: canvas.frame.size, option: event.modifierFlags.contains(.option))
  }

  override func mouseUp(with event: NSEvent) { endDrag() }

  func endDrag() {
    drag = nil
    model.endDrag()
  }

  @objc private func leave() {
    endDrag()
    finish()
  }

  override func cancelOperation(_ sender: Any?) { leave() }

  override func keyDown(with event: NSEvent) {
    let code = Int(event.keyCode)
    if code == kVK_Escape { return leave() }
    guard model.document.pending == nil,
      event.modifierFlags.isDisjoint(with: [.command, .option, .control])
    else { return }
    let shift = event.modifierFlags.contains(.shift)
    if !event.isARepeat { endDrag() }
    if code == kVK_Tab {
      model.select(
        layoutGeometry.next(after: model.placementTarget, in: model.draft, backwards: shift))
      announceSelection(selecting: true)
      return
    }
    guard let target = model.placementTarget, let control = model.selected,
      control.id == target.id
    else { return }
    let step: CGFloat = shift ? 10 : 1
    var delta = CGSize.zero
    switch code {
    case kVK_LeftArrow: delta.width = -step
    case kVK_RightArrow: delta.width = step
    case kVK_UpArrow: delta.height = -step
    case kVK_DownArrow: delta.height = step
    default: return
    }
    model.update(layoutGeometry.moving(control, target.handle, by: delta), merging: "nudge")
    announceSelection(selecting: false)
  }

  private func announceSelection(selecting: Bool) {
    guard let target = model.placementTarget, let control = model.selected else { return }
    let fit = model.fit(control)
    guard let point = fit.handles.first(where: { $0.0 == target.handle })?.1 else { return }
    let position = ControlsEditorNames.position(point)
    if !selecting && control.type == .joystick {
      announce(self, position)
      return
    }
    let label = ControlsEditorNames.handle(target.handle, of: control)
    var message = "\(label), \(position)"
    if let note = ControlsEditorNames.adjustment(fit) { message += ". " + note }
    announce(self, message)
  }

  private var canEdit: Bool {
    window?.isKeyWindow == true && window?.firstResponder === self && model.document.pending == nil
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    guard canEdit else { return false }
    switch item.action {
    case #selector(undoProfile(_:)): return model.document.history.canUndo
    case #selector(redoProfile(_:)): return model.document.history.canRedo
    case #selector(saveDocument(_:)): return model.document.canSave
    case #selector(delete(_:)): return model.selected != nil
    default: return false
    }
  }

  @objc(undo:) func undoProfile(_ sender: Any?) {
    guard canEdit else { return }
    endDrag()
    model.undo()
  }

  @objc(redo:) func redoProfile(_ sender: Any?) {
    guard canEdit else { return }
    endDrag()
    model.redo()
  }

  @objc func saveDocument(_ sender: Any?) {
    guard canEdit, model.document.canSave else { return }
    endDrag()
    model.save(placing: true)
    guard let save = model.document.pending else { return }
    Task { [weak self] in
      // Leaving during a write brings the editor back with its own message.
      let success = await save.value
      guard !success, let self, let window = self.window, let message = model.document.message
      else { return }
      let alert = NSAlert()
      alert.messageText = "Couldn’t finish saving game controls"
      alert.informativeText = message
      _ = await alert.beginSheetModal(for: window)
    }
  }

  @objc func delete(_ sender: Any?) {
    guard canEdit else { return }
    endDrag()
    model.deleteSelected()
    model.placementTarget = nil
  }
}
