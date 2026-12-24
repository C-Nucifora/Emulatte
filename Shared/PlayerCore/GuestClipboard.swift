import Foundation

/// The pasteboard can change during a read. Only inspect one new item, and
/// check its types before asking a pasteboard owner to materialize the text.
public struct GuestClipboardChanges: Sendable {
  public static let maxTextBytes = 1 << 20
  private var count: Int?

  public init() {}

  public mutating func reset(to changeCount: Int) { count = changeCount }

  public mutating func shouldRead(_ changeCount: Int, isKey: Bool) -> Bool {
    defer { count = isKey ? changeCount : nil }
    return isKey && count != nil && count != changeCount
  }

  public static func allowsText(types: [String]) -> Bool {
    types.contains("public.utf8-plain-text")
      && !types.contains("public.file-url")
      && !types.contains("org.nspasteboard.ConcealedType")
      && !types.contains("org.nspasteboard.TransientType")
  }

  public static func fits(_ text: String) -> Bool {
    !text.isEmpty && text.utf8.count <= maxTextBytes
  }
}

public enum GuestClipboardEvent: Equatable, Sendable {
  case ready
  case changed(seq: Int, text: String)
  case disconnected
}

public actor GuestClipboardSession {
  private let guest: GuestClient
  public private(set) var isSupported = true

  public init(guest: GuestClient) { self.guest = guest }

  public func watch(_ receive: @escaping @Sendable (GuestClipboardEvent) async -> Void)
    async throws
  {
    guard isSupported else { return }
    do {
      try await guest.withSharingRequest(WatchRequest()) { socket in
        var next = 0
        while true {
          let reply = try await SharingReply.read(socket)
          switch reply.event {
          case "ready" where next == 0:
            next = 1
            await receive(.ready)
          case "changed" where next > 0:
            guard reply.seq == next, let text = reply.text, GuestClipboardChanges.fits(text) else {
              throw GuestError.invalidReply
            }
            await receive(.changed(seq: next, text: text))
            next += 1
          case "disconnected" where next > 0:
            await receive(.disconnected)
            return
          default: throw GuestError.invalidReply
          }
        }
      }
    } catch SharingError.unknownOperation {
      isSupported = false
    }
  }

  private struct WatchRequest: Encodable {
    let v = 1
    let op = "clipboard.watch"
  }
}
