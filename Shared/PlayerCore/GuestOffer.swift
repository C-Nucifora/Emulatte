import EngineClient
import Foundation

public enum GuestOfferError: Error {
  case unsupported
}

public enum GuestOffer: Sendable {
  case text(String)
  case files([URL])

  public static func validate(_ urls: [URL]) throws {
    guard !urls.isEmpty else { throw PlayerError("Drop one or more files.") }
    for url in urls {
      let values = try? url.resourceValues(forKeys: [
        .isRegularFileKey, .isAliasFileKey, .isSymbolicLinkKey, .isPackageKey,
      ])
      guard url.isFileURL, values?.isRegularFile == true, values?.isAliasFile != true,
        values?.isSymbolicLink != true, values?.isPackage != true
      else {
        throw PlayerError("Drop regular files. Folders, packages, links and aliases can't be sent.")
      }
    }
  }
}

private struct OfferRequest: Encodable {
  let v = 1
  let op = "content.offer"
  let package: String
  let display: Int
  var files: [String]?
  var text: String?
}

extension GuestClient {
  /// Offers text, or files that are in Android Downloads already.
  package func offer(
    files: [String]?, text: String?, package: String, display: Int
  ) async throws {
    let request = OfferRequest(package: package, display: display, files: files, text: text)
    // Android only starts the app with it. That needs nobody's consent.
    try await withSharingRequest(request, timeout: replyTimeout) { socket in
      _ = try await SharingReply.read(socket)
    }
  }
}

public actor GuestOfferSession {
  private let guest: GuestClient
  /// A launcher's way to the manager, which imports and offers for it.
  private let link: ManagerLink?
  public private(set) var isSupported = true

  public init(guest: GuestClient, link: ManagerLink? = nil) {
    self.guest = guest
    self.link = link
  }

  public func send(
    _ content: GuestOffer, package: String, port: Int,
    progress: @escaping @Sendable (Int, String) async -> Void = { _, _ in }
  ) async throws {
    if let link { return try await send(content, over: link, progress: progress) }
    let files = GuestFiles(route: guest.route)
    try await send(content, package: package, port: port, progress: progress) {
      try await files.send($0)
    }
  }

  /// The manager knows the app and its display, so neither goes with this.
  private func send(
    _ content: GuestOffer, over link: ManagerLink,
    progress: @Sendable (Int, String) async -> Void
  ) async throws {
    try Task.checkCancellation()
    switch content {
    case .text(let text):
      guard !text.isEmpty else { throw PlayerError("Drop some plain text.") }
      guard text.utf8.count <= 1 << 20 else {
        throw PlayerError("The text is longer than 1 MiB.")
      }
      try await link.request(.deliver(text: text))
    case .files(let urls):
      try GuestOffer.validate(urls)
      try await withTaskCancellationHandler {
        do {
          for (index, url) in urls.enumerated() {
            await progress(index + 1, url.lastPathComponent)
            try Task.checkCancellation()
            try await copy(url, after: index, of: urls.count) { file in
              try await link.request(.importFile(try GuestFiles.open(file)))
            }
          }
          try Task.checkCancellation()
          try await link.request(.deliver(text: nil))
        } catch {
          // Otherwise the files so far would go with the next drop.
          link.post(.cancelDrop) { _ in }
          throw error
        }
      } onCancel: {
        link.post(.cancelDrop) { _ in }
      }
    }
  }

  /// The window needs the original connection error for diagnostics and recovery advice.
  package struct InterruptedCopy: Error {
    package let cause: any Error
    package let message: String
  }

  /// A file can disappear after validation. The manager also reports a short
  /// read as a failed import, without saying whether Android saved a copy.
  private func copy<Value: Sendable>(
    _ url: URL, after saved: Int, of total: Int, using send: @Sendable (URL) async throws -> Value
  ) async throws -> Value {
    do {
      return try await send(url)
    } catch {
      try Task.checkCancellation()
      let name = InstanceText.isolatedFileName(url.lastPathComponent)
      let progress = saved > 0 ? " Android confirmed saving \(saved) of \(total) files." : ""
      let unverified = "Emulatte couldn’t verify the copy of “\(name)”."
      let reason: String
      switch error {
      case let failure as POSIXError where failure.code == .ENOENT:
        reason = "Emulatte couldn’t find “\(name)” on this Mac."
      case EngineError.connectionRefused(result: LinkRefusal.failed.rawValue), is CancellationError:
        reason = unverified
      case GuestError.locked:
        // A lock during import doesn't imply all the files are in Downloads.
        reason = "Unlock Android System to copy “\(name)”."
      case let failure as PlayerError:
        reason = "Emulatte couldn’t copy “\(name)”. \(failure.message)"
      case GuestError.rejected:
        reason = "Emulatte couldn’t copy “\(name)”. \(error.localizedDescription)"
      case is GuestError, is EngineError:
        throw InterruptedCopy(cause: error, message: unverified + progress)
      default: throw error
      }
      throw PlayerError(reason + progress)
    }
  }

  func send(
    _ content: GuestOffer, package: String, port: Int,
    progress: @Sendable (Int, String) async -> Void,
    importFile: @Sendable (URL) async throws -> String
  ) async throws {
    guard isSupported else { return }
    try Task.checkCancellation()
    var offeredText: String?
    var offeredFiles: [String]?
    switch content {
    case .text(let text):
      guard !text.isEmpty else { throw PlayerError("Drop some plain text.") }
      offeredText = text
    case .files(let urls):
      try GuestOffer.validate(urls)
      var names: [String] = []
      for url in urls {
        try Task.checkCancellation()
        await progress(names.count + 1, url.lastPathComponent)
        try Task.checkCancellation()
        let name = try await copy(url, after: names.count, of: urls.count, using: importFile)
        names.append(name)
      }
      offeredFiles = names
    }

    try Task.checkCancellation()
    // With named sockets there is no manager to look up the display. Android can
    // give this port a new ID while the files are being copied.
    let states = try await guest.displayStates()
    try Task.checkCancellation()
    guard let display = GuestDisplayState.confirmed(on: port, in: states) else {
      throw PlayerError("Emulatte couldn’t identify this window’s Android display.")
    }
    do {
      try await guest.offer(
        files: offeredFiles, text: offeredText, package: package, display: display.id)
    } catch SharingError.unknownOperation {
      isSupported = false
    }
  }
}

extension ManagerLink {
  /// Asks and turns a refusal into an error with the sentence for it.
  package func request(_ request: LinkRequest) async throws {
    if case .refused(let code) = try await answer(to: request) { throw Self.error(for: code) }
  }

  /// The panels in use. This also makes sure that Android still lists the app.
  package func occupiedPanels() async throws -> Set<Int> {
    switch try await answer(to: .freePanels) {
    case .panels(let used): return used
    case .refused(let code): throw Self.error(for: code)
    default: throw GuestError.invalidReply
    }
  }

  private func answer(to request: LinkRequest) async throws -> LinkAnswer {
    do {
      return try await ask(request)
    } catch EngineError.noReply {
      throw PlayerError(LauncherText.noAnswer)
    }
  }

  private static func error(for code: UInt8) -> any Error {
    switch LinkRefusal(rawValue: code) {
    // The window asks for the unlock, and a drop says where its files are.
    case .locked: return GuestError.locked
    case .cannotOpen: return GuestOfferError.unsupported
    default: return EngineError.connectionRefused(result: code)
    }
  }
}
