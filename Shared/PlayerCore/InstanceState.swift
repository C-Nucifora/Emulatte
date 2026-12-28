import EngineClient
import Foundation
import ImageStore

// Everything that reads what the engine prints about instances and updates is in
// this file: the `state` line, the last line on standard error, the answer to
// `update-confirm` and the milestone events. The contract is the section
// "Instances and updates" of the engine's protocol. Change it here and nowhere else.

/// The words an engine lists for `--features`.
public enum EngineWord {
  /// The `disks-<n>` layout, `state`, `--label` and exit 81.
  public static let instanceState = "instance-state"
  /// The engine reports when an instance is in use and checks the start before confirmation.
  public static let instanceHeld = "instance-held"
  /// `update`, `--revert`, `update-confirm`, exit 80 and 82.
  public static let updatesInPlace = "updates-in-place"
  /// The engine can refuse to revert a release that has ever started.
  public static let guardedRevert = "guarded-revert"
  /// The `milestone` events, if the image sends them.
  public static let milestones = "milestones"
  /// `--connections-stdin`. The app passes every connection, and the release
  /// engine has no named sockets.
  public static let passedConnections = "passed-connections"
  /// Device identifiers of the instance's own, and the event `identity replaced`.
  public static let instanceIdentity = "instance-identity"
  /// `adopt`, and no start of a copied, moved or restored instance before it.
  public static let instanceAdopt = "instance-adopt"
}

/// One line from `avo-vmm state --instance DIR`.
public struct InstanceState: Equatable, Sendable {
  public enum Kind: Equatable, Sendable {
    case none
    case confirmed
    case pending
    case oldLayout
    case newLayout
    /// The engine may give a specific recovery for a changed disk folder.
    case damaged(reason: String?)
    /// A word from an engine newer than this app.
    case other(String)
  }

  /// One `disks-<n>` folder.
  public struct Disks: Codable, Equatable, Sendable {
    public let number: Int
    /// What the app passed as `--label`. Nil for `-`.
    public let label: String?
    public let vbmeta: String?
  }

  public enum Boot: Equatable, Sendable {
    /// The SHA-256 of the public key that the instance was made with.
    case green(key: String)
    case orange
  }

  /// From the signed properties of the folder that starts now.
  public struct Android: Equatable, Sendable {
    public let version: String
    public let patch: AndroidFacts.SecurityPatch
  }

  public let kind: Kind
  public let current: Disks?
  /// An update can still be waiting when its disk folders change.
  public let previous: Disks?
  /// What the engine saw during this read. For display only, never a path to act on.
  package let leftover: String?
  /// Starts of the waiting release that nobody ended on purpose. 0 unless `pending`.
  public let attempts: Int
  /// Unlike attempts, this stays true after a clean shutdown. Older engines omit it.
  public let started: Bool?
  /// Whether the engine holds this instance. Older engines omit this field.
  public let held: Bool?
  func isHeld(by engine: Set<String>) -> Bool {
    engine.contains(EngineWord.instanceHeld) && held == true
  }

  /// Nil with `boot=orange`.
  public let android: Android?
  /// The highest index that a confirmed release of this instance had.
  public let rollback: Int?
  public let boot: Boot?
  /// Bytes of `userdata.img`.
  public let dataSize: Int64?
  /// False if the volume can't clone files. Such an instance can't update.
  public let canClone: Bool

  public init(
    kind: Kind, current: Disks? = nil, previous: Disks? = nil, attempts: Int = 0,
    android: Android? = nil, rollback: Int? = nil, boot: Boot? = nil, dataSize: Int64? = nil,
    canClone: Bool = true, started: Bool? = nil, held: Bool? = nil
  ) {
    self.kind = kind
    self.current = current
    self.previous = previous
    leftover = nil
    self.attempts = attempts
    self.started = started
    self.held = held
    self.android = android
    self.rollback = rollback
    self.boot = boot
    self.dataSize = dataSize
    self.canClone = canClone
  }

  public struct Unreadable: Error, Equatable, Sendable {
    /// What was wrong, for a log. Not for a person.
    public let detail: String
  }

  /// Unknown keys are ignored. A known key with a value that makes no sense
  /// fails, so the app never acts on half a line.
  public init(line: String) throws(Unreadable) {
    var fields: [String: Substring] = [:]
    let text = line.hasSuffix("\n") ? line.dropLast() : Substring(line)
    for pair in text.split(separator: " ", omittingEmptySubsequences: false) {
      guard let equals = pair.firstIndex(of: "="), equals != pair.startIndex else {
        throw Unreadable(detail: "not a pair: \(pair)")
      }
      let key = String(pair[..<equals])
      guard fields.updateValue(pair[pair.index(after: equals)...], forKey: key) == nil else {
        throw Unreadable(detail: "\(key) is there twice")
      }
    }
    func number(_ key: String, from lowest: Int) throws(Unreadable) -> Int? {
      guard let value = fields[key] else { return nil }
      guard value.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(value),
        number >= lowest
      else { throw Unreadable(detail: "\(key)=\(value)") }
      return number
    }
    func digest(_ key: String) throws(Unreadable) -> String? {
      guard let value = fields[key] else { return nil }
      guard value.utf8.count == 64,
        value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { throw Unreadable(detail: "\(key)=\(value)") }
      return String(value)
    }
    func disks(_ folder: String, _ label: String, _ vbmeta: String) throws(Unreadable) -> Disks? {
      guard let index = try number(folder, from: 1) else { return nil }
      let name = fields[label].flatMap { $0 == "-" ? nil : String($0) }
      return Disks(number: index, label: name, vbmeta: try digest(vbmeta))
    }
    func date(_ key: String) throws(Unreadable) -> String? {
      guard let value = fields[key] else { return nil }
      let digits = value.utf8.enumerated().allSatisfy { index, byte in
        index == 4 || index == 7 ? byte == 45 : (48...57).contains(byte)
      }
      guard value.utf8.count == 10, digits else { throw Unreadable(detail: "\(key)=\(value)") }
      return String(value)
    }

    guard let word = fields["state"] else { throw Unreadable(detail: "no state") }
    switch word {
    case "none": kind = .none
    case "confirmed": kind = .confirmed
    case "pending": kind = .pending
    case "old-layout": kind = .oldLayout
    case "new-layout": kind = .newLayout
    case "damaged": kind = .damaged(reason: fields["reason"].map(String.init))
    default: kind = .other(String(word))
    }
    current = try disks("current", "label", "vbmeta")
    previous = try disks("previous", "previous-label", "previous-vbmeta")
    if let name = fields["leftover"] {
      let digits = name.drop(while: { !$0.isNumber }).prefix(while: \.isNumber)
      guard InstanceRecovery(kind) == .leftover, let number = UInt32(digits), number > 0,
        name == "disks-\(number)" || name == ".disks-\(number).new"
      else { throw Unreadable(detail: "invalid leftover folder") }
      leftover = String(name)
    } else {
      leftover = nil
    }
    attempts = try number("attempts", from: 0) ?? 0
    func flag(_ key: String) throws(Unreadable) -> Bool? {
      switch fields[key] {
      case nil: return nil
      case "yes": return true
      case "no": return false
      case let other?: throw Unreadable(detail: "\(key)=\(other)")
      }
    }
    started = try flag("started")
    held = try flag("held")
    let reportedRollback = try number("rollback", from: 0)
    dataSize = try number("data-size", from: 1).map(Int64.init)
    canClone = fields["clone"] != "no"
    switch fields["boot"] {
    case nil: boot = nil
    case "orange": boot = .orange
    case "green":
      guard let key = try digest("key") else { throw Unreadable(detail: "green without key") }
      boot = .green(key: key)
    case let other?: throw Unreadable(detail: "boot=\(other)")
    }
    rollback = boot == .orange ? nil : reportedRollback
    if let version = fields["android"], let system = try date("patch-system"),
      let vendor = try date("patch-vendor"), let bootPatch = try date("patch-boot"),
      boot != .orange
    {
      android = Android(
        version: String(version), patch: .init(system: system, vendor: vendor, boot: bootPatch))
    } else {
      android = nil
    }
    switch kind {
    case .confirmed:
      guard current != nil, boot != nil else {
        throw Unreadable(detail: "confirmed without current or boot")
      }
    case .pending:
      guard let current, let previous, boot != nil, current.number > previous.number,
        fields["attempts"] != nil
      else { throw Unreadable(detail: "pending without current, previous, attempts or boot") }
    default: break
    }
  }
}

/// Why an engine command ended, from its exit code and its last line on standard
/// error, `error: <subject>: <word>: <reason>`. Only the word is stable.
public struct EngineRefusal: Equatable, Sendable {
  public let status: Int32
  /// `verified boot`, `update`, `instance` or `android`. Nil if there was no such line.
  public let subject: String?
  public let word: String?
  /// For diagnostics only. It can contain paths, so never display it verbatim.
  public let reason: String?

  public init(status: Int32, lastError: String?) {
    self.status = status
    var fields: [Substring] = []
    if let lastError, lastError.hasPrefix("error: ") {
      var rest = lastError.dropFirst("error: ".count)
      // Exit 78 names the partition between the subject and the word.
      let boot = "verified boot: "
      if rest.hasPrefix(boot) {
        rest = rest.dropFirst(boot.count)
        let parts = Self.split(rest, into: 3)
        if parts.count == 3, parts.allSatisfy({ !$0.isEmpty }) {
          fields = ["verified boot"] + parts.dropFirst()
        }
      } else {
        fields = Self.split(rest, into: 3)
      }
    }
    let known = ["verified boot", "update", "instance", "android"]
    guard fields.count >= 2, known.contains(String(fields[0])) else {
      subject = nil
      word = nil
      reason = nil
      return
    }
    subject = String(fields[0])
    word = String(fields[1])
    reason = fields.count > 2 ? String(fields[2]) : nil
  }

  public init(status: Int32, subject: String? = nil, word: String? = nil, reason: String? = nil) {
    self.status = status
    self.subject = subject
    self.word = word
    self.reason = reason
  }

  private static func split(_ text: Substring, into count: Int) -> [Substring] {
    var parts: [Substring] = []
    var rest = text
    while parts.count < count - 1, let colon = rest.range(of: ": ") {
      parts.append(rest[..<colon.lowerBound])
      rest = rest[colon.upperBound...]
    }
    return parts + [rest]
  }

  /// The word, if the line named this subject.
  public func word(of subject: String) -> String? { self.subject == subject ? word : nil }

  /// A missing key, an incomplete log or a new engine error cannot justify
  /// discarding the disks on which Android has been running.
  static let imageErrors: Set<String> = [
    "missing", "malformed", "unsigned", "key", "signature", "hash", "flags", "rollback",
  ]

  var imageFailure: String? {
    guard status == 78, let word = word(of: "verified boot"), Self.imageErrors.contains(word)
    else { return nil }
    return word
  }

  /// Only a recognised response from update --revert can restore a suspended allowance.
  var confirmsRevertRefusal: Bool {
    guard let word, let reason, reason.contains(where: { !$0.isWhitespace }) else { return false }
    switch (status, subject) {
    case (78, "verified boot"):
      return word == "no-key" || Self.imageErrors.contains(word)
    case (80, "update"):
      return [
        "no-clone", "no-space", "pending", "older", "developer", "io", "not-pending", "not-unused",
      ]
      .contains(word)
    case (81, "instance"):
      return ["busy", "none", "old-layout", "new-layout", "damaged"].contains(word)
    default:
      return false
    }
  }
}

extension InstanceState {
  /// A restored pair still needs both versions protected, even while it cannot start.
  package var hasPendingUpdateForRemoval: Bool { kind == .pending || previous != nil }

  /// Only a classified reply can reach the independent vm.lock check.
  /// Never treat a launch failure, mixed output or an unknown exit as damage.
  static func forRemoval(_ result: InstanceEngine.Output, features: Set<String>) throws -> Self {
    let refused = PlayerError(InstanceText.cannotCheckRemoval)
    guard features.contains(EngineWord.instanceState) else { throw refused }
    let lines = result.output.split(whereSeparator: \.isNewline)
    let errors = result.errors.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("error:") }
    if result.status == 0 {
      guard lines.count == 1, errors.isEmpty, let state = try? Self(line: String(lines[0])) else {
        throw refused
      }
      switch state.kind {
      case .other: throw refused
      case .damaged(let reason?):
        if let recovery = InstanceRecovery(state.kind) {
          guard features.contains(EngineWord.instanceAdopt),
            recovery == .replaced || features.contains(EngineWord.instanceHeld)
          else { throw refused }
        } else if !["no-manifest", "manifest", "disks", "unknown-disks"].contains(reason) {
          throw refused
        }
      default: break
      }
      return state
    }
    guard result.status == 81, lines.isEmpty, errors.count == 1 else { throw refused }
    let refusal = EngineRefusal(status: result.status, lastError: result.lastError)
    switch refusal.word(of: "instance") {
    case "old-layout": return Self(kind: .oldLayout)
    case "new-layout": return Self(kind: .newLayout)
    case "damaged": return Self(kind: .damaged(reason: nil))
    case "busy": throw InstanceStore.engineBusy
    default: throw refused
    }
  }
}

/// A start can lose a race with a folder change after the last state query.
/// The exit word and the state reason describe the same recovery.
package enum InstanceRecovery: String, Sendable {
  case replaced
  case leftover

  package init?(_ kind: InstanceState.Kind) {
    switch kind {
    case .damaged(reason: "replaced-disks"): self = .replaced
    case .damaged(reason: "leftover-disks"): self = .leftover
    default: return nil
    }
  }

  package init?(_ refusal: EngineRefusal) {
    guard refusal.status == 81, let word = refusal.word(of: "instance") else { return nil }
    self.init(rawValue: word)
  }
}

/// The engine's answer to `update-confirm <current>`.
public enum ConfirmAnswer: Equatable, Sendable {
  /// The update is over, or was already. There is no way back.
  case confirmed
  /// The manifest could not be written. Still pending, and Android goes on.
  case notSaved(reason: String)
  /// The engine runs other disks than the app thought.
  case otherDisks
  /// The socket never opened. No command reached the engine.
  case cannotConnect
  /// The engine may have saved the confirmation before the reply was lost.
  case noReply
  case notStarted
  case noDataMilestone
  case replaced
  /// Any other refusal, such as an engine without the command.
  case refused(reason: String)

  public init(_ result: Result<Void, EngineError>, features: Set<String> = []) {
    switch result {
    case .success: self = .confirmed
    case .failure(.rejected(_, let reason)):
      if reason.hasPrefix("not saved") {
        self = .notSaved(reason: reason)
      } else if reason.hasPrefix("the current disks are ") {
        self = .otherDisks
      } else if features.contains(EngineWord.instanceHeld) {
        // Only the first part is stable. Never show engine details or paths.
        switch reason.components(separatedBy: ": ").first {
        case "Android has not started from these disks yet": self = .notStarted
        case "no data milestone": self = .noDataMilestone
        case "replaced": self = .replaced
        default: self = .refused(reason: reason)
        }
      } else {
        self = .refused(reason: reason)
      }
    case .failure(.cannotConnect): self = .cannotConnect
    case .failure(.disconnected), .failure(.transport), .failure(.closed),
      .failure(.protocolViolation), .failure(.noReply):
      self = .noReply
    case .failure(let error): self = .refused(reason: error.localizedDescription)
    }
  }
}

/// How far Android got in this boot, from the image's lines in the kernel's log.
/// `unlock` can come before `boot`. An image from before the milestones sends none.
public struct BootMilestones: OptionSet, Equatable, Sendable {
  public let rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }

  /// Android has started init.
  public static let start = BootMilestones(rawValue: 1)
  /// It has opened and mounted the data disk.
  public static let data = BootMilestones(rawValue: 2)
  /// It has finished booting.
  public static let boot = BootMilestones(rawValue: 4)
  /// It has been unlocked for the first time, or has no lock.
  public static let unlock = BootMilestones(rawValue: 8)

  /// Nil for any other event line.
  public init?(event line: String) {
    switch line {
    case "milestone start": self = .start
    case "milestone data": self = .data
    case "milestone boot": self = .boot
    case "milestone unlock": self = .unlock
    default: return nil
    }
  }
}
