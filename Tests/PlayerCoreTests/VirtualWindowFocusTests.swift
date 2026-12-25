import Foundation
import PlayerCore
import Testing

struct VirtualWindowFocusTests {
  private let first = VirtualWindowID(session: UUID(), window: 1, generation: 1)

  @Test func onlyAnInsideClickWhileActiveEnablesTyping() {
    var focus = VirtualWindowFocus()
    focus.click(in: first, insideContent: true)
    focus.active = first
    #expect(!focus.canType(in: first))
    focus.click(in: first, insideContent: false)
    #expect(!focus.canType(in: first))
    focus.click(in: first, insideContent: true)
    #expect(focus.canType(in: first))
    focus.active = first
    #expect(focus.canType(in: first))
    focus.click(in: first, insideContent: false)
    #expect(!focus.canType(in: first))
  }

  @Test func losingAndRegainingTheSameWindowRequiresAnotherClick() {
    var focus = VirtualWindowFocus()
    focus.active = first
    focus.click(in: first, insideContent: true)
    focus.active = nil
    #expect(!focus.canType(in: first))
    focus.active = first
    #expect(!focus.canType(in: first))
    focus.click(in: first, insideContent: true)
    #expect(focus.canType(in: first))
  }

  @Test func aClickBelongsToOneWindowGenerationAndSession() {
    for next in [
      VirtualWindowID(session: first.session, window: 2, generation: 1),
      VirtualWindowID(session: first.session, window: 1, generation: 2),
      VirtualWindowID(session: UUID(), window: 1, generation: 1),
    ] {
      var focus = VirtualWindowFocus()
      focus.active = first
      focus.click(in: first, insideContent: true)
      focus.active = next
      #expect(!focus.canType(in: next))
      focus.click(in: first, insideContent: true)
      #expect(!focus.canType(in: first))
      #expect(!focus.canType(in: next))
      focus.click(in: next, insideContent: true)
      focus.click(in: first, insideContent: false)
      #expect(focus.canType(in: next))
      #expect(!focus.canType(in: first))
      focus.active = first
      #expect(!focus.canType(in: first))
    }
  }
}
