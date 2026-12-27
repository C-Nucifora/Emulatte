import Foundation
import Testing

@testable import EngineClient

@Suite("The warning about an engine that doesn't answer")
struct StallWarningTests {
  /// The library's error line, as the manager keeps it.
  private struct Library {
    var warning = StallWarning()
    var error: String?

    mutating func report(_ operation: AnswerWatch.Operation?, in session: UUID) {
      apply(warning.report(operation, in: session, over: error))
    }
    mutating func stop() { apply(warning.end(over: error)) }

    private mutating func apply(_ change: StallWarning.Change) {
      switch change {
      case .none: break
      case .show(let text): error = text
      case .clear: error = nil
      }
    }
  }

  private let session = UUID()
  private func stalled(on operation: AnswerWatch.Operation = .pause) -> Library {
    var library = Library()
    library.warning.begin(session)
    library.report(operation, in: session)
    #expect(library.error == operation.overdueText)
    return library
  }

  @Test func anAnswerClearsIt() {
    var library = stalled()
    library.report(.microphone, in: session)
    #expect(library.error == AnswerWatch.Operation.microphone.overdueText)
    library.report(nil, in: session)
    #expect(library.error == nil)
  }

  @Test func stoppingClearsIt() {
    var library = stalled()
    library.stop()
    #expect(library.error == nil)
  }

  @Test func lateNewsCannotBringItBack() {
    var library = stalled()
    library.stop()
    library.report(.pause, in: session)
    #expect(library.error == nil)
  }

  @Test func otherErrorsStay() {
    for ending in [true, false] {
      var library = stalled()
      library.error = "Android could not confirm shutdown."
      if ending { library.stop() } else { library.report(nil, in: session) }
      #expect(library.error == "Android could not confirm shutdown.")
    }
  }

  @Test func stoppingTwiceDoesNoHarm() {
    var library = stalled()
    library.stop()
    // The same words, but from somebody else by now.
    library.error = AnswerWatch.Operation.pause.overdueText
    library.stop()
    #expect(library.error == AnswerWatch.Operation.pause.overdueText)
  }

  @Test func anOldSessionSaysNothing() {
    var library = stalled()
    library.stop()
    library.warning.begin(UUID())
    library.error = "Something else"
    library.report(.resume, in: session)
    library.report(nil, in: session)
    #expect(library.error == "Something else")
  }
}
