import Foundation

public struct GuestAppInfo: Decodable, Sendable {
  public struct Activity: Decodable, Sendable {
    public let activity: String
    public let label: String
  }

  public struct Permission: Decodable, Sendable {
    public let name: String
    public let granted: Bool
  }

  public struct Storage: Decodable, Sendable {
    public let appBytes: Int64
    /// Android includes the cache in this figure.
    public let dataBytes: Int64
    public let cacheBytes: Int64
  }

  public let label: String
  public let versionName: String
  public let versionCode: Int64
  public let installed: Date
  public let updated: Date
  public let targetSdk: Int
  public let minSdk: Int
  public let system: Bool
  public let enabled: Bool
  public let languageSettings: Bool?
  public let activities: [Activity]
  public let permissions: [Permission]
  public let storage: Storage?
}

public enum GuestSettingsPage: String, Encodable, CaseIterable, Sendable {
  case wifi, apps, notifications, display, languages, datetime, storage, accessibility, about
}

public enum GuestAppError: LocalizedError, Sendable {
  case notInstalled
  case refused(String)
  case cancelled
  case uninstallUnconfirmed
  case unsupported

  public var errorDescription: String? {
    switch self {
    case .notInstalled: "Android could not find this app. Refresh the library and try again."
    case .refused(let reason): AndroidMessage.quoted(reason)
    case .cancelled: "You cancelled the uninstall in Android."
    case .uninstallUnconfirmed:
      "The connection closed before Android reported the result. Reconnect and refresh the library before trying to uninstall again."
    case .unsupported: "Update the Android guest image to manage apps from the library."
    }
  }
}

extension GuestClient {
  public func appInfo(package: String) async throws -> GuestAppInfo {
    let body = try await appRequest(AppRequest(op: "app.info", package: package))
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .millisecondsSince1970
    guard let info = try? decoder.decode(GuestAppInfo.self, from: body) else {
      throw GuestError.invalidReply
    }
    return info
  }

  public func forceStop(package: String) async throws {
    _ = try await appRequest(AppRequest(op: "app.stop", package: package))
  }

  /// Cancel the task to dismiss the prompt. A confirmation can race with cancellation.
  /// Refresh the library after any result, including errors.
  public func uninstall(package: String) async throws {
    do {
      _ = try await appRequest(AppRequest(op: "uninstall", package: package), asksUser: true)
    } catch GuestError.transport {
      throw GuestAppError.uninstallUnconfirmed
    }
  }

  public func openAppSettings(package: String, display: Int) async throws {
    _ = try await appRequest(AppRequest(op: "app.settings", package: package, display: display))
  }

  public func openAppLanguage(package: String, display: Int) async throws {
    _ = try await appRequest(
      AppRequest(op: "app.settings", package: package, display: display, page: "language"))
  }

  /// Opens the storage page. Only the user can clear data there.
  public func requestClearData(package: String, display: Int) async throws {
    _ = try await appRequest(AppRequest(op: "app.clear.request", package: package, display: display))
  }

  public func openSettings(_ page: GuestSettingsPage, display: Int) async throws {
    _ = try await appRequest(AppRequest(op: "settings.open", display: display, page: page.rawValue))
  }

  private func appRequest(_ request: AppRequest, asksUser: Bool = false) async throws -> Data {
    let body = try await exchange(
      JSONEncoder().encode(request), timeout: asksUser ? nil : replyTimeout)
    try Self.checkReply(body, operation: request.op)
    guard let reply = try? JSONDecoder().decode(AppReply.self, from: body), reply.v == 1 else {
      throw GuestError.invalidReply
    }
    if reply.ok { return body }
    let reason = reply.error ?? "Android declined the request."
    switch reply.code {
    case "locked": throw GuestError.locked
    case "not_installed": throw GuestAppError.notInstalled
    case "refused": throw GuestAppError.refused(reason)
    case "cancelled": throw GuestAppError.cancelled
    default:
      if reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "unknown operation" {
        throw GuestAppError.unsupported
      }
      throw GuestError.rejected(reason)
    }
  }
}

private struct AppRequest: Encodable {
  let v = 1
  let op: String
  var package: String?
  var display: Int?
  var page: String?
}

private struct AppReply: Decodable {
  let v: Int
  let ok: Bool
  let code: String?
  let error: String?
}
