import Testing

@testable import PlayerCore

@Suite("Host state switches")
struct HostStateFollowingTests {
  @Test(arguments: [
    GuestHostStateSync.applied(following: []), .rejected("Android refused fontScale"),
  ])
  func anOldAnswerLeavesANewerWishPending(answer: GuestHostStateSync) {
    var following = HostStateFollowing(off: [])
    following.set(.fontScale, on: true)
    let sent = following.resume
    // The same switch again, off and on, before Android answered the first time.
    following.set(.fontScale, on: false)
    following.set(.fontScale, on: true)
    following.received(answer, resumed: sent)
    #expect(following.pendingResume == [.fontScale])
    #expect(following.isOn(.fontScale))

    following.received(.applied(following: [.fontScale]), resumed: following.resume)
    #expect(following.pendingResume.isEmpty)
    #expect(following.isOn(.fontScale))
  }

  @Test func aWishFromAnEarlierLaunchIsAnsweredToo() {
    var following = HostStateFollowing(pendingResume: [.appearance])
    let sent = following.resume
    following.set(.fontScale, on: true)
    following.received(.applied(following: [.appearance]), resumed: sent)
    #expect(following.pendingResume == [.fontScale])
  }
}
