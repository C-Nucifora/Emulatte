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

public actor GuestOfferSession {
  private let guest: GuestClient
  public private(set) var isSupported = true

  public init(guest: GuestClient) { self.guest = guest }

  public func send(
    _ content: GuestOffer, package: String, display: Int,
    progress: @escaping @Sendable (Int, String) async -> Void = { _, _ in }
  ) async throws {
    let files = GuestFiles(socketPath: guest.socketPath)
    try await send(content, package: package, display: display, progress: progress) {
      try await files.send($0)
    }
  }

  func send(
    _ content: GuestOffer, package: String, display: Int,
    progress: @Sendable (Int, String) async -> Void,
    importFile: @Sendable (URL) async throws -> String
  ) async throws {
    guard isSupported else { return }
    try Task.checkCancellation()
    var request = Request(package: package, display: display)
    switch content {
    case .text(let text):
      guard !text.isEmpty else { throw PlayerError("Drop some plain text.") }
      request.text = text
    case .files(let urls):
      try GuestOffer.validate(urls)
      var names: [String] = []
      for url in urls {
        try Task.checkCancellation()
        await progress(names.count + 1, url.lastPathComponent)
        try Task.checkCancellation()
        names.append(try await importFile(url))
      }
      request.files = names
    }

    try Task.checkCancellation()
    do {
      try await guest.withSharingRequest(request) { socket in
        _ = try await SharingReply.read(socket)
      }
    } catch SharingError.unknownOperation {
      isSupported = false
    }
  }

  private struct Request: Encodable {
    let v = 1
    let op = "content.offer"
    let package: String
    let display: Int
    var files: [String]?
    var text: String?
  }
}
