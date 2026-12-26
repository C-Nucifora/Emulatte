import Foundation

/// A download failure that another try can get past.
struct PassingFailure: Error {}

/// A failure that can pass gets six tries, waiting 1, 2, 4, 8 and 16 s, which outlasts a short
/// loss of Wi-Fi. Any other download failure gets three. Both numbers are judgement, not
/// measured.
enum DownloadRetry {
  static let passingTries = 6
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

  /// `isOther` says which errors besides `PassingFailure` are worth another try. The last error
  /// is thrown as it came. This limits how often `operation` runs, not how long one run takes.
  static func run<T>(
    backoff: (Duration) async throws -> Void, isOther: (any Error) -> Bool,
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
