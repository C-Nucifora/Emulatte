/// A download or an explicit selection can approve one manual start in
/// this session. Keep the checked folder until that start or a new answer.
@MainActor
package final class DiskSetup<Folder> {
  package var approvedFolder: Folder?

  package init() {}

  package func begin(mayAsk: Bool, hasLauncher: Bool) -> (manual: Bool, folder: Folder?) {
    guard mayAsk, !hasLauncher else { return (false, nil) }
    defer { approvedFolder = nil }
    return (true, approvedFolder)
  }

  /// Only a manual start or a waiting launcher can ask for an empty disk.
  /// A launcher can leave before its question reaches the run loop. Only
  /// recheck when nobody saw the question.
  package func confirm(
    requested: @escaping @MainActor () -> Bool,
    enqueue: (@escaping @MainActor () -> Bool?) async -> Bool?,
    show: @escaping @MainActor () -> Bool
  ) async -> Bool {
    while requested() {
      let answer = await enqueue {
        guard requested() else { return nil }
        // Even Cancel replaces an earlier decision about this folder.
        self.approvedFolder = nil
        return show()
      }
      if let answer { return answer }
    }
    return false
  }
}
