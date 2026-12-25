import Testing

@testable import PlayerCore

@Suite("Failed notification deliveries")
struct NotificationFailureTests {
  @Test func aFailedReplacementWithdrawsTheOldText() {
    #expect(
      NotificationFailure.action(
        attempted: "updated", latest: "updated", denied: false, sameRun: true) == .withdraw)
  }

  @Test func aNewerPostOrRemovalOvertakesTheFailure() {
    #expect(
      NotificationFailure.action(
        attempted: "first", latest: "next", denied: false, sameRun: true) == .retryLatest)
    #expect(
      NotificationFailure.action(
        attempted: "first", latest: nil, denied: false, sameRun: true) == .ignore)
  }

  @Test func denialStopsOnlyTheWatchThatSubmittedTheAlert() {
    for latest in ["first", "next", nil] {
      #expect(
        NotificationFailure.action(
          attempted: "first", latest: latest, denied: true, sameRun: true) == .turnOff)
      #expect(
        NotificationFailure.action(
          attempted: "first", latest: latest, denied: true, sameRun: false) == .ignore)
    }
  }
}
