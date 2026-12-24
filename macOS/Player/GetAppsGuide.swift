import PlayerCore
import SwiftUI

extension View {
  /// Shows how to add apps while Android has only its own, or when the menu asks.
  func getAppsGuide(model: LibraryModel, session: RuntimeManager) -> some View {
    modifier(GetAppsGuide(model: model, session: session))
  }
}

extension LibraryDelegate {
  @objc func getApps() {
    GetApps.shared.reopened = true
    model.page = .apps
    showLibrary()
  }
}

private struct GetAppsGuide: ViewModifier {
  let model: LibraryModel
  @ObservedObject var session: RuntimeManager
  @ObservedObject var apps = GetApps.shared

  /// The app list is only known once Android has started.
  private var noAddedApps: Bool {
    (session.phase == .running || session.phase == .paused)
      && !AppSourceLibrary.hasAddedApp(session.library)
  }

  func body(content: Content) -> some View {
    content.safeAreaInset(edge: .top, spacing: 0) {
      if noAddedApps || apps.reopened { guide }
    }
  }

  private var guide: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Get apps").font(.headline).accessibilityAddTraits(.isHeader)
        Spacer()
        // With no added apps the guide stays, so there is nothing to close.
        if !noAddedApps {
          Button {
            apps.reopened = false
          } label: {
            Label("Close", systemImage: "xmark.circle.fill")
          }
          .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
          .help("Close")
        }
      }
      Text(
        "Drop an APK, XAPK, APKS or APKM file on this window, or choose File > Open Package. Check the details, then click Install. You can also get F-Droid, a catalogue of open source apps, from f-droid.org."
      )
      .fixedSize(horizontal: false, vertical: true)
      shortcut
    }
    .padding(.horizontal, 22).padding(.vertical, 16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.bar)
    .overlay(alignment: .bottom) { Divider() }
  }

  @ViewBuilder private var shortcut: some View {
    switch apps.download {
    case .idle:
      getButton
    case .running(let progress):
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          if let progress, let total = progress.total {
            ProgressView(value: Double(min(progress.received, total)), total: Double(total))
          } else {
            ProgressView().progressViewStyle(.linear)
          }
          Text(status(progress)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .frame(maxWidth: 280)
        Button("Cancel", action: apps.cancel)
      }
    case .failed(let message):
      Label(message, systemImage: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange).textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
      getButton
    }
  }

  private var getButton: some View {
    Button("Get F-Droid") {
      apps.getFDroid { model.inspect([$0]) }
    }
    .buttonStyle(.borderedProminent)
  }

  private func status(_ progress: AppSourceProgress?) -> String {
    guard let progress else { return "Connecting to f-droid.org…" }
    func size(_ bytes: Int64) -> String {
      ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    guard let total = progress.total else { return "Downloaded \(size(progress.received))" }
    return "Downloaded \(size(progress.received)) of \(size(total))"
  }
}
