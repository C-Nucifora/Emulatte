import AppKit
import PlayerCore
import SwiftUI

struct LibraryView: View {
  @ObservedObject var model: LibraryModel
  @ObservedObject var session: RuntimeManager
  @State private var dropping = false
  @State private var search = ""

  var body: some View {
    NavigationSplitView {
      List(selection: $model.page) {
        ForEach(LibraryPage.allCases) { page in
          Label(page.rawValue, systemImage: page.symbol)
            .badge(page == .packages ? model.packages.count : 0)
            .tag(page)
        }
      }
      .listStyle(.sidebar)
      .navigationSplitViewColumnWidth(min: 175, ideal: 200, max: 270)
      .safeAreaInset(edge: .bottom) {
        Button(action: model.configure) {
          HStack(spacing: 8) {
            Circle().fill(statusColor).frame(width: 8, height: 8)
            Text(session.phase.label).lineLimit(1)
            Spacer()
            Image(systemName: "chevron.right").font(.caption2)
          }
          .foregroundStyle(.secondary)
          .padding(16)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Android runtime settings")
      }
    } detail: {
      Group {
        switch model.page ?? .apps {
        case .apps: applications
        case .packages:
          InstallerView(model: model, session: session) {
            search = ""
            model.page = .apps
          }
        case .sharing:
          SharingView(model: model, session: session, notifications: model.notifications)
        case .runtime: RuntimeView(model: model, session: session)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .navigationTitle((model.page ?? .apps).rawValue)
      .toolbar {
        if model.page == .apps, session.ready {
          Button(action: model.refresh) { Label("Refresh", systemImage: "arrow.clockwise") }
            .help("Refresh applications")
        }
        if let id = model.installing, model.page != .packages || model.selectedPackage != id {
          Button("Show Installation") {
            model.selectedPackage = id
            model.page = .packages
          }
        }
        Button(action: model.choosePackages) {
          Label("Open Package", systemImage: "plus")
        }
        .help("Open an APK or split package (⌘O)")
        if session.hasControl {
          Button(action: model.openSystem) {
            Label("Show Android System", systemImage: "display")
          }
          .help("Show Android System")
        }
      }
    }
    .overlay {
      if dropping {
        DropZone(sharing: model.page == .sharing)
          .padding(12)
          .allowsHitTesting(false)
      }
    }
    .dropDestination(for: URL.self) { urls, _ in
      guard urls.contains(where: \.isFileURL) else { return false }
      if model.page == .sharing {
        guard urls.allSatisfy(\.isFileURL) else { return false }
        model.transfers.send(urls, model: model)
        return true
      }
      model.inspect(urls)
      return true
    } isTargeted: {
      dropping = $0
    }
    .frame(minWidth: 720, minHeight: 470)
    .alert(
      "Emulatte",
      isPresented: Binding(
        get: { model.error != nil || session.error != nil },
        set: {
          if !$0 {
            model.error = nil
            session.error = nil
          }
        }
      )
    ) {
      Button("OK") {
        model.error = nil
        session.error = nil
      }
    } message: {
      Text(model.error ?? session.error ?? "")
    }
  }

  private var statusColor: Color {
    switch session.phase {
    case .running: .green
    case .stopped: .secondary
    default: .orange
    }
  }

  @ViewBuilder private var applications: some View {
    switch session.phase {
    case .running where !session.library.isEmpty:
      appGrid
    case .starting, .waitingForAndroid, .stopping:
      VStack(spacing: 16) {
        ProgressView().controlSize(.large)
        Text(session.phase.label).font(.title3.weight(.semibold))
        if session.hasControl {
          Text("Open Android System to check for a lock screen or a permission prompt.")
            .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
          Button("Show Android System", action: model.openSystem)
        }
        if session.phase != .stopping { Button("Cancel", action: session.requestStop) }
      }
    default:
      VStack(spacing: 13) {
        Image(nsImage: NSApp.applicationIconImage)
          .resizable().interpolation(.high).frame(width: 96, height: 96)
        Text(welcomeTitle).font(.system(size: 24, weight: .semibold, design: .rounded))
        Text(welcomeDescription)
          .foregroundStyle(.secondary).multilineTextAlignment(.center)
          .lineSpacing(3).frame(maxWidth: 370).fixedSize(horizontal: false, vertical: true)
        HStack {
          if !session.ready {
            Button(startTitle, action: model.start).buttonStyle(.borderedProminent)
          }
          Button("Open Package…", action: model.choosePackages)
        }
        .controlSize(.large).padding(.top, 8)
      }
      .padding(32)
    }
  }

  private var welcomeTitle: String {
    switch session.phase {
    case .running: "Install your first app"
    case .paused: "Android is paused"
    default: "Android apps on your Mac"
    }
  }

  private var welcomeDescription: String {
    if session.ready { return "Drop a package here to review it before installing." }
    if session.phase == .paused { return "Resume Android to return to your apps." }
    if session.settings.isConfigured {
      return "Start Android to see your apps, or drop an APK here to inspect it offline."
    }
    return
      "Connect an Android runtime to open apps in their own windows. You can already drop an APK here to inspect it."
  }

  private var startTitle: String {
    if session.phase == .paused { return "Resume Android" }
    if !session.settings.isConfigured { return "Set Up Android…" }
    return session.settings.mode == .attach ? "Connect" : "Start Android"
  }

  private var results: [GuestApp] {
    session.library.filter {
      search.isEmpty || $0.label.localizedCaseInsensitiveContains(search)
        || $0.package.localizedCaseInsensitiveContains(search)
    }
  }

  private var appGrid: some View {
    ScrollView {
      LazyVGrid(
        columns: [GridItem(.adaptive(minimum: 112, maximum: 152), spacing: 16)], spacing: 22
      ) {
        ForEach(results) { app in
          Button {
            model.launch(app)
          } label: {
            VStack(spacing: 9) {
              ZStack {
                if let data = model.icons[app.package], let image = NSImage(data: data) {
                  Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                } else {
                  Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary)
                }
                if model.opening.contains(app.id) { ProgressView() }
              }
              .frame(width: 68, height: 68)
              Text(app.label).lineLimit(2).multilineTextAlignment(.center)
            }
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help(app.id)
          .disabled(model.opening.contains(app.id))
          .task(id: app.package) { await model.loadIcon(app.package) }
        }
      }
      .padding(24)
    }
    .overlay { if results.isEmpty { ContentUnavailableView.search(text: search) } }
    .searchable(text: $search, prompt: "Search apps")
  }
}

private struct DropZone: View {
  let sharing: Bool

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: 18).fill(.regularMaterial)
      RoundedRectangle(cornerRadius: 18).strokeBorder(
        Color.accentColor, style: .init(lineWidth: 2, dash: [8, 5]))
      Label(
        sharing ? "Send to Android Downloads" : "Drop packages to inspect",
        systemImage: sharing ? "square.and.arrow.down" : "shippingbox.and.arrow.backward"
      )
      .font(.title2.weight(.medium)).foregroundStyle(Color.accentColor)
    }
  }
}
