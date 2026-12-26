import Foundation
import PlayerCore

/// The guide's state and the F-Droid download. It outlives the view, so switching
/// pages leaves a download running.
@MainActor
final class GetApps: ObservableObject {
  enum Download: Equatable {
    case idle
    case running(AppSourceProgress?)
    case failed(String)
  }

  static let shared = GetApps()

  /// Keep the guide available after apps appear if requested or a download failed.
  @Published var reopened = false
  @Published private(set) var download = Download.idle
  private var task: Task<Void, Never>?
  var downloadID: Int? { task == nil ? nil : attempt }
  /// Tells the current download's reports from those of a cancelled one.
  private var attempt = 0

  private static let folder = URL.cachesDirectory.appending(
    path: "\(PlayerPaths.identifier)/GetApps", directoryHint: .isDirectory)

  /// Downloads and checks F-Droid, then passes the file to `open`.
  func getFDroid(open: @escaping @MainActor (URL) -> Void) {
    guard task == nil else { return }
    attempt += 1
    let current = attempt
    download = .running(nil)
    task = Task {
      do {
        let file = try await AppSourceDownloader().fetch(.fdroid, into: Self.folder) { progress in
          Task { @MainActor in self.report(progress, attempt: current) }
        }
        guard current == attempt else { return }
        task = nil
        download = .idle
        open(file)
      } catch {
        guard current == attempt else { return }
        task = nil
        if error is CancellationError {
          download = .idle
        } else {
          reopened = true
          download = .failed(error.localizedDescription)
        }
      }
    }
  }

  func cancel() {
    attempt += 1
    task?.cancel()
    task = nil
    download = .idle
  }

  private func report(_ progress: AppSourceProgress, attempt: Int) {
    guard attempt == self.attempt, case .running(let last) = download,
      progress.received >= last?.received ?? 0
    else { return }
    download = .running(progress)
  }
}
