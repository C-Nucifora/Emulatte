import Foundation
import Testing

@testable import PlayerCore

struct LinkOfferTests {
  let session = UUID()

  private func begin(_ state: inout LinkOffers) throws -> LinkOffers.Source {
    let source = state.begin(display: 4)
    return try #require(source)
  }

  func offer(_ seq: Int64) throws -> LinkWire.Reply {
    .offer(seq: seq, display: 4, link: try #require(GuestLink("https://example.org/\(seq)")))
  }

  @Test func neverQueuesOrReplaces() throws {
    var state = LinkOffers(session: session)
    let first = try offer(1)
    let second = try offer(2)
    let inactive = LinkOffers.Source(session: session, watch: 1, display: 4)
    #expect(state.offer(first, from: inactive) == false)
    let source = try begin(&state)
    #expect(state.offer(first, from: source) == true)
    #expect(state.offer(second, from: source) == false)
    #expect(state.take(seq: 2, from: source) == nil)
    #expect(state.take(seq: 1, from: source)?.address == "https://example.org/1")
    #expect(state.take(seq: 1, from: source) == nil)
    #expect(state.offer(second, from: source) == false)
    let newer = try offer(3)
    #expect(state.offer(newer, from: source) == true)
  }

  @Test func replacingAWatchInvalidatesItsOfferWithoutAnEndEvent() throws {
    var state = LinkOffers(session: session)
    let event = try offer(1)
    let old = try begin(&state)
    #expect(state.offer(event, from: old) == true)
    let new = try begin(&state)
    #expect(old.watch != new.watch)
    #expect(state.take(seq: 1, from: old) == nil)
    #expect(state.take(seq: 1, from: new) == nil)
    #expect(state.offer(event, from: old) == false)
    #expect(state.offer(event, from: new) == true)
    state.end(.disconnected, from: new)
    let third = try begin(&state)
    #expect(third.watch != old.watch && third.watch != new.watch)
    #expect(state.offer(event, from: old) == false)
    #expect(state.offer(event, from: new) == false)
  }

  @Test(arguments: [Int32(0), -1])
  func invalidDisplayEndsThePreviousWatch(_ display: Int32) throws {
    var state = LinkOffers(session: session)
    let old = try begin(&state)
    let first = try offer(1)
    let next = try offer(2)
    #expect(state.offer(first, from: old) == true)
    #expect(state.begin(display: display) == nil)
    #expect(state.take(seq: 1, from: old) == nil)
    #expect(state.offer(next, from: old) == false)
    let fresh = try begin(&state)
    #expect(fresh.watch != old.watch)
    #expect(state.offer(first, from: fresh) == true)
  }

  @Test func dismissalOnlyClearsTheNamedOffer() throws {
    var first = LinkOffers(session: session)
    var second = LinkOffers(session: UUID())
    let source = try begin(&first)
    let one = try offer(1)
    let two = try offer(2)
    #expect(first.offer(one, from: source) == true)
    first.dismiss(seq: 1, from: source)
    #expect(first.take(seq: 1, from: source) == nil)

    let other = try begin(&second)
    #expect(second.offer(one, from: other) == true)
    #expect(first.offer(two, from: source) == true)
    // A late callback for the first question belongs to neither pending offer.
    first.dismiss(seq: 1, from: source)
    second.dismiss(seq: 1, from: source)
    #expect(first.take(seq: 2, from: source) != nil)
    #expect(second.take(seq: 1, from: other) != nil)
  }

  @Test(arguments: LinkOffers.End.allCases)
  func clearsPendingOffer(_ reason: LinkOffers.End) throws {
    var state = LinkOffers(session: session)
    let source = try begin(&state)
    let event = try offer(1)
    let other = LinkOffers.Source(session: UUID(), watch: source.watch, display: 4)
    #expect(state.offer(event, from: other) == false)
    #expect(state.offer(event, from: source) == true)
    #expect(state.take(seq: 1, from: other) == nil)
    state.end(reason, from: source)
    #expect(state.take(seq: 1, from: source) == nil)
    let next = try offer(2)
    #expect(state.offer(next, from: source) == false)
    let fresh = try begin(&state)
    #expect(state.offer(next, from: source) == false)
    #expect(state.offer(event, from: fresh) == true)
    state.end(.disconnected, from: source)
    #expect(state.take(seq: 1, from: fresh) != nil)
  }
}
