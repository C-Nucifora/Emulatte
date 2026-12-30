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
            try await link.request(.importFile(try GuestFiles.open(url)))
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
        names.append(try await importFile(url))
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
