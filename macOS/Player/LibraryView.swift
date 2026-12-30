import AppKit
import AppLaunchers
import PlayerCore
import SwiftUI

struct LibraryView: View {
  @ObservedObject var model: LibraryModel
  @ObservedObject var session: RuntimeManager
  @State private var dropping = false
  @State private var search = ""
  @FocusState private var searchFocused: Bool
  @FocusState private var focusedApp: GuestApp.ID?
  @Environment(\.layoutDirection) private var layoutDirection
  @State private var columns = 1
  @AppStorage("groupLibraryByCategory") private var grouped = true
  @State private var shownError: LibraryFailure?
  @State private var showingError = false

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
        case .apps: applications.getAppsGuide(model: model, session: session)
        case .packages:
          InstallerView(model: model, session: session) {
            search = ""
            model.page = .apps
          }
        case .sharing:
          SharingView(model: model, session: session, notifications: model.notifications)
        case .runtime: RuntimeView(model: model, session: session, updates: session.updates)
        }
      }
      // The split view probes the detail at zero width. Wrapped text at that
      // width must not set the minimum height of both panes.
      .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
      .navigationTitle((model.page ?? .apps).rawValue)
      .toolbar {
        if model.page == .apps, session.ready {
          if model.appManagement.supported { AndroidSettingsMenu(model: model) }
          Button(action: model.refresh) { Label("Refresh", systemImage: "arrow.clockwise") }
            .help("Refresh applications")
          Toggle(isOn: $grouped) {
            Label("Group by Category", systemImage: "square.grid.3x1.below.line.grid.1x2")
          }
          .help("Group by category")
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
    .sheet(item: $model.appManagement.sheet) { selection in
      AppInfoSheet(selection: selection, model: model, session: session)
    }
    .onChange(of: errors, initial: true) { updateAlert() }
    .onChange(of: showingError) { if !showingError { alertClosed() } }
    .alert(shownError?.title ?? "", isPresented: $showingError, presenting: shownError) { failure in
      if let recovery = recoveryButton(for: failure) {
        recovery
        Button("Not Now", role: .cancel) {}
      } else {
        Button("OK", role: .cancel) {}
      }
    } message: { failure in
      Text(failure.message)
    }
  }

  private func recoveryButton(for failure: LibraryFailure) -> Button<Text>? {
    switch failure.recovery {
    case .page(let page) where model.page != page:
      Button("Show \(page.rawValue)") { model.page = page }
    case .reveal(let location):
      Button("Show in Finder") {
        Task { await model.revealFromWarning(location) }
      }
    case .system where session.hasControl:
      Button("Show Android System", action: model.openSystem)
    case .refresh where session.ready:
      Button("Refresh Applications", action: model.refresh)
    default: nil
    }
  }

  private var runtimeFailure: LibraryFailure? {
    session.error.map {
      LibraryFailure("Android Runtime needs attention", $0, recovery: .page(.runtime))
    }
  }

  private var errors: [LibraryFailure] {
    [runtimeFailure].compactMap { $0 } + model.failures
  }

  /// Shows one error at a time. The session's comes first, because a stopped engine
  /// is often the reason that an install or refresh failed too.
  private func updateAlert() {
    if showingError {
      // The cause can go away by itself, such as a full disk that has room again.
      if let shownError, !errors.contains(shownError) { showingError = false }
    } else if let next = errors.first {
      shownError = next
      showingError = true
    }
  }

  private func alertClosed() {
    if runtimeFailure == shownError {
      session.error = nil
    } else if let shownError {
      model.dismissFailure(shownError)
    }
    shownError = nil
    updateAlert()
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
        || AndroidCategory(android: $0.category).title.localizedCaseInsensitiveContains(search)
    }
    .sorted {
      switch $0.label.localizedStandardCompare($1.label) {
      case .orderedAscending: true
      case .orderedDescending: false
      case .orderedSame: $0.id.text.utf8.lexicographicallyPrecedes($1.id.text.utf8)
      }
    }
  }

  /// Labels that more than one app uses. Those apps show their package too.
  private var sharedLabels: Set<String> {
    let counts = Dictionary(session.library.map { ($0.label, 1) }, uniquingKeysWith: +)
    return Set(counts.filter { $0.value > 1 }.keys)
  }

  private var appGrid: some View {
    let results = results
    let shared = sharedLabels
    let groups = grouped ? AndroidCategory.group(results, by: \.category) : []
    let gap: CGFloat = 16
    let minimum: CGFloat = 112
    let column = GridItem(.flexible(minimum: minimum, maximum: 152), spacing: gap)
    return ScrollViewReader { scroll in
      ScrollView {
        LazyVGrid(
          columns: Array(repeating: column, count: columns),
          alignment: .leading, spacing: 18
        ) {
          // One heading over everything would only say "Other" on most images.
          if groups.count > 1 {
            ForEach(groups, id: \.category) { group in
              Section {
                ForEach(group.items) { tile($0, showsPackage: shared.contains($0.label)) }
              } header: {
                Text(group.category.title).font(.headline).foregroundStyle(.secondary)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .accessibilityAddTraits(.isHeader)
              }
            }
          } else {
            ForEach(results) { tile($0, showsPackage: shared.contains($0.label)) }
          }
        }
        // Measure the available width even when the old columns no longer fit.
        .frame(minWidth: 0, maxWidth: .infinity)
        .onGeometryChange(for: Int.self) { geometry in
          max(1, Int((geometry.size.width + gap) / (minimum + gap)))
        } action: { columns = $0 }
        .padding(24)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
          guard let id = model.appManagement.selectedID else { return .ignored }
          let step: AppGridNavigation<GuestApp.ID>.Direction
          switch key.key {
          case .leftArrow: step = layoutDirection == .leftToRight ? .left : .right
          case .rightArrow: step = layoutDirection == .leftToRight ? .right : .left
          case .upArrow: step = .up
          case .downArrow: step = .down
          default: return .ignored
          }
          let sections = groups.isEmpty ? [results.map(\.id)] : groups.map { $0.items.map(\.id) }
          let grid = AppGridNavigation(sections: sections, columns: columns)
          if let next = grid.neighbor(of: id, toward: step) {
            scroll.scrollTo(next)
            selectApp(next)
          }
          return .handled
        }
        .onKeyPress(.return) {
          guard let app = results.first(where: { $0.id == model.appManagement.selectedID })
          else { return .ignored }
          model.launch(app)
          return .handled
        }
      }
    }
    .onChange(of: results.map(\.id)) {
      if let id = model.appManagement.selectedID, !results.contains(where: { $0.id == id }) {
        model.appManagement.selectedID = nil
      }
    }
    .onChange(of: focusedApp) {
      if let focusedApp, focusedApp != model.appManagement.selectedID {
        model.appManagement.selectedID = focusedApp
      }
    }
    .overlay { if results.isEmpty { ContentUnavailableView.search(text: search) } }
    .searchable(text: $search, prompt: "Search apps")
    .searchFocused($searchFocused)
    .onChange(of: model.focusSearch, initial: true) {
      if model.focusSearch {
        searchFocused = true
        model.focusSearch = false
      }
    }
  }

  // The next key can arrive before SwiftUI has moved focus to the new tile.
  private func selectApp(_ id: GuestApp.ID) {
    model.appManagement.selectedID = id
    focusedApp = id
  }

  private func tile(_ app: GuestApp, showsPackage: Bool) -> some View {
    let selected = model.appManagement.selectedID == app.id
    return Button {
      selectApp(app.id)
    } label: {
      VStack(spacing: 4) {
        ZStack {
          if let icon = model.icons[app.package] {
            Image(decorative: icon, scale: 2)
          } else {
            Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary).padding(8)
          }
          if model.opening.contains(app.id) { ProgressView() }
        }
        .frame(width: CGFloat(LibraryModel.iconPoints), height: CGFloat(LibraryModel.iconPoints))
        Text(app.label).lineLimit(2).multilineTextAlignment(.center)
        if showsPackage {
          Text(app.package).font(.caption).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
        }
      }
      .frame(maxWidth: .infinity)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .background {
      if selected {
        RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.16))
          .strokeBorder(Color.accentColor, lineWidth: 2).padding(-5)
      }
    }
    .focusable(true, interactions: .edit)
    .focused($focusedApp, equals: app.id)
    .simultaneousGesture(TapGesture(count: 2).onEnded { model.launch(app) })
    .accessibilityIdentifier(selected ? "selected-app" : "app")
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityAction(.default) { model.launch(app) }
    .help(details(app))
    .contextMenu { AppContextMenu(model: model, app: app) }
    .disabled(model.opening.contains(app.id))
    .task(id: app) { _ = await model.icon(for: app) }
  }

  private func details(_ app: GuestApp) -> String {
    let category = AndroidCategory(android: app.category)
    return [
      app.versionName.isEmpty ? app.label : "\(app.label) \(app.versionName)",
      category == .other ? nil : category.title,
      app.package,
    ].compactMap(\.self).joined(separator: "\n")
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
