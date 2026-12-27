import Foundation
import Testing
import TestSupport

@Suite("Defaults for tests")
struct TestDefaultsTests {
  /// Each kind of read must see what was written, since on Linux they are answered here.
  @Test func everyReadSeesEveryWrite() throws {
    let suite = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("a", forKey: "string")
    defaults.set(["b"], forKey: "strings")
    defaults.set(Data([1]), forKey: "data")
    defaults.set(2, forKey: "number")
    defaults.set(true, forKey: "flag")
    #expect(defaults.string(forKey: "string") == "a")
    #expect(defaults.stringArray(forKey: "strings") == ["b"])
    #expect(defaults.data(forKey: "data") == Data([1]))
    #expect(defaults.integer(forKey: "number") == 2)
    #expect(defaults.bool(forKey: "flag"))
    let other = try #require(testDefaults(suiteName: suite))
    #expect(other.string(forKey: "string") == "a")
    #expect(defaults.dictionaryRepresentation()["string"] as? String == "a")
    #expect(defaults.persistentDomain(forName: suite)?["string"] as? String == "a")
    defaults.removeObject(forKey: "string")
    #expect(other.object(forKey: "string") == nil)
    defaults.setPersistentDomain(["kept": "c"], forName: suite)
    #expect(other.string(forKey: "kept") == "c" && other.object(forKey: "flag") == nil)
    defaults.removePersistentDomain(forName: suite)
    #expect(other.object(forKey: "kept") == nil)
  }
}
