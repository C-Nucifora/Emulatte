import Foundation
import RecordIO
import Testing

@testable import PlayerCore

struct LinkWireTests {
  private let watch = LinkWire.Request.watch
  private let target = LinkWire.Target(package: "org.example.app", activity: "org.example.View", versionCode: 3)

  private func privateOutput(_ value: Any, excluding token: String) {
    var dumpText = ""
    dump(value, to: &dumpText)
    let outputs = [String(describing: value), String(reflecting: value), dumpText]
    let leaked = outputs.contains { $0.contains(token) }
    #expect(!leaked)
  }

  @Test func resolveReplyCannotConfirmAnOpen() throws {
    let link = try #require(GuestLink("https://example.invalid/"))
    let open = LinkWire.Request.open(link, target, display: 4)
    for raw in [
      #"{"v":1,"ok":true,"targets":[]}"#,
      #"{"v":1,"ok":true,"targets":[{"package":"org.example.app","activity":"org.example.View","versionCode":3}]}"#,
    ] {
      let data = Data(raw.utf8)
      #expect(throws: LinkWire.Failure.invalid) { try open.reply(data) }
    }
  }

  @Test func messagesAndRedaction() throws {
    #expect(LinkWire.imageWord == "links")
    #expect(watch.description == "links.watch")
    for event in ["ready", "disconnected"] {
      let reply = try watch.reply(Data(#"{"v":1,"ok":true,"event":"\#(event)"}"#.utf8))
      #expect(reply.description == event)
    }
    let token = UUID().uuidString
    for position in ["/", "/?q=", "/#"] {
      let address = "https://example.org" + position + token
      guard let link = GuestLink(address) else { Issue.record("Expected a web link"); return }
      let resolve = LinkWire.Request.resolve(link)
      let open = LinkWire.Request.open(link, target, display: 4)
      let offer = try watch.reply(Data(
        #"{"v":1,"ok":true,"event":"offer","seq":1,"display":4,"url":"\#(address)"}"#.utf8))
      guard case .offer(1, 4, let received) = offer else { Issue.record("Expected an offer"); return }
      let intact = received.address == address
      #expect(intact)
      for value in [link, resolve, open, offer] as [Any] { privateOutput(value, excluding: token) }
      for request in [resolve, open] {
        let body = try CheckedJSON(request.payload(), bytes: 1 << 20).object()
        let matches = body["url"] as? String == address && body["op"] as? String == request.description
        #expect(matches)
      }
      for raw in [
        #"{"v":1,"ok":false,"error":"\#(address)"}"#,
        #"{"v":1,"ok":true,"event":"offer","seq":1,"display":4,"url":"\#(address)%"}"#,
        #"{"v":1,"ok":true,"event":"offer","seq":1,"display":4,"url":"myapp://a/\#(token)"}"#,
        #"{"v":"\#(address)"}"#, address,
      ] {
        do {
          _ = try watch.reply(Data(raw.utf8))
          Issue.record("Accepted invalid link reply")
        } catch {
          privateOutput(error, excluding: token)
          privateOutput(error.localizedDescription, excluding: token)
        }
      }
      let matches = try resolve.reply(Data(
        #"{"v":1,"ok":true,"targets":[{"package":"org.example.app","activity":"org.example.View","versionCode":3}]}"#.utf8))
      guard case .targets(let apps) = matches else { Issue.record("Expected targets"); return }
      #expect(apps.first?.activity == target.activity)
      let opened = try open.reply(Data(#"{"v":1,"ok":true}"#.utf8))
      #expect(opened.description == "opened")
    }
  }
}
