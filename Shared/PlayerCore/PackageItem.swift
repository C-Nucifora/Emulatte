import APKInspector
import AppLaunchers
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

  /// The variant selector also holds the old files. A new guest cannot make them valid again.
  fileprivate mutating func discardUnreadableArchive() {
    archive = nil
    selectVariant = nil
    failure = result.message
    lastCopy = nil
  }

  /// A different version disproves a receipt. The same version can't confirm
  /// a new one because two installs can have different splits or game data.
  fileprivate mutating func checkReceipt(installedVersion: Int64?) {
    guard hasReceipt else { return }
    if let installedVersion {
      // Older guests and packages without a version code use zero.
      guard let recorded = archive?.summary.versionCode, recorded > 0,
        installedVersion > 0, recorded != installedVersion
      else { return }
    }
    if result.complete || result.gameDataFailure != nil { result = .ready }
    lastCopy = nil
  }
}

extension Array where Element == PackageItem {
  /// Keep interruption warnings across a restart of the same Android. An attached
  /// engine has no instance ID, so two connections can belong to different guests.
  package mutating func reconnectInstaller(from previous: UUID?, to instance: UUID?) {
    guard instance == nil || instance != previous else { return }
    for index in indices {
      self[index].result = .ready
      self[index].lastCopy = nil
    }
  }

  /// Check listed apps and return the receipts that still need an app.info lookup.
  package mutating func reconcileReceipts(with apps: [LauncherApp]) -> [String: UUID] {
    guard contains(where: \.hasReceipt) else { return [:] }
    // An app can have several launchers. Ignore conflicting version reports.
    let versions = Dictionary(apps.lazy.map { ($0.package, $0.versionCode) }) { $0 == $1 ? $0 : 0 }
    var receipts = [String: UUID]()
    for index in indices where self[index].hasReceipt {
      guard let package = self[index].archive?.summary.packageName else { continue }
      if let version = versions[package] {
        self[index].checkReceipt(installedVersion: version)
      } else {
        receipts[package] = self[index].id
      }
    }
    return receipts
  }

  /// Pass nil only when Android confirmed the package is absent.
  package mutating func checkReceipt(for id: UUID, installedVersion: Int64?) {
    guard let index = firstIndex(where: { $0.id == id }) else { return }
    self[index].checkReceipt(installedVersion: installedVersion)
  }

  /// Returns the package whose APKs Android confirmed, if any.
  @discardableResult
  package mutating func recordInstall(_ result: InstallResult, for id: UUID) -> String? {
    guard let index = firstIndex(where: { $0.id == id }) else { return nil }
    self[index].result = result
    if case .unreadablePackage = result {
      self[index].discardUnreadableArchive()
      return nil
    }
    // Android has confirmed the APKs even if the game data copy stopped.
    guard result.complete || result.gameDataFailure != nil else { return nil }
    // A different app version invalidates every file receipt. Keep the warning on refresh.
    self[index].lastCopy = result.gameDataFailure?.reason == .appChanged ? nil : result.gameDataFailure
    return confirmAPKs(for: self[index])
  }

  /// Once game data starts, earlier receipts for this app are already stale.
  @discardableResult
  package mutating func confirmAPKs(for item: PackageItem) -> String? {
    // A replacement can change splits or overwrite an OBB with the same name
    // and size, even when the version code hasn't changed. A failed attempt
    // without a receipt still has its own error to show.
    guard let package = item.archive?.summary.packageName else { return nil }
    for other in indices
    where self[other].id != item.id && self[other].hasReceipt
      && self[other].archive?.summary.packageName == package
    {
      self[other].result = .ready
      self[other].lastCopy = nil
    }
    return package
  }
}
