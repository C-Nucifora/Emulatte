import Foundation

/// The engine gave Android a new serial number and network addresses, because the
/// file that holds them was damaged. The instance's record keeps this until
/// somebody dismisses it.
public struct IdentityNotice: Equatable, Sendable {
  public static let text =
    "This Android got new device identifiers because the file that stored them was damaged. Your Android apps and data are still there. If an app asks you to sign in again, this is why."
  static let key = "identityNotice"

  /// Set for as long as there is something to show.
  public private(set) var pending: UUID?
  private var instance: UUID?
  private var dismissed: UUID?
  private var isToldThisRun = false

  public init() {}

  /// Another instance has a record of its own to read.
  public mutating func follow(_ id: UUID?) {
    guard id != instance else { return }
    instance = id
    pending = nil
    dismissed = nil
  }

  public mutating func engineStarted() { isToldThisRun = false }

  /// Only adds a notice. A read that began before an event or a dismissal knows
  /// nothing of it.
  public mutating func read(_ record: InstanceRecord) {
    follow(record.id)
    guard let saved = record.setting(Self.key, as: UUID.self), saved != dismissed else { return }
    pending = saved
  }

  /// The engine repeats the event to every subscription of the same run. If the
  /// record can't be written, the notice still shows until the app quits.
  public mutating func replaced(in id: UUID, store: InstanceStore = InstanceStore()) throws {
    guard !isToldThisRun else { return }
    isToldThisRun = true
    follow(id)
    let notice = UUID()
    pending = notice
    try store.save(notice, as: Self.key, of: id)
  }

  /// Keeps the notice if the record can't be written, or it would come back.
  public mutating func dismiss(store: InstanceStore = InstanceStore()) throws {
    guard let pending, let instance else { return }
    _ = try InstanceRecord.update(in: store.directory(instance)) { $0.settings[Self.key] = nil }
    dismissed = pending
    self.pending = nil
  }
}
