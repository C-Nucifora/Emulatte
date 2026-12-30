import Foundation
import Lifecycle
import Synchronization
import Testing

@Suite("Switching between Android instances")
struct InstanceSwitchTests {
  typealias Switch = InstanceSwitch<String>
  private let home = Switch.Boot(owner: "home", id: UUID())

  private func began(_ answer: Switch.Answer) -> UUID? {
    if case .begin(let id) = answer { return id }
    return nil
  }

  @Test func onlyOneSwitchIsAcceptedAtATime() throws {
    var state = Switch()
    let id = try #require(began(state.receive("work", agreed: home.id, running: home)))
    #expect(state.receive("games", agreed: home.id, running: home) == .refuse("work"))
    // The first launcher asks again, and so does a second one of the same Android.
    #expect(state.receive("work", agreed: home.id, running: home) == .wait)
    #expect(state.receive("work", agreed: nil, running: home) == .wait)
    #expect(state.receive("home", agreed: nil, running: home) == .refuse("work"))
    #expect(state.active?.id == id)
  }

  @Test func anAnswerAboutAnEarlierBootAsksAgain() {
    var state = Switch()
    let restarted = Switch.Boot(owner: "home", id: UUID())
    #expect(state.receive("work", agreed: home.id, running: restarted) == .ask(restarted))
    #expect(state.receive("work", agreed: nil, running: home) == .ask(home))
    #expect(state.active == nil)
  }

  @Test func aSwitchNeedsNothingMoreFromItsLauncher() throws {
    var state = Switch()
    let id = try #require(began(state.receive("work", agreed: home.id, running: home)))
    #expect(state.checked(id, running: home) == .stop)
    let starts = state.stopped()
    #expect(starts)
    #expect(state.active?.stage == .starting)
    let work = Switch.Boot(owner: "work", id: UUID())
    #expect(state.receive("work", agreed: home.id, running: work) == .open)
    #expect(state.receive("home", agreed: work.id, running: work) == .refuse("work"))
    let ended = state.end()
    #expect(ended?.replaces == home)
    #expect(state.receive("home", agreed: nil, running: work) == .ask(work))
  }

  @Test func onlyTheTargetsOwnStartEndsTheSwitch() throws {
    var state = Switch()
    let id = try #require(began(state.receive("work", agreed: home.id, running: home)))
    // Home was still starting when the person agreed, and gets ready first.
    let early = state.connected("home")
    #expect(!early && state.active?.id == id)
    #expect(state.checked(id, running: home) == .stop)
    let late = state.connected("home")
    let tooSoon = state.connected("work")
    #expect(!late && !tooSoon && state.active?.stage == .stopping)
    _ = state.stopped()
    let arrived = state.connected("work")
    #expect(arrived && state.active == nil)
  }

  @Test func everyFailedRequestOfALauncherIsRemembered() {
    // One from watching a question, and one with the person's answer.
    let (watching, accepted) = (UUID(), UUID())
    for order in [[watching, accepted], [accepted, watching]] {
      var failed = FailedRequests()
      for token in order { failed.insert(token, of: 7) }
      #expect(failed.contains(accepted, of: 7) && failed.contains(watching, of: 7))
      #expect(!failed.contains(accepted, of: 8))
      failed.forget(7)
      #expect(!failed.contains(accepted, of: 7))
    }
  }

  @Test func theOtherAndroidCanStopDuringTheCheck() throws {
    var state = Switch()
    let id = try #require(began(state.receive("work", agreed: home.id, running: home)))
    let starts = state.stopped()
    #expect(!starts)
    #expect(state.checked(id, running: nil) == .start)
  }

  @Test func quittingNeverStartsTheTarget() throws {
    for stage in [Switch.Stage.checking, .stopping, .starting] {
      var state = Switch()
      let id = try #require(began(state.receive("work", agreed: home.id, running: home)))
      if stage != .checking { #expect(state.checked(id, running: home) == .stop) }
      if stage == .starting {
        let starts = state.stopped()
        #expect(starts)
      }
      #expect(state.active?.stage == stage)
      let ending = state.engineEnded(isQuitting: true)
      #expect(ending == .drop)
      // The caller drops it, and then there is nothing left to start.
      _ = state.end()
      let after = state.engineEnded(isQuitting: false)
      #expect(after == .nothing)
    }
  }

  @Test func whatFollowsTheEndOfAnEngine() throws {
    var state = Switch()
    let none = state.engineEnded(isQuitting: false)
    #expect(none == .nothing)
    let id = try #require(began(state.receive("work", agreed: home.id, running: home)))
    // Home ended by itself. The check goes on, and then starts Work.
    let during = state.engineEnded(isQuitting: false)
    #expect(during == .nothing && state.active?.stage == .checking)
    #expect(state.checked(id, running: home) == .stop)
    let next = state.engineEnded(isQuitting: false)
    #expect(next == .start && state.active?.stage == .starting)
    let failed = state.engineEnded(isQuitting: false)
    #expect(failed == .failed(target: "work", stopped: "home"))
  }

  @Test func aTargetThatFailsAloneNamesNobodyElse() throws {
    var state = Switch()
    let id = try #require(began(state.receive("work", agreed: nil, running: nil)))
    #expect(state.checked(id, running: nil) == .start)
    let failed = state.engineEnded(isQuitting: false)
    #expect(failed == .failed(target: "work", stopped: nil))
  }

  @Test func aRestartDuringTheCheckIsNeverStopped() throws {
    var state = Switch()
    let id = try #require(began(state.receive("work", agreed: home.id, running: home)))
    let restarted = Switch.Boot(owner: "home", id: UUID())
    #expect(state.checked(id, running: restarted) == .abandon)
    #expect(state.receive("work", agreed: home.id, running: restarted) == .ask(restarted))
  }

  @Test func aLateCheckCannotTouchTheNextSwitch() throws {
    var state = Switch()
    let old = try #require(began(state.receive("work", agreed: nil, running: nil)))
    _ = state.end()
    let next = try #require(began(state.receive("games", agreed: nil, running: nil)))
    #expect(state.checked(old, running: nil) == .abandon)
    #expect(state.active?.id == next && state.active?.stage == .checking)
    #expect(state.checked(next, running: nil) == .start)
    #expect(state.checked(next, running: nil) == .abandon)
  }

  @Test func twoLaunchersNeedOnlyOneSystemWindow() {
    var request = SystemRequest<String>()
    request.ask(7, owner: "work")
    request.ask(8, owner: "work")
    var both = request
    #expect(both.take(for: "work") != nil)
    #expect(both.take(for: "work") == nil)

    request.forget(8)
    #expect(request.take(for: "work") == 7)
    #expect(request.take(for: "work") == nil)
  }

  @Test func aRejectedLauncherDoesNotHideAnotherRequest() {
    var request = SystemRequest<String>()
    request.ask(7, owner: "work")
    request.ask(8, owner: "work")
    var seen: [Int32] = []
    let shown = request.take(for: "work", switchingTo: nil) { pid in
      seen.append(pid)
      return seen.count == 2
    }
    #expect(seen.count == 2 && shown == seen.last)
    #expect(request.take(for: "work") == nil)
  }

  @Test func aLauncherCanExitBeforeItsQuitNotificationArrives() {
    var request = SystemRequest<String>()
    let running = Mutex(true)
    request.ask(7, owner: "work") { running.withLock { $0 } }
    running.withLock { $0 = false }
    #expect(request.take(for: "work") == nil)
  }

  @Test func connectingHomeDuringASwitchKeepsTheRequestForWork() {
    var request = SystemRequest<String>()
    request.ask(7, owner: "home")
    request.ask(8, owner: "work")
    #expect(request.take(for: "home", switchingTo: "work") == 7)
    #expect(request.take(for: "work", switchingTo: "work") == 8)
    #expect(request.take(for: "work") == nil)
  }

  @Test func cancellingASwitchKeepsOnlyTheOriginalRequest() {
    var request = SystemRequest<String>()
    request.ask(7, owner: "home")
    request.ask(8, owner: "work")
    request.keepOnly("home")
    var other = request
    #expect(request.take(for: "home") == 7)
    #expect(other.take(for: "work") == nil)
  }

  @Test func aRequestForTheSystemWindowOnlyReachesItsOwnAndroid() {
    var request = SystemRequest<String>()
    request.ask(7, owner: "home")
    #expect(request.take(for: "work") == nil)
    #expect(request.take(for: "home") == nil)
    request.ask(7, owner: "work")
    #expect(request.take(for: "work") == 7)
    #expect(request.take(for: "work") == nil)
  }
}
