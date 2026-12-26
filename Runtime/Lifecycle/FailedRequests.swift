import Foundation

/// The launcher requests that failed, until their launcher exits.
///
/// A launcher asks again until it hears the answer. It can have two requests
/// out, one from before the person answered its question and one with that
/// answer, so each is remembered by itself.
public struct FailedRequests: Sendable {
  private var tokens: [Int32: Set<UUID>] = [:]

  public init() {}

  public mutating func insert(_ token: UUID, of pid: Int32) { tokens[pid, default: []].insert(token) }
  public func contains(_ token: UUID, of pid: Int32) -> Bool { tokens[pid]?.contains(token) == true }
  public mutating func forget(_ pid: Int32) { tokens[pid] = nil }
}
