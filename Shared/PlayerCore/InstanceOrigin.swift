import Foundation

/// The engine starts no instance whose folders are not the ones it made. They may
/// have been copied, moved to another disk or restored. Only a person knows which,
/// and whether an older state is meant.
public enum InstanceOrigin {
  public enum Answer: Equatable, Sendable {
    /// Moved or restored. It stays the same device.
    case original
    /// The original goes on living elsewhere.
    case copy
  }

  public struct Refused: LocalizedError, Equatable, Sendable {
    public let id: UUID
    /// What the engine said when it refused. The answer is about this state.
    let state: InstanceState
    let renewsIdentifiers: Bool

    /// For a start that nobody asked for, or a refusal that the answer didn't settle.
    public var errorDescription: String? {
      "Emulatte didn’t open this Android because its folder may have been copied, moved or restored. Nothing was changed. Start Android yourself to choose whether it’s a copy or the original."
    }
  }

  public struct Answered: Equatable, Sendable {
    let refused: Refused
    let answer: Answer
  }

  /// Asks at most once, and only about this refusal. Nil after Cancel. Without
  /// `ask` the refusal is an error like any other.
  @MainActor
  public static func settle<Value: Sendable>(
    _ attempt: @MainActor (Answered?) async throws -> Value,
    ask: (@MainActor (Refused) async -> Answer?)?
  ) async throws -> Value? {
    do {
      return try await attempt(nil)
    } catch let refused as Refused {
      guard let ask else { throw refused }
      guard let answer = await ask(refused) else { return nil }
      return try await attempt(Answered(refused: refused, answer: answer))
    }
  }

  public static let openOriginal = "Open as Original"
  public static let openCopy = "Open as Copy"

  public static func title(name: String) -> String { "Is \(name) a copy or the original?" }

  public static func explanation(_ refused: Refused) -> String {
    var original =
      "Choose \(openOriginal) if you moved or restored it and don’t use it anywhere else. It stays the same device. A backup brings back the apps and data from when it was made."
    // The engine learned to tell folders apart while this update waited.
    if refused.state.previous != nil {
      original += " Also choose this if you only updated Emulatte while an Android update was waiting."
    }
    let copy =
      refused.renewsIdentifiers
      ? "This copy gets new device identifiers, and apps may ask you to sign in again."
      : "Both keep the same device identifiers."
    return """
      Emulatte doesn’t recognize the folder of this Android. It may have been copied, moved to another disk or restored from a backup.

      \(original)

      Choose \(openCopy) if you still use the original. \(copy)
      """
  }
}

extension InstanceTools {
  /// Any other damage keeps its own message.
  func checkOrigin(of id: UUID, _ state: InstanceState) throws {
    guard features.contains(EngineWord.instanceAdopt),
      state.kind == .damaged(reason: "replaced-disks")
    else { return }
    throw InstanceOrigin.Refused(
      id: id, state: state, renewsIdentifiers: features.contains(EngineWord.instanceIdentity))
  }

  /// Tells the engine what a person said about an instance that it refused.
  func adopt(_ answered: InstanceOrigin.Answered) throws {
    try boot.checkEngine(identity: identity, features: features)
    guard features.contains(EngineWord.instanceAdopt) else { throw answered.refused }
    let folder = store.directory(answered.refused.id)
    let lock = try InstanceLock(folder: folder)
    defer { withExtendedLifetime(lock) {} }
    guard try engine.state(of: folder) == answered.refused.state else {
      throw PlayerError("This Android instance changed while Emulatte was asking. Nothing was changed. Try again.")
    }
    let refusal = try withKeyFile { key in
      try engine.adopt(
        instance: folder, key: key,
        copy: answered.answer == .copy && features.contains(EngineWord.instanceIdentity),
        minimumRollback: boot.minimumRollback)
    }
    if let refusal {
      throw PlayerError(
        BootFailure.message(refusal, wasRunning: false) ?? InstanceText.refusedStart(refusal)
          ?? "Emulatte couldn’t open this Android instance. \(RuntimeLabels.retryStart)")
    }
  }
}
