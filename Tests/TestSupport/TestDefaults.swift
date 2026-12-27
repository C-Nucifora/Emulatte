import Foundation

/// The defaults a test reads back. Use it in place of `UserDefaults(suiteName:)` in any test that
/// runs on Linux, and give it to the code under test.
///
/// Linux Foundation loses writes from view while other threads use defaults, their own suites
/// included: a new key can be missing and a removed one can still be there. With 16 threads and
/// one suite each, a key just set was missing from `dictionaryRepresentation()` 33 times in 4,000,
/// from `string(forKey:)` 22 times and from `persistentDomain(forName:)` 44 times. With one thread
/// all three were 0. So on Linux these are held in memory. macOS uses the real ones.
package func testDefaults(suiteName: String) -> UserDefaults? {
  #if os(Linux)
    return MemoryDefaults(suiteName: suiteName)
  #else
    return UserDefaults(suiteName: suiteName)
  #endif
}

#if os(Linux)
  private let lock = NSLock()
  nonisolated(unsafe) private var domains: [String: [String: Any]] = [:]

  private final class MemoryDefaults: UserDefaults {
    private var name = ""

    override init?(suiteName: String?) {
      super.init(suiteName: suiteName)
      name = suiteName ?? ""
    }

    override func object(forKey key: String) -> Any? { lock.withLock { domains[name]?[key] } }
    override func set(_ value: Any?, forKey key: String) { lock.withLock { domains[name, default: [:]][key] = value } }
    override func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Float, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(value as Any?, forKey: key) }
    override func removeObject(forKey key: String) { set(nil as Any?, forKey: key) }
    override func dictionaryRepresentation() -> [String: Any] { lock.withLock { domains[name] ?? [:] } }
    override func persistentDomain(forName other: String) -> [String: Any]? { lock.withLock { domains[other] } }
    override func setPersistentDomain(_ domain: [String: Any], forName other: String) {
      lock.withLock { domains[other] = domain }
    }
    override func removePersistentDomain(forName other: String) { lock.withLock { domains[other] = nil } }
    override func synchronize() -> Bool { true }
  }
#endif
