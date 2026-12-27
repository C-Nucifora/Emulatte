import Foundation
import ImageStore
import Testing

@testable import PlayerCore

@Suite("Settings on disk")
struct SettingsConformanceTests {
  private let id = "00000000-0000-0000-0000-000000000123"
  private let date = "2026-12-01T00:00:00Z"

  @Test func requiredRecordFields() throws {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let record = try checkRequiredFields(InstanceRecord.self, [
      "format": 1, "id": id, "name": "Phone", "created": date, "settings": [:],
    ], decoder: decoder)
    #expect(record.id.uuidString == id && record.name == "Phone")
    #expect(record.release == nil && record.waiting == nil)
    let selection = try checkRequiredFields(InstanceSelection.self, ["id": id])
    #expect(selection.id == record.id)
    let notice = try checkRequiredFields(InstanceRecord.WentBack.self, [
      "identity": "test", "date": date, "automatic": true,
    ], decoder: decoder)
    #expect(notice.automatic && notice.date == record.created)
    let disks = try checkRequiredFields(InstanceState.Disks.self, ["number": 1])
    #expect(disks.label == nil && disks.vbmeta == nil)
    let intent = try checkRequiredFields(InstanceRecord.ReturnIntent.self, [
      "previous": ["number": 1], "automatic": false, "date": date, "id": id,
    ], decoder: decoder)
    #expect(intent.previous == disks)
  }

  @Test func savedRelease() throws {
    let sha = String(repeating: "a", count: 64)
    let patch = ["system": "2026-12-01", "vendor": "2026-11-05", "boot": "2026-12-05"]
    let facts: [String: Any] = [
      "avbKeySha256": sha, "fingerprint": "a/b/c:17/T/1:user/release-keys",
      "rollbackIndex": 1, "securityPatch": patch,
    ]
    let dates = try checkRequiredFields(AndroidFacts.SecurityPatch.self, patch)
    let android = try checkRequiredFields(AndroidFacts.self, facts)
    let release = try checkRequiredFields(InstanceRecord.Release.self, [
      "version": "1", "sequence": 1, "identity": sha, "android": facts,
    ])
    #expect(release.android == android && android.securityPatch == dates)
  }

  @Test func unknownSettingsKeepTheirJSONTypes() throws {
    let json = #"[null,true,0,1.25,"",{"name":"📖","values":[1,2]}]"#
    let values = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    #expect(values == .array([
      .null, .bool(true), .number(0), .number(1.25), .string(""),
      .object(["name": .string("📖"), "values": .array([.number(1), .number(2)])]),
    ]))
    var record = InstanceRecord(name: "Test")
    try record.set(values, for: "future")
    #expect(record.setting("future", as: JSONValue.self) == values)
    #expect(record.setting("future", as: Int.self) == nil)
  }

  @Test(arguments: [
    #""name":"Phone","settings":{"features":["#,
    #""name":"\uD800","settings":{}}"#, #""name":"Phone","settings":[]}"#,
    #""name":"Phone","settings":{"camera":true}"#,
  ])
  func incompleteFileDoesNotBecomeNewSettings(_ suffix: String) async throws {
    let json = #"{"format":1,"id":"\#(id)","created":"\#(date)",\#(suffix)"#
    try await withTemporaryFolder { root in
      let folder = root.appending(path: id)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      try Data(json.utf8).write(to: folder.appending(path: InstanceRecord.fileName))
      #expect(throws: PlayerError.self) { try InstanceRecord.read(in: folder) }
    }
  }

  #if os(macOS)
    @Test func savedRuntime() throws {
      var settings = try checkRequiredFields(RuntimeConfiguration.self, [
        "mode": "managed", "cpus": 4, "memoryMiB": 4096,
        "displayWidth": 720, "displayHeight": 1280, "refreshRate": 60,
      ])
      settings.follow(.current)
      #expect(settings == RuntimeConfiguration())
      let session = try checkRequiredFields(SessionRecord.self, [
        "id": id, "manager": 123, "runtime": "file:///tmp/instance/",
      ])
      #expect(session.manager == 123 && session.refreshRate == nil)
    }
  #endif
}
