import AppKit
import PlayerCore
import SwiftUI

struct AppInfoSheet: View {
  @State var selection: AppManagement.Selection
  @ObservedObject var model: LibraryModel
  @ObservedObject var session: RuntimeManager
  @StateObject private var gameData = AppGameData()
  @State private var removal: Task<Void, Never>?
  @State private var info: GuestAppInfo?
  @State private var failure: String?
  @FocusState private var cancelFocused: Bool

  private var app: GuestApp { selection.app }
  private var label: String { info?.label ?? app.label }
  private var pending: Task<Void, Never>? { model.appManagement.tasks[selection.id] }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 12) {
        if let icon = model.icons[app.package] {
          Image(decorative: icon, scale: 2)
        } else {
          Image(systemName: "app.dashed").font(.largeTitle).foregroundStyle(.secondary)
        }
        VStack(alignment: .leading, spacing: 4) {
          if selection.action == .info { Text("App info").font(.caption).foregroundStyle(.secondary) }
          Text(label).font(.title2.weight(.semibold))
          Text(app.package).foregroundStyle(.secondary).textSelection(.enabled)
        }
        Spacer()
        if selection.action == .info {
          Button("Open") {
            model.appManagement.sheet = nil
            model.launch(app)
          }
          .disabled(!session.ready || model.opening.contains(app.id))
        }
      }
      Divider()
      if let pending {
        waiting(pending)
      } else if selection.action == .info {
        details
      } else {
        confirmation
      }
    }
    .frame(width: 520)
    .padding(20)
    .disabled(removal != nil)
    .interactiveDismissDisabled(pending != nil || removal != nil)
    .onDisappear {
      pending?.cancel()
      removal?.cancel()
    }
    .task {
      guard selection.action == .info else { return }
      do {
        info = try await selection.record.guest.appInfo(package: app.package)
        guard !Task.isCancelled, selection.record.id == session.record?.id else { return }
        await gameData.refresh(package: app.package, guest: selection.record.guest)
      } catch {
        guard !Task.isCancelled, selection.record.id == session.record?.id else { return }
        if case GuestAppError.unsupported = error {
          model.appManagement.supported = false
        }
        if case GuestError.replyTooLarge = error {
          failure = "The app details were too large. Close this window and choose Get Info again."
        } else {
          failure = session.connectionFailure(error)
        }
      }
    }
  }

  @ViewBuilder private var details: some View {
    if let info {
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          LabeledContent("Version", value: version(info))
          LabeledContent("Installed", value: info.installed.formatted())
          LabeledContent("Updated", value: info.updated.formatted())
          LabeledContent("Target SDK", value: String(info.targetSdk))
          if let storage = info.storage {
            Divider()
            Text("Storage").font(.headline)
            LabeledContent("App", value: bytes(storage.appBytes))
            LabeledContent("Data including cache", value: bytes(storage.dataBytes))
            LabeledContent("Cache", value: bytes(storage.cacheBytes))
          }
          Divider()
          if !gameData.files.isEmpty || gameData.message != nil {
            Text("Game Data").font(.headline)
            ForEach(gameData.files, id: \.name) { file in
              HStack {
                Text(InstanceText.isolatedFileName(file.name)).textSelection(.enabled)
                Spacer()
                Text(bytes(Int64(file.size))).foregroundStyle(.secondary)
                Button("Remove…", role: .destructive) { remove(file) }
                  .disabled(!session.ready)
              }
            }
            if let message = gameData.message { Text(message).font(.callout) }
            Divider()
          }
          Text("Granted permissions").font(.headline)
          let granted = info.permissions.filter(\.granted)
          if granted.isEmpty {
            Text("None").foregroundStyle(.secondary)
          }
          ForEach(granted, id: \.name) { permission in
            Text(permission.name).textSelection(.enabled)
          }
        }
        .padding(.trailing, 12)
      }
      .frame(height: 300)
      Divider()
      HStack {
        Button("Android App Settings") { show(.app(app.package)) }
        if info.languageSettings == true {
          Button("Language…") { show(.language(app.package)) }
        }
        Button("Clear Data…") { show(.storage(app.package)) }
      }
      .disabled(!session.ready)
      Text("Clear Data opens Android storage settings. Choose Clear storage or Clear cache there.")
        .font(.callout).foregroundStyle(.secondary)
    } else if let failure {
      Text(failure)
    } else {
      ProgressView("Loading app info…")
    }
    HStack {
      if info != nil {
        Button("Force Stop…") { selection.action = .forceStop }
          .disabled(!session.ready)
        Button("Uninstall…", role: .destructive) { selection.action = .uninstall }
          .disabled(!session.ready || info?.system == true)
      }
      Spacer()
      Button("Done") { model.appManagement.sheet = nil }.keyboardShortcut(.cancelAction)
    }
  }

  private var confirmation: some View {
    let uninstall = selection.action == .uninstall
    return VStack(alignment: .leading, spacing: 12) {
      Text(uninstall ? "Uninstall \(label)?" : "Force stop \(label)?").font(.headline)
      if uninstall {
        Text(
          "Android will ask you to confirm in the Android System window. Uninstalling can delete the app's data."
        )
      } else {
        Text(
          "You may lose unsaved changes. Alarms and notifications stop until the app starts again."
        )
      }
      HStack {
        Spacer()
        Button("Cancel") {
          if info == nil { model.appManagement.sheet = nil } else { selection.action = .info }
        }
        .keyboardShortcut(.cancelAction)
        .focused($cancelFocused)
        Button(uninstall ? "Uninstall" : "Force Stop", role: .destructive) {
          model.confirmAppAction(selection)
        }
        .disabled(!session.ready)
      }
    }
    .defaultFocus($cancelFocused, true)
  }

  private func waiting(_ task: Task<Void, Never>) -> some View {
    HStack {
      if selection.action == .uninstall {
        VStack(alignment: .leading, spacing: 4) {
          ProgressView("Confirm in Android System")
          Text("If you already confirmed, Android may finish after you cancel. Refresh to check.")
            .font(.caption).foregroundStyle(.secondary)
        }
        Button("Show Android System", action: model.openSystem)
        Button("Cancel") { task.cancel() }.keyboardShortcut(.cancelAction)
      } else {
        ProgressView("Stopping \(label)…")
        Spacer()
        Button("Stop Waiting") { task.cancel() }.keyboardShortcut(.cancelAction)
      }
    }
  }

  private var gameRunning: Bool {
    model.opening.contains { $0.hasPrefix(app.package + "/") }
      || session.runningApps.contains { process in
        guard let url = process.bundleURL else { return false }
        return Bundle(url: url)?.infoDictionary?["PlayerPackage"] as? String == app.package
      }
  }

  private func remove(_ file: GuestObbFile) {
    guard removal == nil, gameData.canRemove(running: gameRunning) else { return }
    let alert = AppGameData.confirmation(name: file.name)
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    removal = Task {
      defer { removal = nil }
      guard session.ready, session.record?.id == selection.record.id,
        model.appManagement.sheet?.id == selection.id else { return }
      await gameData.remove(
        file, package: app.package, guest: selection.record.guest, running: gameRunning)
    }
  }

  private func show(_ page: LibraryModel.AndroidPage) {
    model.appManagement.sheet = nil
    model.showAndroidPage(page)
  }

  private func version(_ info: GuestAppInfo) -> String {
    info.versionName.isEmpty ? String(info.versionCode) : "\(info.versionName) (\(info.versionCode))"
  }

  private func bytes(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
  }
}
