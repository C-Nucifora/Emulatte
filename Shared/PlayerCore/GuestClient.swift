import APKInspector
import Darwin
import AppLaunchers
import EngineClient
import Foundation

public enum GuestError: LocalizedError, Sendable {
  case unavailable
  case transport(Int32)
  case invalidReply
  case replyTooLarge
  case locked
  /// Android does not allow the guest service as an install source.
  case gameDataRefused
  /// The guest service is allowed, but started before it was.
  case gameDataNeedsRestart
  case gameDataChanged
  case installAborted
  case logCooldown
  case rejected(String)

  package var isUnknownOperation: Bool {
    if case .rejected("unknown operation") = self { true } else { false }
  }

  public var errorDescription: String? {
    switch self {
    case .unavailable: "Android hasn't opened the guest service on port 5701."
    case .transport(ETIMEDOUT): "Android didn't answer in time. Try again, or restart Android."
    case .transport(let code): "Guest connection failed. \(String(cString: strerror(code)))"
    case .replyTooLarge: "Android sent more information than Emulatte could read. Restart Android and try again."
    case .invalidReply: "Android sent an invalid response. Check the guest service version."
    case .locked: "Unlock Android in the Android System window, then try again."
    case .gameDataRefused:
      "Allow Emulatte Guest Service to install unknown apps, then restart Android."
    case .gameDataNeedsRestart: "Restart Android so that it can copy game data."
    case .gameDataChanged: "The app changed while Emulatte was checking its game data."
    case .installAborted: "Installation was cancelled in Android."
    case .logCooldown:
      "If the last Android log request finished, wait one minute before trying again. If it was interrupted, wait six minutes."
    case .rejected(let reason): AndroidMessage.quoted(reason)
    }
  }

  /// Use the code for known refusals. The guest's wording can change.
  static func rejection(_ reason: String, code: String?) -> GuestError {
    switch code {
    case "refused": .gameDataRefused
    case "unavailable": .gameDataNeedsRestart
    case "app_changed": .gameDataChanged
    case "aborted": .installAborted
    case "log_cooldown": .logCooldown
    default: .rejected(reason)
    }
  }
}

public struct GuestApp: Codable, Hashable, Identifiable, Sendable {
  public let package: String
  /// The full class name, however Android spells it.
  public let activity: String
  public let label: String
  /// Android's `ApplicationInfo.category`, or -1 if the app declares none.
  public let category: Int
  /// Empty if the package has no version name.
  public let versionName: String
  /// Zero if an older guest did not send one.
  public let versionCode: Int64
  /// Older guests do not distinguish built-in apps.
  public let system: Bool?
  public var id: String { package + "/" + activity }

  public init(
    package: String, activity: String, label: String, category: Int = -1,
    versionName: String = "", versionCode: Int64 = 0, system: Bool? = nil
  ) {
    self.package = package
    self.activity = LauncherApp.fullActivity(activity, package: package)
    self.label = label
    self.category = category
    self.versionName = versionName
    self.versionCode = versionCode
    self.system = system
  }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      package: try values.decode(String.self, forKey: .package),
      activity: try values.decode(String.self, forKey: .activity),
      label: try values.decode(String.self, forKey: .label),
      category: try values.decodeIfPresent(Int.self, forKey: .category) ?? -1,
      versionName: try values.decodeIfPresent(String.self, forKey: .versionName) ?? "",
      versionCode: try values.decodeIfPresent(Int64.self, forKey: .versionCode) ?? 0,
      system: try values.decodeIfPresent(Bool.self, forKey: .system))
  }
}

public struct GuestIcon: Sendable {
  public let png: Data
  /// True for an opaque square that fills to its edges and needs a shape cut
  /// from it. False for older guests, which mask the icon themselves.
  public let adaptive: Bool
}

public struct GuestImageInfo: Decodable, Equatable, Sendable {
  public let revision: String
  public let payloadSHA256: String
  public let stockBuild: String
  public let fingerprint: String
  public let release: String
  public let sdk: String
  public let type: String
  public let securityPatch: String
  public let features: [String]?
}

public struct GuestDisplay: Decodable, Sendable {
  public let id: Int
  public let uniqueID: String
  public let port: Int
  public let width: Int
  public let height: Int
}

public struct GuestClient: Sendable {
  public let route: EngineRoute
  /// How long Android may take to answer a request that needs nobody's consent.
  /// A busy phone can take many seconds, so this only ends the wait for a dead one.
  var replyTimeout = GuestLimits.reply

  /// The same client for somebody who can't wait as long as usual.
  public func answering(within limit: Duration) -> Self {
    var client = self
    client.replyTimeout = limit
    return client
  }

  public init(runtime: URL) {
    self.init(route: .runtime(runtime.path))
  }

  public init(route: EngineRoute) { self.route = route }

  /// Lab images use this. Their engine is a development one, with named sockets.
  var labSocketPath: String {
    guard case .runtime(let folder) = route else { return "" }
    return "\(folder)/vsock.sock"
  }

  public typealias Library = (sdk: Int, apps: [GuestApp], installPrompt: Bool)

  public func list() async throws -> Library {
    let reply = try await call(Request(op: "list"))
    guard let sdk = reply.sdk, sdk > 0, let apps = reply.apps else { throw GuestError.invalidReply }
    return (sdk, apps, reply.installPrompt == true)
  }

  public func imageInfo() async throws -> GuestImageInfo {
    guard let image = try await call(Request(op: "image.info")).image else {
      throw GuestError.invalidReply
    }
    return image
  }

  /// Guests can predate either the field or the whole request. Returns nil if Android gave no
  /// usable answer, which says nothing about the image.
  public func imageFeatures() async throws -> Set<String>? {
    do {
      return Set(try await imageInfo().features ?? [])
    } catch GuestError.replyTooLarge {
      throw GuestError.replyTooLarge
    } catch GuestError.invalidReply {
      throw GuestError.invalidReply
    } catch GuestError.rejected("unknown operation") {
      return []
    } catch {
      return nil
    }
  }

  public func displays() async throws -> [GuestDisplay] {
    try await Self.emptyIfRefused {
      guard let displays = try await call(Request(op: "displays")).displays else {
        throw GuestError.invalidReply
      }
      return displays
    }
  }

  /// A window with a connection of its own gets this refusal for as long as Android
  /// doesn't list its display, whatever it asks. Every image knows how to list
  /// displays, so here it can't mean anything else.
  static func emptyIfRefused<Display>(_ list: () async throws -> [Display]) async throws -> [Display] {
    do { return try await list() } catch let error as GuestError where error.isUnknownOperation {
      return []
    }
  }

  public func launch(_ app: GuestApp, display: Int) async throws {
    _ = try await call(
      Request(op: "launch", package: app.package, activity: app.activity, display: display))
  }

  /// A reply means Android accepted the request. Wait for the engine to
  /// exit before unlocking or moving any instance files.
  public func shutdown() async throws {
    _ = try await call(Request(op: "shutdown"))
  }

  /// A paused Android can't shut down, so resume it first. Resuming also queues
  /// behind a pause that is under way, and does nothing to an Android that runs.
  /// An engine that no longer answers may still carry the request. So it can't
  /// block a shutdown for longer than this. The 5 s is a guess.
  public func shutdown(
    resuming engine: EngineControl?, within timeout: Duration = .seconds(5)
  ) async throws {
    try? await engine?.perform(.resume, timeout: timeout)
    try Task.checkCancellation()
    try await shutdown()
  }

  public func clipboardText() async throws -> String {
    guard let text = try await call(Request(op: "clipboard.get")).text, !text.isEmpty else {
      throw GuestError.invalidReply
    }
    return text
  }

  @MainActor
  public func setClipboardText(
    _ text: String, validate: @MainActor () throws -> Void = {}
  ) async throws {
    guard !text.isEmpty else { throw PlayerError("Copy text on this Mac first.") }
    try await writeClipboard(text, validate: validate) { socket in
      _ = try Self.decodeReply(Self.readFrame(socket), operation: "clipboard.set")
    }
  }

  public func icon(package: String) async throws -> Data {
    guard let png = try await call(Request(op: "icon", package: package)).png else {
      throw GuestError.invalidReply
    }
    return png
  }

  /// Asks for a square of `size` pixels, from 48 to 1024. Older guests ignore
  /// the size and send 192.
  public func icon(package: String, size: Int) async throws -> GuestIcon {
    let reply = try await call(Request(op: "icon", package: package, size: size))
    guard let png = reply.png else { throw GuestError.invalidReply }
    return GuestIcon(png: png, adaptive: reply.adaptive ?? false)
  }

  public struct InstallPrompt: Sendable {
    let supported: Bool
    let show: @Sendable () -> Void

    public init(supported: Bool, show: @escaping @Sendable () -> Void) {
      self.supported = supported
      self.show = show
    }
  }

  /// Game data progress starts after Android confirms the APKs. Pass the failure of an earlier try
  /// with this archive to skip the files it copied. Progress includes them.
  public func install(
    _ archive: PackageArchive, guestSDK: Int = PackageArchive.guestSDK,
    resuming earlier: GameDataFailure? = nil,
    prompt: InstallPrompt? = nil,
    gameDataProgress: @escaping @Sendable (UInt64) -> Void = { _ in }
  ) async throws {
    let summary = archive.summary
    if let issue = summary.compatibility(forSDK: guestSDK).first(where: \.isBlocking) {
      throw PlayerError(issue.message)
    }
    if summary.hasLooseExpansions {
      throw PlayerError("Choose an XAPK that includes the game data.")
    }
    let parts = summary.parts.map { Part(name: $0.installName, size: $0.size) }
    guard !parts.isEmpty, Set(parts.map(\.name)).count == parts.count,
      parts.allSatisfy({ $0.size > 0 && $0.size <= Int64.max })
    else { throw PlayerError("This archive contains invalid or duplicate APK parts.") }
    try Task.checkCancellation()
    let reply = try await call(
      Request(
        op: "install", package: summary.packageName, parts: parts,
        installPrompt: prompt?.supported == true ? true : nil),
      archive: archive, prompt: prompt)
    guard reply.event == nil else { throw GuestError.invalidReply }
    if !summary.obbFiles.isEmpty {
      try await installGameData(archive, resuming: earlier, progress: gameDataProgress)
    }
  }

  struct Part: Encodable, Sendable {
    let name: String
    let size: UInt64
  }

  struct Request: Encodable, Sendable {
    let v = 1
    let op: String
    var package: String?
    var size: Int?
    var name: String?
    var activity: String?
    var display: Int?
    var parts: [Part]?
    var installPrompt: Bool?
    var text: String?
  }

  struct Reply: Decodable, Sendable {
    let v: Int
    let ok: Bool
    let error: String?
    let code: String?
    let sdk: Int?
    let installPrompt: Bool?
    let event: String?
    let apps: [GuestApp]?
    let image: GuestImageInfo?
    let versionCode: Int64?
    let updated: Int64?
    let files: [GuestObbFile]?
    let free: UInt64?
    let displays: [GuestDisplay]?
    let png: Data?
    let adaptive: Bool?
    let text: String?
  }

  func call(
    _ request: Request, archive: PackageArchive? = nil, prompt: InstallPrompt? = nil
  ) async throws -> Reply {
    let body = try await exchange(
      JSONEncoder().encode(request), archive: archive, prompt: prompt,
      timeout: archive == nil ? replyTimeout : nil)
    let reportsLock = request.op == "launch" || request.op == "install" || request.op.hasPrefix("obb.")
    return try Self.decodeReply(body, operation: request.op, reportsLock: reportsLock)
  }

  /// Keep blocking I/O off Swift's cooperative pool. Pass no timeout for a request
  /// that shows a prompt. Cancelling the task closes the connection Android is
  /// waiting on.
  func exchange(
    _ payload: Data, archive: PackageArchive? = nil, prompt: InstallPrompt? = nil,
    timeout: Duration?
  ) async throws -> Data {
    guard payload.count <= 1 << 20 else {
      throw PlayerError("The request exceeds the guest's 1 MiB limit.")
    }
    let socket = GuestSocket()
    let deadline = socket.expire(after: timeout)
    defer { deadline?.cancel() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            try socket.connect(route)
            var size = UInt32(payload.count).bigEndian
            try socket.write(withUnsafeBytes(of: &size) { Data($0) })
            try socket.write(payload)
            if let archive {
              for part in archive.summary.parts {
                var remaining = part.size
                try archive.stream(part) { data in
                  guard data.count <= remaining else {
                    throw PlayerError("An APK changed during installation.")
                  }
                  if socket.replyAvailable {
                    _ = try Self.decodeReply(Self.readFrame(socket), reportsLock: true)
                    throw GuestError.invalidReply
                  }
                  do {
                    try socket.write(data)
                  } catch {
                    // A rejection can arrive between the peek and a blocked write.
                    if !socket.isCancelled && socket.replyAvailable {
                      _ = try Self.decodeReply(Self.readFrame(socket), reportsLock: true)
                      throw GuestError.invalidReply
                    }
                    throw error
                  }
                  remaining -= UInt64(data.count)
                }
                guard remaining == 0 else {
                  throw PlayerError("An APK ended before the declared size.")
                }
              }
            }
            // Older guests send only a final reply. The last write is the closest
            // observable point to Android committing the session on those images.
            if let prompt, !prompt.supported, !socket.replyAvailable { prompt.show() }
            var frame = try Self.readFrame(socket)
            if let prompt, prompt.supported {
              var shown = false
              while let event = try Self.decodeReply(frame, reportsLock: true).event {
                guard event == "installPrompt" else { throw GuestError.invalidReply }
                if !shown { prompt.show() }
                shown = true
                frame = try Self.readFrame(socket)
              }
            }
            continuation.resume(returning: frame)
          } catch {
            continuation.resume(throwing: socket.isCancelled ? CancellationError() : error)
          }
        }
      }
    } onCancel: {
      socket.cancel()
    }
  }

  private static func readFrame(_ socket: GuestSocket) throws -> Data {
    let count = try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
    guard count > 0 else { throw GuestError.invalidReply }
    guard count <= 16 << 20 else { throw GuestError.replyTooLarge }
    return try socket.read(count)
  }

  static func checkReply(_ body: Data, operation: String) throws -> CheckedJSON {
    do { return try GuestReplyScan.check(body, operation: operation) }
    catch JSONScan.Failure.tooLarge { throw GuestError.replyTooLarge }
    catch { throw GuestError.invalidReply }
  }

  private static func decodeReply(_ body: Data, operation: String = "install", reportsLock: Bool = false) throws -> Reply {
    let document = try checkReply(body, operation: operation)
    guard let reply = try? document.decode(Reply.self), reply.v == 1 else {
      throw GuestError.invalidReply
    }
    guard reply.ok else {
      if reportsLock && reply.code == "locked" { throw GuestError.locked }
      throw GuestError.rejection(reply.error ?? "Android declined the request.", code: reply.code)
    }
    return reply
  }
}
