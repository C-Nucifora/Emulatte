import Testing

@testable import PlayerCore

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

@Suite("Open file limit")
struct OpenFileLimitTests {
  /// The limit after a raise, and how often it was set. No real limit changes.
  private func raised(
    soft: rlim_t, hard: rlim_t, kernel: rlim_t = .max, refused: Bool = false
  ) -> (rlim_t, Int) {
    var current = rlimit(rlim_cur: soft, rlim_max: hard)
    var calls = 0
    OpenFileLimit.raise(
      get: {
        $0 = current
        return 0
      },
      set: {
        calls += 1
        if refused { return -1 }
        current = $0
        return 0
      }, kernel: kernel)
    #expect(current.rlim_max == hard)
    return (current.rlim_cur, calls)
  }

  @Test func risesToTheCeilingOrTheHardLimit() {
    #expect(raised(soft: 256, hard: .max) == (10_240, 1))
    #expect(raised(soft: 256, hard: 1_024) == (1_024, 1))
  }

  @Test(arguments: [rlim_t(10_240), 20_000])
  func neverLowers(soft: rlim_t) {
    #expect(raised(soft: soft, hard: .max) == (soft, 0))
    #expect(raised(soft: soft, hard: soft) == (soft, 0))
  }

  @Test func theKernelsCeilingCapsTheRaiseAndTheShare() {
    #expect(raised(soft: 256, hard: .max, kernel: 4_096) == (4_096, 1))
    #expect(OpenFileLimit.shareAllowance(soft: 10_240, kernel: 4_096) == 2_048)
    // A higher limit that was inherited stays, and the share still counts what can be used.
    #expect(raised(soft: 20_000, hard: .max, kernel: 4_096) == (20_000, 0))
    #expect(OpenFileLimit.shareAllowance(soft: 20_000, kernel: 4_096) == 2_048)
    #expect(OpenFileLimit.shareAllowance(soft: 20_000, kernel: 61_440) == 5_120)
    #expect(OpenFileLimit.shareAllowance(soft: 256, kernel: 61_440) == 128)
  }

  @Test func aRefusalLeavesTheOldLimit() {
    #expect(raised(soft: 256, hard: .max, refused: true) == (256, 1))
  }

  @Test func anUnreadableLimitIsLeftAlone() {
    var calls = 0
    OpenFileLimit.raise(
      get: { _ in -1 },
      set: { _ in
        calls += 1
        return 0
      })
    #expect(calls == 0)
  }

  // A child process, because the limit belongs to the whole process.
  @Test func theSystemTakesTheRaise() async {
    await #expect(processExitsWith: .success) {
      #if canImport(Darwin)
        let resource = RLIMIT_NOFILE
      #else
        let resource = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
      #endif
      var limit = rlimit()
      precondition(getrlimit(resource, &limit) == 0)
      limit.rlim_cur = min(256, limit.rlim_max)
      precondition(setrlimit(resource, &limit) == 0)
      #if canImport(Darwin)
        precondition(OpenFileLimit.ceiling == rlim_t(OPEN_MAX))
        precondition(
          GuestLimits.folderHandles == OpenFileLimit.shareAllowance(soft: limit.rlim_cur))
      #endif

      OpenFileLimit.raise()

      var after = rlimit()
      precondition(getrlimit(resource, &after) == 0)
      precondition(
        after.rlim_cur
          == min(OpenFileLimit.ceiling, limit.rlim_max, OpenFileLimit.kernelCeiling))
      precondition(after.rlim_max == limit.rlim_max)
      #if canImport(Darwin)
        precondition(
          GuestLimits.folderHandles == OpenFileLimit.shareAllowance(soft: after.rlim_cur))
      #endif
    }
  }
}
