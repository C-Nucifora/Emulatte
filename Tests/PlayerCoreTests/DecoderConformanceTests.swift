import Foundation
import Testing

@testable import PlayerCore

/// Each fixture contains only required fields. Check the public wire names,
/// independently of the Swift types' Encodable implementations.
func checkRequiredFields<T: Decodable>(
  _ type: T.Type, _ fields: [String: Any], decoder: JSONDecoder = JSONDecoder(),
  sourceLocation: SourceLocation = #_sourceLocation
) throws -> T {
  func decode(_ object: [String: Any]) throws -> T {
    try decoder.decode(type, from: JSONSerialization.data(withJSONObject: object))
  }
  let value = try decode(fields)
  for name in fields.keys.sorted() {
    var partial = fields
    partial.removeValue(forKey: name)
    do {
      _ = try decode(partial)
      Issue.record("\(type) accepted a missing \(name)", sourceLocation: sourceLocation)
    } catch DecodingError.keyNotFound(let key, _) {
      #expect(key.stringValue == name, sourceLocation: sourceLocation)
    }
    partial[name] = fields[name] is String ? 42 : "wrong type" as Any
    #expect(throws: DecodingError.self, "\(type).\(name)", sourceLocation: sourceLocation) {
      try decode(partial)
    }
  }
  return value
}

@Suite("Android reply fields")
struct DecoderConformanceTests {
  @Test func accessibilitySnapshot() throws {
    let snapshot = try checkRequiredFields(
      GuestAccessibilitySnapshot.self, ["seq": 1, "roots": [], "nodes": [], "truncated": false])
    #expect(snapshot.seq == 1 && snapshot.focus == nil && snapshot.nodes.isEmpty)
    let node = try checkRequiredFields(
      GuestAccessibilityNode.self,
      ["id": 1, "bounds": [0, 1, 20, 30], "role": "text", "children": []])
    #expect(node.role == .text && node.bounds.bottom == 30)
    let link = try checkRequiredFields(
      GuestAccessibilityNode.Link.self, ["start": 0, "end": 2, "action": 7])
    #expect(link.action == 7)
    let range = try checkRequiredFields(
      GuestAccessibilityNode.Range.self, ["min": 0, "current": 0.5, "max": 1])
    #expect(range.current == 0.5)
    let action = try checkRequiredFields(GuestAccessibilityAction.self, ["id": 7])
    #expect(action == .custom(id: 7, label: ""))
    let id = "00000000-0000-0000-0000-000000000001"
    let status = try checkRequiredFields(GuestAccessibilityStatus.self, ["instance": id, "revision": id])
    #expect(status.enabled == nil && status.revoked == nil)
  }

  @Test(arguments: [
    #"{"seq":"1","roots":[],"nodes":[],"truncated":true}"#,
    #"{"seq":1,"roots":[],"nodes":[{"id":1,"bounds":[1,2,3],"role":"text","children":[]}],"truncated":false}"#,
    #"{"seq":1,"roots":[],"nodes":["#,
    #"{"seq":1,"roots":[],"nodes":[{"id":1,"role":"text","bounds":["#,
    #"{"seq":1,"roots":[],"nodes":[],"truncated":false"#,
  ])
  func incompleteSnapshot(_ json: String) {
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(json.utf8))
    }
  }

  @Test(arguments: [0, 1, 1023, 1024, 1025])
  func preservesSuppliedText(_ count: Int) throws {
    // The guest truncates at 4096 UTF-8 bytes. The Mac reads the text as supplied.
    let label = String(repeating: "📖", count: count)
    let json = #"{"id":1,"bounds":[0,0,2,3],"role":"future","children":[],"label":"\#(label)"}"#
    let node = try JSONDecoder().decode(GuestAccessibilityNode.self, from: Data(json.utf8))
    #expect(node.role == .unknown && node.label == label)
  }

  @Test func labelUnicodeEscapes() throws {
    for escape in [#"\uD83D"#, #"\uDCD6"#] {
      let json = #"{"id":1,"role":"text","children":[],"bounds":[0,0,1,1],"label":"\#(escape)"}"#
      #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(GuestAccessibilityNode.self, from: Data(json.utf8))
      }
    }
    let json = #"{"id":1,"role":"text","children":[],"bounds":[0,0,1,1],"label":"\uD83D\uDCD6"}"#
    let node = try JSONDecoder().decode(GuestAccessibilityNode.self, from: Data(json.utf8))
    #expect(node.label == "📖")
  }

  @Test func identicalRepeatedMembersKeepTheSameValue() throws {
    let json = #"{"id":0,"port":0,"port":0,"width":720,"height":1280}"#
    let state = try JSONDecoder().decode(GuestDisplayState.self, from: Data(json.utf8))
    #expect(state.port == 0 && state.height == 1280)
  }

  @Test func displayState() throws {
    let panel = try checkRequiredFields(
      GuestDisplayState.self, ["id": 0, "port": 0, "width": 720, "height": 1280])
    #expect(panel.width == 720 && !panel.supportsChanges)
  }

  #if os(macOS)
    @Test func guestLibraryAndDisplay() throws {
      let app = try checkRequiredFields(
        GuestApp.self, ["package": "com.example", "activity": ".Main", "label": "Notes"])
      #expect(app.id.text == "com.example/com.example.Main" && app.category == -1)
      #expect(app.versionName.isEmpty && app.versionCode == 0 && app.system == nil)
      let display = try checkRequiredFields(
        GuestDisplay.self, ["id": 0, "port": 0, "width": 720, "height": 1280, "uniqueID": "panel"])
      #expect(display.uniqueID == "panel")
      let reply = try checkRequiredFields(GuestClient.Reply.self, ["v": 1, "ok": true])
      #expect(reply.ok && reply.event == nil)
    }

    @Test func imageInformation() throws {
      let image = try checkRequiredFields(GuestImageInfo.self, [
        "revision": "r1", "payloadSHA256": "", "stockBuild": "17174557", "fingerprint": "",
        "release": "17", "sdk": "37", "type": "user", "securityPatch": "2026-12-01",
      ])
      #expect(image.sdk == "37" && image.features == nil)
    }

    @Test func appDetails() throws {
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .millisecondsSince1970
      let info = try checkRequiredFields(GuestAppInfo.self, [
        "label": "Notes", "versionName": "", "versionCode": 4_294_967_297,
        "installed": 1500, "updated": 2000, "targetSdk": 37, "minSdk": 26,
        "system": false, "enabled": true, "activities": [], "permissions": [],
      ], decoder: decoder)
      #expect(info.versionCode == 4_294_967_297)
      #expect(info.installed == Date(timeIntervalSince1970: 1.5))
      #expect(info.storage == nil && info.languageSettings == nil)
      let activity = try checkRequiredFields(
        GuestAppInfo.Activity.self, ["activity": ".Main", "label": "Notes"])
      #expect(activity.activity == ".Main")
      let permission = try checkRequiredFields(
        GuestAppInfo.Permission.self, ["name": "camera", "granted": false])
      #expect(!permission.granted)
      let storage = try checkRequiredFields(
        GuestAppInfo.Storage.self, ["appBytes": 1, "dataBytes": 2, "cacheBytes": 0])
      #expect(storage.dataBytes == 2)
    }
  #endif
}
