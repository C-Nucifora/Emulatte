import APKInspector
import AppKit
import EngineClient
import Foundation
import PlayerCore

/// Diagnostics use the same parser and transport as the Finder workflow.
enum Diagnostics {
  static func run(_ arguments: [String]) async throws {
    let usage = """
      Use --inspect <package> ..., --probe <runtime directory> or
      --diagnostics <output.zip> [--include-apps] [--include-crashes] [--replace].
      --include-apps also keeps log lines that name apps, websites or files.
      --replace replaces an existing file.
      """
    guard let command = arguments.first, arguments.count >= 2 else { throw PlayerError(usage) }
    switch command {
    case "--diagnostics":
      let output = URL(fileURLWithPath: arguments[1])
      let flags = Set(arguments.dropFirst(2))
      guard output.pathExtension.lowercased() == "zip", !arguments[1].hasPrefix("--"),
        flags.isSubset(of: ["--include-apps", "--include-crashes", "--replace"])
      else { throw PlayerError(usage) }
      var bundle = await snapshot(
        includeApps: flags.contains("--include-apps"), includeCrashes: flags.contains("--include-crashes"))
      if let notice = CommandLineDiagnostics.filesOnlyNotice(
        isDevelopmentBuild: SystemSignatures().isDevelopmentBuild)
      {
        bundle.filesOnly = true
        FileHandle.standardError.write(Data((notice + "\n").utf8))
      } else if let record = SessionRecord.current(), let service = record.service {
        do {
          bundle.report = try await report(from: service, manager: record.manager)
        } catch {
          bundle.reportProblem = error as? DiagnosticsBundle.EngineReport.Problem ?? .noAnswer
        }
      }
      try await bundle.save(to: output, replacing: flags.contains("--replace"))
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
          "leftOut": item.leftOut,
          "installable": item.isInstallable,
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

  /// Asks the app that runs Android. It answers after a few seconds at most, or
  /// closes the connection.
  private static func report(
    from service: String, manager: pid_t
  ) async throws -> DiagnosticsBundle.EngineReport {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(
          with: Result {
            typealias Problem = DiagnosticsBundle.EngineReport.Problem
            let answer: OwnedDescriptor
            do {
              answer = try ConnectionService.connect(
                to: service, for: .report, within: LinkLimits.reportHandshake
              ) { $0.process == manager && EngineTrust.isSameProgram($0) }
            } catch TransferError.timedOut {
              throw Problem.tooSlow
            }
            return try DiagnosticsBundle.EngineReport(from: answer)
          })
      }
    }
  }

  @MainActor
  static func snapshot(
    session: RuntimeManager? = nil, includeApps: Bool, includeCrashes: Bool
  ) -> DiagnosticsBundle {
    let settings = session?.settings ?? RuntimeConfiguration.saved() ?? RuntimeConfiguration()
    var bundle = session.map { DiagnosticsBundle(settings: settings, disk: $0.updates.dataDisk) }
      ?? DiagnosticsBundle(settings: settings)
    bundle.includeApps = includeApps
    bundle.includeCrashes = includeCrashes
    bundle.displays = NSScreen.screens.map { screen in
      let scale = screen.backingScaleFactor
      return .init(
        width: Int(screen.frame.width * scale), height: Int(screen.frame.height * scale),
        scale: scale, maximumHz: screen.maximumFramesPerSecond)
    }
    if let session {
      bundle.runtime = session.runtime ?? bundle.runtime
      bundle.passedRoute = session.route
      bundle.isolatesWindows = session.isolatesWindows
      bundle.phase = session.phase.label
      bundle.bootTime = session.bootTime
      bundle.graphics = session.graphics
      if includeApps, session.record != nil { bundle.apps = session.library }
    } else if let record = SessionRecord.current() {
      bundle.runtime = record.runtime
      bundle.phase = "App list received (running or paused)"
    }
    return bundle
  }

  private static func printJSON(_ object: [String: Any]) throws {
    let data = try JSONSerialization.data(
      withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    print(String(decoding: data, as: UTF8.self))
  }
}
