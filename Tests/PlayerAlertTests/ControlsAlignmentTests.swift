import AppKit
import CoreGraphics
import Testing

@testable import Emulatte
@testable import GameControls

@MainActor
struct ControlsAlignmentTests {
  private let size = CGSize(width: 800, height: 400)
  private let profile = ControlProfile(
    name: "Test",
    controls: [
      .make(.tap, id: "a", at: ControlPoint(x: 0.25, y: 0.25)),
      .make(.toggle, id: "b", at: ControlPoint(x: 0.75, y: 0.5)),
    ])

  private func editor(_ profile: ControlProfile, _ snapping: ControlsSnapping)
    -> ControlsEditorModel
  {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let files = ProfileFiles(
      package: "org.example.game", title: "Game", profiles: ProfileStore(folder: folder),
      drafts: ProfileStore(folder: folder.appending(path: "Drafts")))
    let document = ProfileDocument(
      files: files,
      contents: .init(
        saved: ResolvedProfile(profile: profile, origin: .user), savedFile: .saved(profile),
        draft: nil, problem: nil))
    return ControlsEditorModel(
      document: document, displaySize: size, toggleKey: 50, availability: PlacementAvailability(),
      snapping: snapping, onSaved: { _, _ in Issue.record("Alignment saved the draft") })
  }

  @Test func dragAnnouncesOnEntryAndUndoesAsOneChange() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = editor(profile, ControlsSnapping(defaults: defaults))
    var messages: [String] = []
    model.announceAlignment = { messages.append($0) }
    func drag(_ dy: CGFloat, option: Bool = false) {
      model.drag("a", .body, by: CGSize(width: 0, height: dy), in: size, option: option)
    }
    drag(2)
    #expect(!model.document.history.canUndo)
    drag(97, option: true)
    #expect(model.guides.isEmpty)
    drag(97)
    drag(101)
    drag(106)
    #expect(messages == ["Tap, same row as Toggle"])
    #expect(model.selected?.alignmentCenter(aspect: 2)?.y == 0.5)
    drag(107)
    #expect(model.guides.isEmpty)
    drag(98)
    #expect(messages == Array(repeating: "Tap, same row as Toggle", count: 2))
    model.endDrag()
    #expect(model.guides.isEmpty)
    model.undo()
    #expect(try model.draft.fileData() == profile.fileData())
    #expect(!model.document.history.canUndo)
  }

  @Test func menuRemembersOffAndStillMatchesInTheEditor() throws {
    _ = NSApplication.shared
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let snapping = ControlsSnapping(defaults: defaults)
    let window = ControlsProfileWindow(
      contentRect: CGRect(origin: .zero, size: size),
      styleMask: [.titled], backing: .buffered, defer: false)
    let game = NSMenu(title: "Game")
    let menu = ControlsAlignmentMenu(snapping: snapping) { window }
    menu.install(in: game)
    do {
      let model = editor(profile, snapping)
      window.editor = model
      menu.menuNeedsUpdate(game)
      let snap = try #require(game.item(withTitle: "Snap to Controls"))
      #expect(snap.state == .on)
      #expect(game.item(withTitle: "Align Controls")?.submenu == nil)
      // An external write between displaying the checkmark and selecting the item.
      snapping.enabled = false
      let toggle = try #require(snap.action)
      let switchedOff = NSApplication.shared.sendAction(toggle, to: snap.target, from: snap)
      #expect(switchedOff)
      #expect(snap.state == .off)
      #expect(!snapping.enabled)
      snapping.enabled = true
      let switchedOn = NSApplication.shared.sendAction(toggle, to: snap.target, from: snap)
      #expect(switchedOn)
      #expect(snap.state == .on)
      #expect(snapping.enabled)
      game.performActionForItem(at: game.index(of: snap))
      #expect(!snapping.enabled)
      #expect(!model.document.history.canUndo)
    }

    let reopened = ControlsSnapping(defaults: try #require(UserDefaults(suiteName: suite)))
    let model = editor(profile, reopened)
    window.editor = model
    var messages: [String] = []
    model.announceAlignment = { messages.append($0) }
    model.drag("a", .body, by: CGSize(width: 0, height: 97), in: size, option: false)
    #expect(model.guides.isEmpty)
    #expect(model.selected?.alignmentCenter(aspect: 2)?.y != 0.5)
    model.endDrag()
    model.undo()
    menu.menuNeedsUpdate(game)
    #expect(game.item(withTitle: "Snap to Controls")?.state == .off)
    let axes = try #require(game.item(withTitle: "Align Controls")?.submenu)
    let rows = try #require(axes.item(withTitle: "Match Row With")?.submenu)
    #expect(rows.items.map(\.title) == ["Toggle"])
    rows.performActionForItem(at: 0)
    #expect(model.selection == "a")
    #expect(model.selected?.alignmentCenter(aspect: 2) == ControlPoint(x: 0.25, y: 0.5))
    #expect(model.draft.controls[1] == profile.controls[1])
    #expect(messages == ["Tap, same row as Toggle"])
    #expect(model.guides == [ControlGuide(.row, reference: "b")])
    model.undo()
    #expect(model.guides.isEmpty)
    #expect(try model.draft.fileData() == profile.fileData())
    #expect(!model.document.history.canUndo)
  }

  @Test func liveMenuKeepsKeyboardFocusForOneAndTenPointNudges() throws {
    _ = NSApplication.shared
    let model = editor(profile, .shared)
    let window = NSWindow(
      contentRect: CGRect(origin: .zero, size: size),
      styleMask: [.titled], backing: .buffered, defer: false)
    let overlay = ControlsPlacementView(model: model) {}
    window.contentView?.addSubview(overlay)
    overlay.align(to: CGRect(origin: .zero, size: size))
    #expect(window.makeFirstResponder(overlay))
    var messages: [String] = []
    model.announceAlignment = { messages.append($0) }
    overlay.announce = { _, _ in }
    func press(_ code: UInt16, shift: Bool = false) throws {
      let event = try #require(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: shift ? .shift : [], timestamp: 0,
          windowNumber: window.windowNumber, context: nil, characters: "",
          charactersIgnoringModifiers: "",
          isARepeat: false, keyCode: code))
      overlay.keyDown(with: event)
    }
    try press(48)  // Tab
    let game = NSMenu(title: "Game")
    let menu = ControlsAlignmentMenu { window }
    menu.install(in: game)
    menu.menuNeedsUpdate(game)
    let axes = try #require(game.item(withTitle: "Align Controls")?.submenu)
    let columns = try #require(axes.item(withTitle: "Match Column With")?.submenu)
    columns.performActionForItem(at: 0)
    #expect(window.firstResponder === overlay)
    #expect(model.placementTarget == PlacementTarget("a", .body))
    #expect(messages == ["Tap, same column as Toggle"])
    func x() throws -> Double {
      let point = try #require(model.selected?.alignmentCenter(aspect: 2))
      return (point.x * size.width).rounded()
    }
    #expect(try x() == 600)
    try press(124)  // Right
    #expect(model.guides.isEmpty)
    #expect(try x() == 601)
    try press(124, shift: true)
    #expect(try x() == 611)
    #expect(model.draft.controls[1] == profile.controls[1])
  }

  @Test func updatingTheGameMenuKeepsTheTrackedItems() throws {
    _ = NSApplication.shared
    let model = editor(profile, .shared)
    let window = ControlsProfileWindow(
      contentRect: CGRect(origin: .zero, size: size),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.editor = model
    let game = NSMenu(title: "Game")
    let menu = ControlsAlignmentMenu { window }
    menu.install(in: game)
    model.selection = "a"
    menu.menuNeedsUpdate(game)
    let align = try #require(game.item(withTitle: "Align Controls"))
    let axes = try #require(align.submenu)
    let rows = try #require(axes.item(withTitle: "Match Row With")?.submenu)
    let columns = try #require(axes.item(withTitle: "Match Column With")?.submenu)
    let first = try #require(rows.items.first)
    menu.menuNeedsUpdate(game)
    #expect(align.submenu === axes)
    #expect(axes.item(withTitle: "Match Row With")?.submenu === rows)
    #expect(axes.item(withTitle: "Match Column With")?.submenu === columns)
    #expect(rows.items.first === first)

    var renamed = profile.controls[1]
    renamed.label = "Run"
    model.update(renamed)
    menu.menuNeedsUpdate(game)
    #expect(rows.items.first === first)
    #expect(first.title == "Run")
    #expect(columns.items.map(\.title) == ["Run"])
    model.add(.fire)
    menu.menuNeedsUpdate(game)
    #expect(rows.items.map(\.title) == ["Tap", "Run"])
    model.undo()
    model.selection = "b"
    menu.menuNeedsUpdate(game)
    #expect(align.submenu === axes)
    #expect(rows.items.map(\.title) == ["Tap"])
    #expect(
      rows.items.first?.representedObject as? ControlGuide == ControlGuide(.row, reference: "a"))
  }

  @Test func blockedStickNamesTheProblemAndMenuDistinguishesDuplicates() throws {
    _ = NSApplication.shared
    let point = ControlPoint(x: 0.98, y: 0.03)
    let original = ControlProfile(
      name: "Game",
      controls: [
        .make(.joystick, id: "stick", at: ControlPoint(x: 0.35, y: 0.5)),
        .make(.tap, id: "one", at: point), .make(.tap, id: "two", at: point),
        .make(.swipe, id: "swipe", at: point),
      ])
    let model = editor(original, .shared)
    var messages: [String] = []
    model.announceAlignment = { messages.append($0) }
    let window = ControlsProfileWindow(
      contentRect: CGRect(origin: .zero, size: size),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.editor = model
    let game = NSMenu(title: "Game")
    let menu = ControlsAlignmentMenu { window }
    menu.install(in: game)
    model.selection = "stick"
    menu.menuNeedsUpdate(game)
    let axes = try #require(game.item(withTitle: "Align Controls")?.submenu)
    let rows = try #require(axes.item(withTitle: "Match Row With")?.submenu)
    let title = "Tap (\(ControlsEditorNames.position(point)))"
    #expect(rows.items.map(\.title) == [title + " [1]", title + " [2]"])
    rows.performActionForItem(at: 0)
    #expect(model.alignmentProblem == "Move can’t fit on Tap’s row")
    #expect(messages == ["Move can’t fit on Tap’s row"])
    let columns = try #require(axes.item(withTitle: "Match Column With")?.submenu)
    columns.performActionForItem(at: 0)
    #expect(model.alignmentProblem == "Move can’t fit on Tap’s column")
    #expect(messages == ["Move can’t fit on Tap’s row", "Move can’t fit on Tap’s column"])
    #expect(!model.document.history.canUndo)
    #expect(try model.draft.fileData() == original.fileData())
    model.selection = "swipe"
    menu.menuNeedsUpdate(game)
    #expect(model.alignmentProblem == nil)
    #expect(game.item(withTitle: "Align Controls")?.submenu == nil)
  }
}
