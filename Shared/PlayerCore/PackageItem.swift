import APKInspector
import Foundation

package struct PackageItem: Identifiable, Sendable {
  package let id = UUID()
  package let url: URL
  package private(set) var archive: PackageArchive?
  package private(set) var failure: String?
  private var inspectedSDK: Int?
  private var selectVariant: (@Sendable (Int) throws -> PackageArchive)?
  package var result = InstallResult.ready
  // A cancelled or rejected retry can end before the next game data transfer.
  package var lastCopy: GameDataFailure?
  fileprivate var hasReceipt: Bool { result.complete || lastCopy != nil }

  package init(url: URL) {
    self.url = url
  }

  package init(url: URL, inspection: Result<PackageArchive, Error>, sdk: Int) {
    self.init(url: url)
    apply(inspection, sdk: sdk)
  }

  private mutating func apply(_ inspection: Result<PackageArchive, Error>, sdk: Int) {
    inspectedSDK = sdk
    switch inspection {
    case .success(let archive):
      self.archive = archive
      failure = nil
      selectVariant = archive.selectVariant
    case .failure(let error):
      archive = nil
      failure = error.localizedDescription
      // The first guest may have been too old for every variant.
      if selectVariant == nil, url.pathExtension.lowercased() == "apks" {
        selectVariant = { [url] in try PackageArchive(url: url, guestSDK: $0) }
      }
    }
  }

  package func needsInspection(forSDK sdk: Int) -> Bool {
    selectVariant != nil && inspectedSDK != sdk
  }

  package func reinspected(forSDK sdk: Int) -> Self {
    guard let selectVariant, inspectedSDK != sdk else { return self }
    var item = self
    item.apply(Result { try selectVariant(sdk) }, sdk: sdk)
    item.result = .ready
    item.lastCopy = nil
    return item
  }

  package func canInstall(_ reviewed: PackageArchive, forSDK sdk: Int) -> Bool {
    archive === reviewed && !needsInspection(forSDK: sdk)
      && !reviewed.summary.compatibility(forSDK: sdk).contains(where: \.isBlocking)
  }
}

extension Array where Element == PackageItem {
  package func receiptsMissing(from listed: Set<String>) -> [String: UUID] {
    var receipts = [String: UUID]()
    for item in self where item.hasReceipt {
      if let package = item.archive?.summary.packageName, !listed.contains(package) {
        receipts[package] = item.id
      }
    }
    return receipts
  }

  package mutating func clearReceipt(for id: UUID) {
    guard let index = firstIndex(where: { $0.id == id && $0.hasReceipt }) else { return }
    self[index].result = .ready
    self[index].lastCopy = nil
  }

  /// Returns the package whose APKs Android confirmed, if any.
  @discardableResult
  package mutating func recordInstall(_ result: InstallResult, for id: UUID) -> String? {
    guard let index = firstIndex(where: { $0.id == id }) else { return nil }
    self[index].result = result
    // Android has confirmed the APKs even if the game data copy stopped.
    guard result.complete || result.gameDataFailure != nil else { return nil }
    self[index].lastCopy = result.gameDataFailure

    // A replacement can change splits or overwrite an OBB with the same name
    // and size, even when the version code hasn't changed.
    guard let package = self[index].archive?.summary.packageName else { return nil }
    for other in indices where other != index && self[other].archive?.summary.packageName == package
    {
      self[other].result = .ready
      self[other].lastCopy = nil
    }
    return package
  }
}
