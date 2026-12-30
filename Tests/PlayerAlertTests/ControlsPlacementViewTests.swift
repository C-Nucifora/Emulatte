import AppKit
import CoreGraphics
import Testing

@testable import Emulatte
@testable import GameControls

@MainActor
struct ControlsPlacementViewTests {
  @Test func overlayOwnsMarginsAndEditsTheSharedDraft() throws {
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
      styleMask: [.titled], backing: .buffered, defer: false)
    let content = try #require(window.contentView)
    let game = NSView(frame: content.bounds)
    content.addSubview(game)
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let files = ProfileFiles(
      package: "org.example.game", title: "Game", profiles: ProfileStore(folder: folder),
      drafts: ProfileStore(folder: folder.appending(path: "Drafts")))
    let profile = ControlProfile(
      name: "Game",
      controls: [
        .make(.tap, id: "tap", at: ControlPoint(x: 0.25, y: 0.75))
      ])
    let document = ProfileDocument(
      files: files,
      contents: .init(
        saved: ResolvedProfile(profile: profile, origin: .user), savedFile: .saved(profile),
        draft: nil, problem: nil))
    let model = ControlsEditorModel(
      document: document, displaySize: content.bounds.size, toggleKey: 50,
      availability: PlacementAvailability(),
      onSaved: { _, _ in Issue.record("Placement saved without a request") })
    #expect(!model.canPlace)
    model.availability.hasLivePicture = true
    #expect(model.canPlace)
    model.availability.hasGameSheet = true
    #expect(!model.canPlace)
    model.availability.hasGameSheet = false
    model.hasEditorSheet = true
    #expect(!model.canPlace)
    model.hasEditorSheet = false
    #expect(model.canPlace)
    var finished = false
    let overlay = ControlsPlacementView(model: model) { finished = true }
    overlay.frame = content.bounds
    content.addSubview(overlay)
    overlay.align(to: CGRect(x: 150, y: 0, width: 200, height: 400))
    content.layoutSubtreeIfNeeded()
    #expect(window.makeFirstResponder(overlay))
    #expect(model.aspect == 0.5)
    for point in [NSPoint(x: 20, y: 30), NSPoint(x: 250, y: 200)] {
      #expect(content.hitTest(content.convert(point, to: content.superview)) === overlay)
    }
    let row = try #require(overlay.subviews.compactMap { $0 as? NSStackView }.first)
    let done = try #require(row.arrangedSubviews.compactMap { $0 as? NSButton }.first)
    let center = NSPoint(x: done.bounds.midX, y: done.bounds.midY)
    let formerButton = done.convert(center, to: content.superview)
    #expect(content.hitTest(formerButton) === done)
    let moveBar = try #require(row.arrangedSubviews.last as? NSButton)
    let moveCenter = NSPoint(x: moveBar.bounds.midX, y: moveBar.bounds.midY)
    #expect(content.hitTest(moveBar.convert(moveCenter, to: content.superview)) === moveBar)
    moveBar.performClick(nil)
    content.layoutSubtreeIfNeeded()
    #expect(content.hitTest(formerButton) === overlay)
    #expect(row.frame.midY < overlay.bounds.midY)
    moveBar.performClick(nil)
    content.layoutSubtreeIfNeeded()
    #expect(content.hitTest(formerButton) === done)

    func press(_ code: UInt16) throws {
      let event = try #require(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
          windowNumber: window.windowNumber, context: nil, characters: "",
          charactersIgnoringModifiers: "",
          isARepeat: false, keyCode: code))
      overlay.keyDown(with: event)
    }
    // The game sits between side margins. Drag from the lower left
    // toward the top right in two steps, then undo the whole gesture.
    let target = PlacementTarget("tap", .body)
    model.markerSizes[target] = CGSize(width: 40, height: 22)
    func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
      try #require(
        NSEvent.mouseEvent(
          with: type, location: overlay.convert(NSPoint(x: x, y: y), to: nil),
          modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
          context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }
    overlay.mouseDown(with: try mouse(.leftMouseDown, 200, 100))
    #expect(model.placementTarget == target)
    overlay.mouseDragged(with: try mouse(.leftMouseDragged, 220, 120))
    overlay.mouseDragged(with: try mouse(.leftMouseDragged, 250, 200))
    overlay.mouseUp(with: try mouse(.leftMouseUp, 250, 200))
    #expect(model.selected?.handles(aspect: model.aspect).first?.1 == ControlPoint(x: 0.5, y: 0.5))
    model.undo()
    #expect(document.history.current == profile)
    overlay.mouseDown(with: try mouse(.leftMouseDown, 10, 200))
    #expect(model.placementTarget == nil)
    var announcements: [String] = []
    overlay.announce = { _, text in announcements.append(text) }
    try press(48)
    try press(124)
    let start = ControlsEditorNames.position(ControlPoint(x: 0.25, y: 0.75))
    let moved = ControlsEditorNames.position(ControlPoint(x: 0.255, y: 0.75))
    #expect(start != moved)
    #expect(announcements == ["Tap, " + start, "Tap, " + moved])
    #expect(
      model.selected?.handles(aspect: model.aspect).first?.1 == ControlPoint(x: 0.255, y: 0.75))
    model.undo()
    #expect(document.history.current == profile)
    overlay.align(to: CGRect(x: 0, y: 75, width: 500, height: 250))
    #expect(model.aspect == 2)

    model.applyStartingLayout(ControlPresets.movementAndSkills)
    let wide = try model.draft.fileData()
    overlay.align(to: CGRect(x: 150, y: 0, width: 200, height: 400))
    try press(48)  // Tab to Move.
    let position = ControlsEditorNames.position(ControlPoint(x: 0.24, y: 0.75))
    let note = "Move is farther inside the picture in this window. Your saved position hasn’t changed."
    #expect(announcements.last == "Move, " + position + ". " + note)
    try press(123)  // Left is blocked.
    #expect(announcements.last == position)
    #expect(try model.draft.fileData() == wide)
    try press(124)
    let nudged = ControlsEditorNames.position(ControlPoint(x: 0.245, y: 0.75))
    #expect(announcements.last == nudged)
    model.undo()
    #expect(try model.draft.fileData() == wide)

    // An oversized stick remains smaller through every vertical nudge.
    overlay.align(to: CGRect(x: 225, y: 0, width: 50, height: 400))
    model.select(nil)
    try press(48)
    let middle = ControlsEditorNames.position(ControlPoint(x: 0.5, y: 0.75))
    #expect(
      announcements.last == "Move, " + middle
        + ". Move is smaller in this window. Your saved size hasn’t changed.")
    try press(126)
    #expect(announcements.last == ControlsEditorNames.position(ControlPoint(x: 0.5, y: 0.7475)))
    try press(126)
    #expect(announcements.last == ControlsEditorNames.position(ControlPoint(x: 0.5, y: 0.745)))
    model.undo()
    model.undo()
    #expect(try model.draft.fileData() == wide)
    model.undo()
    #expect(model.draft == profile)
    try press(53)
    #expect(finished)
    finished = false
    done.performClick(nil)
    #expect(finished)
    overlay.removeFromSuperview()
    #expect(content.hitTest(content.convert(NSPoint(x: 20, y: 30), to: content.superview)) === game)
  }
}
