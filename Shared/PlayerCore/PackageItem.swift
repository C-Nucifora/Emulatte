import APKInspector
import Foundation

package struct PackageItem: Identifiable {
  package let id = UUID()
  package let url: URL
  package var archive: PackageArchive?
  package var failure: String?
  package var result = InstallResult.ready
  // A cancelled or rejected retry can end before the next game data transfer.
  package var lastCopy: GameDataFailure?

  package init(url: URL) {
    self.url = url
  }
}

extension Array where Element == PackageItem {
  package mutating func recordInstall(_ result: InstallResult, for id: UUID) {
    guard let index = firstIndex(where: { $0.id == id }) else { return }
    self[index].result = result
    // Android has confirmed the APKs even if the game data copy stopped.
    guard result.complete || result.gameDataFailure != nil else { return }
    self[index].lastCopy = result.gameDataFailure

    // A replacement can change splits or overwrite an OBB with the same name
    // and size, even when the version code hasn't changed.
    guard let package = self[index].archive?.summary.packageName else { return }
    for other in indices where other != index && self[other].archive?.summary.packageName == package
    {
      self[other].result = .ready
      self[other].lastCopy = nil
    }
  }
}
