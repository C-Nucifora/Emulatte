import Foundation
import Testing

@testable import PlayerCore

struct LinkOfferTests {
  let session = UUID()
  let sender = UUID()

  var source: LinkOffers.Source { .init(session: session, watch: sender, display: 4) }

  func offer(_ seq: Int64) throws -> LinkWire.Reply {
    .offer(seq: seq, display: 4, link: try #require(GuestLink("https://example.org/\(seq)")))
  }

  @Test func neverQueuesOrReplaces() throws {
    var state = LinkOffers(session: session)
    let first = try offer(1)
    let second = try offer(2)
    #expect(state.offer(first, from: source) == false)
    state.begin(source)
    #expect(state.offer(first, from: source) == true)
    #expect(state.offer(second, from: source) == false)
    #expect(state.take(seq: 2, from: source) == nil)
    #expect(state.take(seq: 1, from: source)?.address == "https://example.org/1")
    #expect(state.take(seq: 1, from: source) == nil)
    #expect(state.offer(second, from: source) == false)
    let newer = try offer(3)
    #expect(state.offer(newer, from: source) == true)
  }

  @Test(arguments: LinkOffers.End.allCases)
  func clearsPendingOffer(_ reason: LinkOffers.End) throws {
    var state = LinkOffers(session: session)
    state.begin(source)
    let event = try offer(1)
    let other = LinkOffers.Source(session: UUID(), watch: sender, display: 4)
    #expect(state.offer(event, from: other) == false)
    #expect(state.offer(event, from: source) == true)
    #expect(state.take(seq: 1, from: other) == nil)
    state.end(reason, from: source)
    #expect(state.take(seq: 1, from: source) == nil)
    let next = try offer(2)
    #expect(state.offer(next, from: source) == (reason == .dismissed))
    if reason == .dismissed { return }
    let fresh = LinkOffers.Source(session: session, watch: UUID(), display: 4)
    state.begin(fresh)
    #expect(state.offer(next, from: source) == false)
    #expect(state.offer(event, from: fresh) == true)
    state.end(.disconnected, from: source)
    #expect(state.take(seq: 1, from: fresh) != nil)
  }
}
