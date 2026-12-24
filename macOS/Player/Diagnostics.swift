import APKInspector
import Foundation
import PlayerCore

/// Diagnostics use the same parser and transport as the Finder workflow.
enum Diagnostics {
  static func run(_ arguments: [String]) async throws {
    let usage = "Use --inspect <package> ... or --probe <runtime directory>."
    guard let command = arguments.first, arguments.count >= 2 else { throw PlayerError(usage) }
    switch command {
    case "--inspect":
      let urls = arguments.dropFirst().map { URL(fileURLWithPath: $0) }
      for (url, result) in PackageArchive.inspectBatch(urls, guestSDK: PackageArchive.guestSDK) {
        let archive = try result.get()
        let item = archive.summary
        try printJSON([
          "file": url.path, "format": item.format.rawValue,
          "package": item.packageName, "label": item.label, "versionCode": item.versionCode,
          "versionName": item.versionName as Any, "minSdk": item.minSdk as Any,
          "targetSdk": item.targetSdk as Any, "permissions": item.permissions,
          "parts": item.parts.map(\.installName), "bytes": item.installBytes,
          "skippedSplits": item.skippedSplits, "nativeABIs": item.nativeABIs,
          "issues": item.compatibility.map(\.message), "expansionFiles": item.obbFiles.count,
          "installable": item.isInstallable && item.obbFiles.isEmpty,
        ])
      }
    case "--probe" where arguments.count == 2:
      let client = GuestClient(runtime: URL(fileURLWithPath: arguments[1], isDirectory: true))
      let library = try await client.list()
      let screens = try await client.displays()
      try printJSON([
        "sdk": library.sdk,
        "apps": library.apps.map { ["label": $0.label, "component": $0.id] },
        "displays": screens.map {
          ["id": $0.id, "port": $0.port, "width": $0.width, "height": $0.height]
        },
      ])
    default: throw PlayerError(usage)
    }
  }

  private static func printJSON(_ object: [String: Any]) throws {
    let data = try JSONSerialization.data(
      withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    print(String(decoding: data, as: UTF8.self))
  }
}
