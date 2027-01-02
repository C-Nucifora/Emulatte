import AppKit
import PlayerCore
import SwiftUI

struct AppManagement {
  struct Package {
    let name: String
    let installation: Int
    let activities: Set<GuestApp>
  }

  struct Selection: Identifiable {
    enum Action { case info, forceStop, uninstall }

    let app: GuestApp
    var action: Action
    let record: SessionRecord
    let id = UUID()
  }

  var selectedID: GuestApp.ID?
  var sheet: Selection?
  var supported = true
  var refreshOnResume = false
  var tasks: [UUID: Task<Void, Never>] = [:]

  mutating func disconnect() {
    for task in tasks.values { task.cancel() }
    self = AppManagement()
  }
}

extension LibraryModel {
  func present(_ action: AppManagement.Selection.Action, for app: GuestApp) {
    guard session.ready, let record = session.record, appManagement.supported else { return }
    appManagement.sheet = .init(app: app, action: action, record: record)
  }

  func reportAppError(_ failure: any Error, title: String) {
    let recovery: LibraryFailure.Recovery?
    switch failure {
    case GuestAppError.unsupported:
      appManagement.supported = false
      recovery = .page(.runtime)
    case GuestAppError.uninstallUnconfirmed, GuestError.transport, GuestError.unavailable:
      recovery = .page(.runtime)
    case GuestAppError.notInstalled: recovery = .refresh
    case GuestError.locked: recovery = .system
    default: recovery = nil
    }
    error = LibraryFailure(title, session.connectionFailure(failure), recovery: recovery)
    bringForward?()
  }

  enum AndroidPage {
    case settings(GuestSettingsPage)
    case app(String)
    case language(String)
    case storage(String)
  }

  func showAndroidPage(_ page: AndroidPage) {
    guard session.ready, let record = session.record, appManagement.supported else { return }
    do { try showSystem() } catch {
      reportAppError(error, title: "Couldn’t open Android System")
      return
    }
    let id = UUID()
    appManagement.tasks[id] = Task {
      defer {
        appManagement.tasks[id] = nil
        session.pauseIfIdle()
      }
      do {
        try Task.checkCancellation()
        switch page {
        case .settings(let page):
          try await record.guest.openSettings(page, display: 0)
        case .app(let package):
          try await record.guest.openAppSettings(package: package, display: 0)
        case .language(let package):
          try await record.guest.openAppLanguage(package: package, display: 0)
        case .storage(let package):
          try await record.guest.requestClearData(package: package, display: 0)
        }
      } catch {
        guard !Task.isCancelled, session.record?.id == record.id else { return }
        let title = switch page {
        case .settings: "Couldn’t open Android Settings"
        case .app: "Couldn’t open app settings"
        case .language: "Couldn’t open language settings"
        case .storage: "Couldn’t open storage settings"
        }
        reportAppError(error, title: title)
      }
    }
  }

  func confirmAppAction(_ selection: AppManagement.Selection) {
    guard selection.action != .info, session.ready, session.record?.id == selection.record.id,
      appManagement.sheet?.id == selection.id, appManagement.supported,
      appManagement.tasks[selection.id] == nil
    else { return }
    let uninstall = selection.action == .uninstall
    if uninstall {
      do { try showSystem() } catch {
        appManagement.sheet = nil
        reportAppError(error, title: "Couldn’t open Android System")
        return
      }
    }
    let before = listedPackage(selection.app.package)
    appManagement.tasks[selection.id] = Task {
      let guest = selection.record.guest
      let package = selection.app.package
      var removed = false
      var failure: (any Error)?
      do {
        try Task.checkCancellation()
        if uninstall {
          try await guest.uninstall(package: package)
          removed = true
        } else {
          try await guest.forceStop(package: package)
        }
      } catch is CancellationError {
        // Cancel on the Mac.
      } catch GuestAppError.cancelled {
        // Cancel or Back in Android.
      } catch {
        if case GuestAppError.notInstalled = error { removed = true }
        failure = error
      }
      guard session.record?.id == selection.record.id else { return }
      appManagement.tasks[selection.id] = nil
      if appManagement.sheet?.id == selection.id { appManagement.sheet = nil }
      if removed { applyRemoval(before) }
      if uninstall || removed {
        // A confirmation may have won the race with Cancel. Refresh in a fresh task.
        if session.ready { refresh() } else { appManagement.refreshOnResume = true }
      }
      if let failure {
        let label = selection.app.label
        reportAppError(
          failure, title: uninstall ? "Couldn’t uninstall \(label)" : "Couldn’t force stop \(label)")
      }
      session.pauseIfIdle()
    }
  }

  func listedPackage(_ package: String) -> AppManagement.Package {
    .init(
      name: package, installation: settled.installation(of: package),
      activities: Set(session.library.lazy.filter { $0.package == package }))
  }

  func applyRemoval(_ before: AppManagement.Package) {
    // Android can finish a reinstall while an older uninstall reply is in flight.
    // Keep the newer listing and its receipts until the next refresh.
    let current = listedPackage(before.name)
    guard current.installation == before.installation,
      current.activities.isEmpty || current.activities == before.activities else { return }
    packageDidChange(before.name)
    session.removedPackage(before.name)
    clearInstalledFlag(for: before.name)
  }

  func clearInstalledFlag(for package: String) {
    for index in packages.indices where packages[index].archive?.summary.packageName == package {
      packages[index].lastCopy = nil
      packages[index].result = .ready
    }
  }
}

struct AppContextMenu: View {
  @ObservedObject var model: LibraryModel
  let app: GuestApp

  var body: some View {
    if model.appManagement.supported {
      Button("Get Info") { model.present(.info, for: app) }
      Button("Show in Android Settings") { model.showAndroidPage(.app(app.package)) }
      Divider()
      Button("Force Stop…") { model.present(.forceStop, for: app) }
      Button("Uninstall…", role: .destructive) { model.present(.uninstall, for: app) }
    }
  }
}

struct AndroidSettingsMenu: View {
  let model: LibraryModel

  var body: some View {
    Menu("Android Settings", systemImage: "gearshape") {
      ForEach(GuestSettingsPage.allCases, id: \.self) { page in
        Button(page.title) { model.showAndroidPage(.settings(page)) }
      }
    }
    .help("Open Android settings")
  }
}

extension LibraryDelegate {
  private var selectedApp: GuestApp? {
    guard let window = model.libraryWindow, window.isKeyWindow, window.attachedSheet == nil,
      model.page == .apps, model.session.ready,
      let id = model.appManagement.selectedID, !model.opening.contains(id)
    else { return nil }
    return id.listed(in: model.session.library)
  }

  func addAppCommands(to menu: NSMenu) {
    for (title, action, key) in [
      ("Open", #selector(openSelectedApp), ""),
      ("Get Info", #selector(getInfo), "i"),
      ("Show in Android Settings", #selector(showAppSettings), ""),
      ("Force Stop…", #selector(forceStopApp), ""),
      ("Uninstall…", #selector(uninstallApp), ""),
    ] {
      menu.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
    }
  }

  var canOpenApp: Bool { selectedApp != nil }
  var canManageApp: Bool { model.appManagement.supported && canOpenApp }
  var canUninstallApp: Bool { canManageApp && selectedApp?.system != true }

  @objc func openSelectedApp() {
    if let app = selectedApp { model.launch(app) }
  }

  @objc func getInfo() {
    if let app = selectedApp { model.present(.info, for: app) }
  }

  @objc func showAppSettings() {
    if let app = selectedApp { model.showAndroidPage(.app(app.package)) }
  }

  @objc func forceStopApp() {
    if let app = selectedApp { model.present(.forceStop, for: app) }
  }

  @objc func uninstallApp() {
    if let app = selectedApp, app.system != true { model.present(.uninstall, for: app) }
  }

  func androidSettingsMenu() -> NSMenuItem {
    let pages = NSMenu(title: "Android Settings")
    let item = NSMenuItem(title: pages.title, action: nil, keyEquivalent: "")
    for page in GuestSettingsPage.allCases {
      let entry = pages.addItem(
        withTitle: page.title, action: #selector(openAndroidSettings(_:)), keyEquivalent: "")
      entry.representedObject = page.rawValue
      entry.target = self
    }
    item.submenu = pages
    return item
  }

  @objc func openAndroidSettings(_ sender: NSMenuItem) {
    guard let name = sender.representedObject as? String, let page = GuestSettingsPage(rawValue: name)
    else { return }
    model.showAndroidPage(.settings(page))
  }
}

private extension GuestSettingsPage {
  var title: String {
    switch self {
    case .wifi: "Wi-Fi"
    case .apps: "Apps"
    case .notifications: "Notifications"
    case .display: "Display"
    case .languages: "Languages"
    case .datetime: "Date & Time"
    case .storage: "Storage"
    case .accessibility: "Accessibility"
    case .about: "About"
    }
  }
}
