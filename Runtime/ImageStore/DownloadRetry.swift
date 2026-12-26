import Foundation

/// A download failure that another try can get past.
struct PassingFailure: Error {}

/// A chunk is the long, resumable part, so a failure that can pass gets six tries there, waiting
/// 1, 2, 4, 8 and 16 s, to ride out a short loss of Wi-Fi. The manifest keeps three: a person is
/// waiting to hear whether there is a download. With no network each try fails at once and they
/// hear after 3 s, but three tries that time out take about 183 s. Any other download failure gets
/// three too. The numbers are judgement, not measured.
enum DownloadRetry {
  static let chunkTries = 6
  static let otherTries = 3

  /// A dropped or slow connection, or a network that is changing.
  static let passingCodes: Set<URLError.Code> = [
    .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
    .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed,
  ]

  /// 408, 429 and 5xx say to try later. Other answers stay as they are.
  static func passes(status: Int) -> Bool {
    status == 408 || status == 429 || (500...599).contains(status)
  }

  /// `passingTries` is for `PassingFailure`, and `isOther` says which other errors are worth
  /// `otherTries`. The last error
  /// is thrown as it came. This limits how often `operation` runs, not how long one run takes.
  static func run<T>(
    passingTries: Int, backoff: (Duration) async throws -> Void, isOther: (any Error) -> Bool,
    _ operation: () async throws -> T
  ) async throws -> T {
    var made = 1
    while true {
      try Task.checkCancellation()
      do {
        return try await operation()
      } catch {
        let tries = error is PassingFailure ? passingTries : isOther(error) ? otherTries : 1
        guard made < tries else { throw error }
      }
      try await backoff(.seconds(1 << (made - 1)))
      made += 1
    }
  }
}
