#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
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
    fileprivate let folders: Folders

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

      Either choice turns off accessibility sharing for this Android. You can allow it again in \(RuntimeLabels.page).
      """
  }

  /// The engine can report the same disk numbers after a restore. Keep the
  /// directories open across the question so their inodes cannot be reused.
  fileprivate final class Folders: Sendable, Equatable {
    static func == (lhs: Folders, rhs: Folders) -> Bool { lhs === rhs }

    let instance: InstanceFolder
    private let manifest: ManifestStamp
    private let disks: [String: InstanceFolder]
    private static let changed = PlayerError(
      "Emulatte couldn’t confirm this Android’s disks. Nothing was changed. Check its folder and try again.")

    /// Check for a replacement or an in-place edit without reading the engine's file.
    private struct ManifestStamp: Equatable, Sendable {
      let device: dev_t
      let inode: ino_t
      let size: off_t
      let seconds: Int
      let nanoseconds: Int

      init(in folder: URL) throws {
        var info = stat()
        guard lstat(folder.appending(path: "instance.manifest").path, &info) == 0,
          info.st_mode & S_IFMT == S_IFREG else { throw Folders.changed }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        #if canImport(Darwin)
          let changed = info.st_ctimespec
        #else
          let changed = info.st_ctim
        #endif
        seconds = changed.tv_sec
        nanoseconds = changed.tv_nsec
      }
    }

    /// Adoption can also retire folders left by an interrupted update.
    private static func diskNames(in folder: URL) throws -> Set<String> {
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { throw changed }
      return Set(names.filter { name in
        let digits = name.drop(while: { !$0.isNumber }).prefix(while: \.isNumber)
        guard let number = UInt64(digits) else { return false }
        return name == "disks-\(number)" || name == ".disks-\(number).new"
      })
    }

    init(in folder: URL, state: InstanceState) throws {
      instance = try InstanceFolder(folder)
      manifest = try ManifestStamp(in: folder)
      let names = try Self.diskNames(in: folder)
      guard let current = state.current, names.contains("disks-\(current.number)") else { throw Self.changed }
      if let previous = state.previous, !names.contains("disks-\(previous.number)") { throw Self.changed }
      disks = try Dictionary(uniqueKeysWithValues: names.map { name in
        (name, try InstanceFolder(folder.appending(component: name)))
      })
      try check(in: folder)
    }

    func check(in folder: URL) throws {
      try instance.check(folder)
      guard try Self.diskNames(in: folder) == Set(disks.keys) else { throw Self.changed }
      for (name, disk) in disks { try disk.check(folder.appending(component: name)) }
      guard try ManifestStamp(in: folder) == manifest else { throw Self.changed }
      try instance.check(folder)
    }
  }
}

extension InstanceTools {
  /// Any other damage keeps its own message.
  func checkOrigin(of id: UUID, _ state: InstanceState) throws {
    guard features.contains(EngineWord.instanceAdopt),
      state.kind == .damaged(reason: "replaced-disks")
    else { return }
    guard state.held != true else { throw InstanceStore.engineBusy }
    throw InstanceOrigin.Refused(
      id: id, state: state, renewsIdentifiers: features.contains(EngineWord.instanceIdentity),
      folders: try .init(in: store.directory(id), state: state))
  }

  /// Tells the engine what a person said about an instance that it refused.
  func adopt(_ answered: InstanceOrigin.Answered, defaults: UserDefaults = .standard) throws {
    try boot.checkEngine(identity: identity, features: features)
    let refused = answered.refused
    guard features.contains(EngineWord.instanceAdopt), features.contains(EngineWord.instanceState) else {
      throw refused
    }
    let folder = store.directory(refused.id)
    let lock = try InstanceLock(folder: folder, checking: refused.folders.instance)
    defer { withExtendedLifetime(lock) {} }
    let state = try engine.state(of: folder)
    guard state.held != true else { throw InstanceStore.engineBusy }
    guard state == refused.state, refused.renewsIdentifiers == features.contains(EngineWord.instanceIdentity) else {
      throw PlayerError("This Android instance changed while Emulatte was asking. Nothing was changed. Try again.")
    }
    let refusal = try withKeyFile { key in
      try refused.folders.check(in: folder)
      try Task.checkCancellation()
      // A restored disk can predate a revocation. Even a failed command may
      // have changed which disks start next.
      AccessibilityConsent.withdraw(managedInstance: refused.id, defaults: defaults)
      return try engine.adopt(
        instance: folder, key: key,
        copy: answered.answer == .copy && refused.renewsIdentifiers,
        minimumRollback: boot.minimumRollback)
    }
    if let refusal {
      throw PlayerError(
        BootFailure.message(refusal, wasRunning: false) ?? InstanceText.refusedStart(refusal)
          ?? "Emulatte couldn’t open this Android instance. \(RuntimeLabels.retryStart)")
    }
  }
}
