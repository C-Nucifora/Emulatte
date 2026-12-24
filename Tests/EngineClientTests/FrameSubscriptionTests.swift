import Testing

@testable import EngineClient

@Suite("Frame subscriptions")
struct FrameSubscriptionTests {
  @Test func encodesDisplayFilters() throws {
    #expect(try FrameSubscription.all.encoded() == "subscribe")
    #expect(try FrameSubscription.displays([]).encoded() == "subscribe none")
    #expect(try FrameSubscription.displays([15, 3, 0]).encoded() == "subscribe 0 3 15")
    for index in [-1, 16] {
      #expect(throws: EngineError.self) { try FrameSubscription.displays([index]).encoded() }
    }
  }

  @Test func olderEnginesAlwaysGetPlainSubscribe() {
    #expect(FrameSubscription.requesting([], features: []) == .all)
    #expect(FrameSubscription.requesting([3], features: ["stats"]) == .all)
    #expect(FrameSubscription.requesting([], features: ["subscribe-displays"]) == .displays([]))
  }

  @Test func visibleWindowsShareMoveAndReleaseDisplays() {
    var windows = WindowSubscriptions<String>()
    func update(_ name: String, showing index: Int?) -> Bool {
      windows.update(name, showing: index)
    }
    #expect(update("first", showing: 3))
    #expect(!update("first", showing: 3))
    #expect(!update("second", showing: 3))
    #expect(update("first", showing: 5))
    #expect(windows.displays == [3, 5])
    #expect(update("second", showing: nil))
    #expect(windows.displays == [5])
    #expect(!update("second", showing: nil))
    #expect(update("first", showing: nil))
    #expect(windows.displays.isEmpty)
    #expect(update("first", showing: 0))
    #expect(windows.displays == [0])
  }
}
