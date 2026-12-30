import EngineClient
import Foundation
import Synchronization
import Testing
import TestSupport

@testable import PlayerCore

private let library = LocationPlace(name: "Library", latitude: -27.4975, longitude: 153.0137)
private let here = LocationFix(latitude: 1, longitude: 2)
private let there = LocationFix(latitude: 3, longitude: 4)
private let withdrawn: [LocationEffect] = [
  .send(.location(LocationFeedMachine.withdrawnFix)), .setAndroidLocation(false),
]

private func running(
  _ choice: LocationChoice = LocationChoice(),
  authorization: LocationAuthorization = .authorized
) -> LocationFeedMachine {
  var machine = LocationFeedMachine()
  _ = machine.attach(choice, authorization: authorization)
  return machine
}

@Suite("A location choice from a file anyone can edit")
struct RestoredLocationChoiceTests {
  @Test func onlyAClickSharesTheMacsLocationInASignedBuild() {
    let mac = LocationChoice(mode: .mac, place: library)
    #expect(mac.restored(isTrusted: true) == mac)
    let restored = mac.restored(isTrusted: false)
    #expect(restored == LocationChoice(mode: .off, place: library))
    // The machine then never touches Core Location.
    var machine = LocationFeedMachine()
    #expect(machine.attach(restored, authorization: unread()) == withdrawn)
    let fixed = LocationChoice(mode: .fixed, place: library)
    #expect(fixed.restored(isTrusted: false) == fixed)
  }
}

private func unread() -> LocationAuthorization {
  Issue.record("Core Location was consulted outside Mac mode.")
  return .denied
}

@Suite("Location feed")
struct LocationFeedTests {
  @Test func offIsTheDefaultAndWithdrawsTheBuiltInFix() {
    var machine = LocationFeedMachine()
    #expect(machine.attach(LocationChoice(), authorization: unread()) == withdrawn)
    #expect(machine.status == .off)
    #expect(LocationFeedMachine.withdrawnFix.accuracy == 1_000_000)
  }

  @Test func fixedSendsThePlaceOnceAndNeverReadsAuthorization() {
    var machine = LocationFeedMachine()
    _ = machine.attach(LocationChoice(), authorization: unread())
    let choice = LocationChoice(mode: .fixed, place: library)
    #expect(
      machine.choose(choice, authorization: unread()) == [
        .remember(choice), .send(.location(library.fix)), .setAndroidLocation(true),
      ])
    #expect(machine.status == .fixed)
  }

  @Test func aLateFailureForOnePlaceDoesNotAffectTheNext() throws {
    var machine = running()
    let first = try #require(LocationPlace(coordinates: "-90, -180"))
    let second = try #require(LocationPlace(coordinates: "90, 180"))
    _ = machine.choose(LocationChoice(mode: .fixed, place: first), authorization: unread())
    let previous = machine.run
    _ = machine.choose(LocationChoice(mode: .fixed, place: second), authorization: unread())

    machine.sendFailed(in: previous)
    #expect(machine.status == .fixed)
    machine.sendFailed(in: machine.run)
    #expect(machine.status == .sendFailed)
  }

  @Test func onlySentLocationsSupersedeAnEarlierReading() {
    var machine = running(LocationChoice(mode: .mac))
    let start = ContinuousClock.now
    _ = machine.macFix(here, at: start)
    let previous = machine.run
    _ = machine.macFix(there, at: start.advanced(by: .milliseconds(250)))
    #expect(machine.run == previous)
    _ = machine.flush(at: start.advanced(by: LocationThrottle.interval))
    machine.sendFailed(in: previous)
    #expect(machine.status == .sharingMac)
    machine.sendFailed(in: machine.run)
    #expect(machine.status == .sendFailed)
  }

  @Test func permissionChangesSupersedePendingLocations() {
    var machine = running()
    _ = machine.choose(LocationChoice(mode: .mac), authorization: .notDetermined)
    let beforePermission = machine.run
    _ = machine.authorizationChanged(.authorized)
    machine.sendFailed(in: beforePermission)
    #expect(machine.status == .waitingForMac)
    _ = machine.macFix(here, at: .now)
    let allowed = machine.run
    _ = machine.authorizationChanged(.denied)
    machine.sendFailed(in: allowed)
    #expect(machine.status == .denied)
  }

  @Test func aLateFailureBelongsToTheRunThatSentIt() {
    var machine = running()
    let first = machine.run
    machine.sendFailed(in: first)
    #expect(machine.status == .sendFailed)
    _ = machine.suspend()
    machine.sendFailed(in: first)
    #expect(machine.status == .paused)
    _ = machine.resume(authorization: unread())
    machine.sendFailed(in: first)
    #expect(machine.status == .off)

    _ = machine.detach()
    _ = machine.attach(LocationChoice(), authorization: unread())
    machine.sendFailed(in: first)
    #expect(machine.status == .off)
    machine.sendFailed(in: machine.run)
    #expect(machine.status == .sendFailed)
  }

  @Test func fixedWithoutAPlaceBehavesLikeOff() {
    var machine = running()
    let choice = LocationChoice(mode: .fixed)
    #expect(
      machine.choose(choice, authorization: unread()) == [.remember(choice)] + withdrawn)
    #expect(machine.status == .needsPlace)
    machine.androidAnswered(enabled: false, .applied)
    #expect(machine.android == .applied)
  }

  @Test func choosingTheMacAsksBeforeItStartsUpdates() {
    var machine = running()
    machine.androidAnswered(enabled: false, .applied)
    let choice = LocationChoice(mode: .mac)
    #expect(
      machine.choose(choice, authorization: .notDetermined)
        == [.remember(choice)] + withdrawn + [.requestPermission])
    #expect(machine.status == .askingPermission)
    #expect(machine.android == .unknown)
    #expect(machine.authorizationChanged(.notDetermined) == [])
    machine.androidAnswered(enabled: true, .failed)
    #expect(machine.android == .failed)
    #expect(machine.authorizationChanged(.authorized) == [.setAndroidLocation(true), .startUpdates])
    #expect(machine.android == .unknown)
    #expect(machine.authorizationChanged(.authorized) == [])
    #expect(machine.status == .waitingForMac)
  }

  @Test func aRememberedMacChoiceStartsOnlyWithExistingPermission() {
    var granted = LocationFeedMachine()
    #expect(
      granted.attach(LocationChoice(mode: .mac), authorization: .authorized)
        == [.setAndroidLocation(true), .startUpdates])

    var undecided = LocationFeedMachine()
    let effects = undecided.attach(LocationChoice(mode: .mac), authorization: .notDetermined)
    #expect(effects == [.remember(LocationChoice())] + withdrawn)
    #expect(!effects.contains(.requestPermission))
  }

  @Test(arguments: [
    (LocationAuthorization.denied, LocationStatus.denied),
    (.restricted, .restricted),
  ])
  func refusalRevertsToOffAndSaysWhy(
    authorization: LocationAuthorization, status: LocationStatus
  ) {
    var machine = running()
    let effects = machine.choose(LocationChoice(mode: .mac), authorization: authorization)
    #expect(effects == [.remember(LocationChoice())] + withdrawn)
    #expect(machine.status == status)
    #expect(machine.choice.mode == .off)
  }

  @Test func aBuildWithoutTheUsageDescriptionKeepsTheChoiceAndStartsNothing() {
    var machine = LocationFeedMachine()
    let effects = machine.attach(
      LocationChoice(mode: .mac), authorization: .missingUsageDescription)
    #expect(effects == withdrawn)
    #expect(machine.status == .needsNewerBuild)
  }

  @Test func revokingPermissionStopsUpdates() {
    var machine = running(LocationChoice(mode: .mac))
    #expect(
      machine.authorizationChanged(.denied)
        == [.stopUpdates, .remember(LocationChoice())] + withdrawn)
    #expect(machine.macFix(here, at: .now) == [])
  }

  @Test func leavingTheMacStopsUpdates() {
    var machine = running(LocationChoice(mode: .mac))
    let effects = machine.choose(LocationChoice(), authorization: unread())
    #expect(effects == [.stopUpdates, .remember(LocationChoice())] + withdrawn)
    #expect(machine.macFix(here, at: .now) == [])
    #expect(machine.authorizationChanged(.authorized) == [])
  }

  @Test func leavingTheMacForAPlaceMakesAndroidForgetIt() {
    var machine = running(LocationChoice(mode: .mac))
    _ = machine.macFix(here, at: .now)
    machine.androidAnswered(enabled: true, .applied)
    let choice = LocationChoice(mode: .fixed, place: library)
    let reset: [LocationEffect] = [.send(.location(library.fix)), .resetAndroidLocation]
    #expect(
      machine.choose(choice, authorization: unread())
        == [.stopUpdates, .remember(choice)] + reset)
    // A pause cancels the request, so the next resume has to repeat it.
    _ = machine.suspend()
    #expect(machine.resume(authorization: unread()) == reset)
    machine.androidAnswered(enabled: false, .applied)
    machine.androidAnswered(enabled: true, .applied)
    #expect(machine.statusText == "Android apps see Library.")
    #expect(
      machine.choose(choice, authorization: unread())
        == [.remember(choice), .send(.location(library.fix)), .setAndroidLocation(true)])
  }

  @Test func aMacChoiceThatNeverSentAPositionLeavesNothingToForget() {
    var machine = running(LocationChoice(mode: .mac))
    let choice = LocationChoice(mode: .fixed, place: library)
    #expect(
      machine.choose(choice, authorization: unread())
        == [
          .stopUpdates, .remember(choice), .send(.location(library.fix)),
          .setAndroidLocation(true),
        ])
  }

  @Test func saysWhatAndroidMayStillHold() {
    var machine = running(LocationChoice(mode: .mac))
    _ = machine.macFix(here, at: .now)
    _ = machine.choose(LocationChoice(), authorization: unread())
    machine.androidAnswered(enabled: false, .failed)
    #expect(machine.statusText.contains("this Mac's last shared position"))
    machine.androidAnswered(enabled: false, .unsupported)
    #expect(machine.statusText.contains("this Mac's last shared position"))
    #expect(!machine.statusText.contains("Mountain View"))
    _ = machine.choose(
      LocationChoice(mode: .fixed, place: library), authorization: unread())
    machine.androidAnswered(enabled: true, .unsupported)
    #expect(machine.statusText.contains("this Mac's last shared position"))
    // A new Android has never been told where the Mac is.
    _ = machine.detach()
    _ = machine.attach(LocationChoice(), authorization: unread())
    machine.androidAnswered(enabled: false, .unsupported)
    #expect(machine.statusText.contains("Mountain View"))
  }

  #if canImport(Darwin)
  @Test @MainActor func switchesAndroidInOrderAndStopsAtTheFirstRefusal() async {
    var answers: [String] = []
    await LocationSwitcher.run([false, true]) { _ in .applied } answered: {
      answers.append("\($0) \($1)")
    }
    #expect(answers == ["false applied", "true applied"])
    answers = []
    await LocationSwitcher.run([false, true]) { _ in .unsupported } answered: {
      answers.append("\($0) \($1)")
    }
    #expect(answers == ["false unsupported", "true unsupported"])
    answers = []
    await LocationSwitcher.run([false]) { _ in throw GuestError.rejected("No") } answered: {
      answers.append("\($0) \($1)")
    }
    #expect(answers == ["false failed"])
  }

  @Test @MainActor func triesAgainAfterALostReply() async {
    let calls = Mutex(0)
    let waits = Mutex<[Duration]>([])
    var answers: [String] = []
    await LocationSwitcher.run([false, true]) { _ in
      let call = calls.withLock {
        $0 += 1
        return $0
      }
      if call < 3 { throw GuestError.unavailable }
      return .applied
    } wait: { delay in
      waits.withLock { $0.append(delay) }
    } answered: {
      answers.append("\($0) \($1)")
    }
    #expect(waits.withLock { $0 } == [.seconds(1), .seconds(2)])
    #expect(
      answers == [
        "false failed", "true failed", "false failed", "true failed", "false applied",
        "true applied",
      ])
  }

  #endif

  @Test func pausingStopsTheMacAndResumingRestartsIt() {
    var machine = running(LocationChoice(mode: .mac))
    machine.androidAnswered(enabled: true, .applied)
    #expect(machine.android == .applied)
    #expect(machine.suspend() == [.stopUpdates, .send(.locationOff)])
    #expect(machine.status == .paused)
    #expect(machine.android == .unknown)
    machine.androidAnswered(enabled: true, .failed)
    machine.sendFailed(in: machine.run)
    #expect(machine.android == .unknown)
    #expect(machine.status == .paused)
    #expect(machine.suspend() == [])
    #expect(machine.macFix(here, at: .now) == [])
    #expect(machine.authorizationChanged(.authorized) == [])
    #expect(machine.choose(LocationChoice(), authorization: unread()) == [])
    #expect(
      machine.resume(authorization: .authorized) == [.setAndroidLocation(true), .startUpdates])
    #expect(machine.resume(authorization: unread()) == [])
  }

  @Test func resumingAfterPermissionWasRemovedDoesNotStart() {
    var machine = running(LocationChoice(mode: .mac))
    _ = machine.suspend()
    #expect(
      machine.resume(authorization: .denied) == [.remember(LocationChoice())] + withdrawn)
    #expect(machine.status == .denied)
  }

  @Test func stoppingStopsTheMacAndForgetsTheSession() {
    var machine = running(LocationChoice(mode: .mac))
    machine.androidAnswered(enabled: true, .applied)
    #expect(machine.detach() == [.stopUpdates, .send(.locationOff)])
    #expect(machine.choice == LocationChoice())
    #expect(machine.android == .unknown)
    #expect(machine.status == .unavailable)
    #expect(machine.detach() == [])
    #expect(machine.macFix(here, at: .now) == [])
    #expect(machine.resume(authorization: unread()) == [])
    #expect(machine.choose(LocationChoice(mode: .mac), authorization: unread()) == [])
  }

  @Test func stoppingWhilePausedSendsNothingMore() {
    var machine = running(LocationChoice(mode: .mac))
    _ = machine.suspend()
    #expect(machine.detach() == [])
  }

  @Test func aSecondAttachCannotReplaceAnActiveChoice() {
    let choice = LocationChoice(mode: .fixed, place: library)
    var machine = running(choice)
    #expect(machine.attach(LocationChoice(), authorization: unread()) == [])
    #expect(machine.choice == choice)
    machine.sendFailed(in: machine.run)
    #expect(machine.status == .sendFailed)
    #expect(machine.detach() == [])
  }

  @Test func sendsTheNewestMacFixOncePerInterval() {
    var machine = running(LocationChoice(mode: .mac))
    let start = ContinuousClock.now
    #expect(machine.macFix(here, at: start) == [.send(.location(here))])
    #expect(machine.status == .sharingMac)
    let early = start.advanced(by: .milliseconds(250))
    #expect(machine.macFix(here, at: early) == [.flush(after: .milliseconds(750))])
    #expect(machine.macFix(there, at: early) == [])
    let due = start.advanced(by: LocationThrottle.interval)
    #expect(machine.flush(at: due) == [.send(.location(there))])
    #expect(machine.flush(at: due) == [])
    let later = due.advanced(by: LocationThrottle.interval)
    #expect(machine.macFix(here, at: later) == [.send(.location(here))])
  }

  @Test func pausingDropsAHeldFix() {
    var machine = running(LocationChoice(mode: .mac))
    let start = ContinuousClock.now
    _ = machine.macFix(here, at: start)
    _ = machine.macFix(there, at: start)
    _ = machine.suspend()
    #expect(machine.flush(at: start.advanced(by: .seconds(1))) == [])
    _ = machine.resume(authorization: .authorized)
    #expect(machine.macFix(here, at: start) == [.send(.location(here))])
  }

  @Test func aLateFlushStartsANewInterval() {
    var machine = running(LocationChoice(mode: .mac))
    let start = ContinuousClock.now
    _ = machine.macFix(here, at: start)
    _ = machine.macFix(there, at: start)
    let late = start + .seconds(2)
    #expect(machine.flush(at: late) == [.send(.location(there))])
    #expect(machine.macFix(here, at: late) == [.flush(after: .seconds(1))])
  }

  @Test func saysWhenAndroidCouldNotSwitchLocationOff() {
    var machine = running()
    machine.androidAnswered(enabled: true, .failed)
    #expect(machine.android == .unknown)
    machine.androidAnswered(enabled: false, .unsupported)
    #expect(machine.statusText.contains("Mountain View"))
    machine.androidAnswered(enabled: false, .applied)
    #expect(machine.statusText.hasSuffix("Android's location setting is off."))
  }

  @Test func readsCoreLocationReadings() {
    let unknown = LocationFix.measured(
      latitude: 1, longitude: 2, horizontalAccuracy: 20, altitude: 30, verticalAccuracy: -1,
      speed: -1, course: -1)
    #expect(unknown == LocationFix(latitude: 1, longitude: 2, accuracy: 20))
    let moving = LocationFix.measured(
      latitude: 1, longitude: 2, horizontalAccuracy: 5, altitude: 30, verticalAccuracy: 3,
      speed: 4, course: 90)
    #expect(
      moving
        == LocationFix(
          latitude: 1, longitude: 2, altitude: 30, accuracy: 5, speed: 4, bearing: 90))
    #expect(
      LocationFix.measured(
        latitude: 1, longitude: 2, horizontalAccuracy: -1, altitude: 0, verticalAccuracy: 0,
        speed: 0, course: 0) == nil)
  }

  @Test func dueNorthIsAValidCourseOnlyWhileMoving() {
    let north = LocationFix.measured(
      latitude: 1, longitude: 2, horizontalAccuracy: 0, altitude: 30, verticalAccuracy: 0,
      speed: 4, course: 0)
    #expect(north == LocationFix(latitude: 1, longitude: 2, accuracy: 0, speed: 4))
    for (speed, course) in [(0.0, 90.0), (4.0, -1.0)] {
      let fix = LocationFix.measured(
        latitude: 1, longitude: 2, horizontalAccuracy: 5, altitude: 0, verticalAccuracy: -1,
        speed: speed, course: course)
      #expect(fix == LocationFix(latitude: 1, longitude: 2, accuracy: 5))
    }
  }

  @Test func readsTypedCoordinates() {
    #expect(LocationPlace(coordinates: "-27.4975, 153.0137")?.latitude == -27.4975)
    #expect(LocationPlace(coordinates: "-27.4975 153.0137")?.longitude == 153.0137)
    #expect(LocationPlace(coordinates: "90, 180")?.latitude == 90)
    #expect(LocationPlace(coordinates: "90, 180")?.longitude == 180)
    for text in ["", "Brisbane", "91, 0", "0, 181", "-91, 0", "0, -181", "1", "1, 2, 3", "nan, 0"] {
      #expect(LocationPlace(coordinates: text) == nil, "\(text)")
    }
  }

  @Test func remembersAChoicePerInstance() throws {
    let suite = "location-\(UUID().uuidString)"
    let defaults = try #require(testDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = LocationChoiceStore(defaults: defaults)
    #expect(store["one"] == LocationChoice())
    store["one"] = LocationChoice(mode: .fixed, place: library)
    store["two"] = LocationChoice(mode: .mac)
    let reopened = LocationChoiceStore(defaults: defaults)
    #expect(reopened["one"] == LocationChoice(mode: .fixed, place: library))
    #expect(reopened["two"] == LocationChoice(mode: .mac))
    #expect(reopened["three"] == LocationChoice())
  }
}
