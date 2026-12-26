import CoreGraphics
import Foundation
import Testing

@testable import Emulatte
@testable import GameControls

@MainActor
struct StartingLayoutTests {
  private func editor(_ profile: ControlProfile) -> ControlsEditorModel {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let files = ProfileFiles(
      package: "org.example.game", title: "Game", profiles: ProfileStore(folder: folder),
      drafts: ProfileStore(folder: folder.appending(path: "Drafts")))
    let document = ProfileDocument(
      files: files,
      contents: .init(
        saved: ResolvedProfile(profile: profile, origin: .user), draft: nil, problem: nil))
    return ControlsEditorModel(
      document: document, displaySize: CGSize(width: 360, height: 800), toggleKey: 50,
      availability: PlacementAvailability(),
      onSaved: { _, _ in Issue.record("Choosing a layout must not save it") })
  }

  @Test func oneUndoRestoresTheUnsavedDraft() {
    let saved = ControlPresets.twoButtons.profile
    let model = editor(saved)
    model.add(.swipe)
    let draft = model.draft
    model.applyStartingLayout(ControlPresets.directionPad)
    let pad = ControlPresets.directionPad.profile(aspect: 360.0 / 800)
    #expect(model.draft == pad)
    #expect(model.selection == nil)
    #expect(model.document.pending == nil)
    #expect(model.document.history.saved == saved)
    model.undo()
    #expect(model.draft == draft)
    model.redo()
    #expect(model.draft == pad)
  }

  @Test func resizingOnlyChangesWhereTheEditorShowsTheStick() throws {
    let wide = CGSize(width: 800, height: 360)
    let original = ControlPresets.movementAndSkills.profile(aspect: wide.width / wide.height)
    let bytes = try original.fileData()
    let model = editor(original)
    var stick = try #require(model.draft.controls.first { $0.type == .joystick })
    stick.label = "Steer"
    model.update(stick)
    let renamed = try model.draft.fileData()
    func notice() -> String? {
      ControlsEditorNames.adjustment(ControlFit(stick, aspect: model.aspect))
    }
    #expect(
      notice()
        == "Steer is farther inside the picture at this window size. Your saved position hasn’t changed."
    )
    model.followPicture(CGSize(width: 100, height: 800))
    #expect(notice() == "Steer is smaller at this window size. Your saved size hasn’t changed.")
    model.followPicture(.zero)
    #expect(model.aspect == 0.125)
    model.followPicture(wide)
    #expect(notice() == nil)
    #expect(try model.draft.fileData() == renamed)
    model.undo()
    #expect(!model.document.history.canUndo)
    #expect(try model.draft.fileData() == bytes)
  }

  @Test func emptyDraftAndChangesInEngineSupport() {
    let empty = ControlProfile(name: "Empty")
    let model = editor(empty)
    let steering = ControlPresets.tiltSteering
    model.engineHasMotion = true
    #expect(model.startingLayouts.contains { $0.id == steering.id })
    model.engineHasMotion = false
    #expect(!model.startingLayouts.contains { $0.id == steering.id })
    model.applyStartingLayout(steering)
    #expect(model.draft == empty)
    #expect(!model.document.history.canUndo)
    model.applyStartingLayout(ControlPresets.movementAndSkills)
    #expect(model.draft == ControlPresets.movementAndSkills.profile(aspect: 360.0 / 800))
    model.undo()
    #expect(model.draft == empty)
    #expect(!model.document.hasUnsavedChanges)
  }
}
