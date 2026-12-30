import APKInspector
import AppKit
import PlayerCore
import SwiftUI

struct InstallerView: View {
  @ObservedObject var model: LibraryModel
  @ObservedObject var session: RuntimeManager
  let showApplications: () -> Void

  var body: some View {
    if model.packages.isEmpty {
      ContentUnavailableView {
        Label("Open an Android package", systemImage: "shippingbox")
      } description: {
        Text(
          "Drop an APK, APKS, APKM or XAPK here to review its permissions and check compatibility."
        )
        .frame(maxWidth: 360)
      } actions: {
        Button("Choose Files…", action: model.choosePackages).controlSize(.large).buttonStyle(
          .borderedProminent)
      }
    } else {
      VStack(spacing: 0) {
        HStack {
          Image(systemName: "doc.zipper").foregroundStyle(.secondary)
          Picker("Package", selection: $model.selectedPackage) {
            ForEach(model.packages) { item in
              Text(item.url.lastPathComponent).tag(Optional(item.id))
            }
          }
          .labelsHidden()
          if let id = model.selectedPackage {
            Button {
              model.remove(id)
            } label: {
              Label("Remove", systemImage: "xmark.circle.fill")
            }
            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            .disabled(model.installing == id).help("Remove from the installer")
          }
        }
        .padding(.horizontal, 22).padding(.vertical, 12)
        Divider()
        if let item = model.packages.first(where: { $0.id == model.selectedPackage }) {
          let sdk = session.sdk
          if item.needsInspection(forSDK: sdk) {
            Spacer()
            ProgressView("Selecting APKs for Android API \(sdk)…")
              .task(id: sdk) { await model.reinspect(item, sdk: sdk) }
              .id(item.id)
            Spacer()
          } else if let archive = item.archive {
            details(item, archive: archive)
          } else if let failure = item.failure {
            ContentUnavailableView {
              Label("Cannot read this package", systemImage: "exclamationmark.triangle")
            } description: {
              Text(failure)
            } actions: {
              Button("Choose Files…", action: model.choosePackages)
            }
          } else {
            Spacer()
            ProgressView("Inspecting package…")
            Spacer()
          }
        }
      }
    }
  }

  private func details(_ item: PackageItem, archive: PackageArchive) -> some View {
    let summary = archive.summary
    return VStack(spacing: 0) {
      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          HStack(spacing: 16) {
            PackageArtwork(icon: summary.icon)
            VStack(alignment: .leading, spacing: 4) {
              Text(summary.label).font(.title2.bold()).lineLimit(2)
              Text(summary.packageName).font(.body.monospaced()).foregroundStyle(.secondary)
                .textSelection(.enabled)
              Text("\(summary.format.rawValue.uppercased())  ·  App \(size(summary.installBytes))")
                .foregroundStyle(.secondary)
              if !summary.obbFiles.isEmpty {
                let count = summary.obbFiles.count
                let files = count == 1 ? "1 file" : "\(count) files"
                Text("Game data  ·  \(files)  ·  \(size(summary.obbBytes)) in Android")
                  .foregroundStyle(.secondary)
              }
            }
          }
          if let issue = unavailable(summary) {
            Label(issue, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
          }
          Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
            row("Version", "\(summary.versionName ?? "Unknown") (\(summary.versionCode))")
            row("Minimum Android API", summary.minSdk.map(String.init) ?? "Unspecified")
            row("Target Android API", summary.targetSdk.map(String.init) ?? "Unspecified")
            row(
              "Native libraries",
              summary.nativeABIs.isEmpty
                ? "None declared" : summary.nativeABIs.joined(separator: ", "))
          }
          Divider()
          partList("Selected APKs", summary.parts.map(\.installName), expanded: true)
          if !summary.skippedSplits.isEmpty { partList("Skipped splits", summary.skippedSplits) }
          if !summary.obbFiles.isEmpty {
            partList("Game data", summary.obbFiles.map(\.name))
          }
          if !summary.leftOut.isEmpty { partList("Not installed", summary.leftOut) }
          partList("Requested permissions", summary.permissions)
          Text(
            "These details come from the package. Android verifies signatures during installation. Only install software you trust."
          )
          .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(24)
      }
      Divider()
      if model.showsInstallResult, let message = item.result.message, model.installing != item.id {
        VStack(alignment: .leading, spacing: 8) {
          Label(message, systemImage: "exclamationmark.triangle.fill")
            .fixedSize(horizontal: false, vertical: true)
          if case .locked = item.result, session.ready {
            Button("Show Android System", action: model.openSystem)
          }
          if item.result.needsCheck {
            checkInstallation(summary)
          } else if item.lastCopy != nil && model.refreshState == .failed && session.ready {
            Button("Refresh Applications", action: model.refresh)
          }
          if item.result.gameDataFailure?.reason == .needsPermission, session.ready,
            model.appManagement.supported
          {
            Button("Open Guest Service Settings") {
              model.showAndroidPage(.app("org.local.emulatte.guest"))
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 22).padding(.top, 12)
      }
      let deciding =
        !item.result.complete && model.installing != item.id && unavailable(summary) == nil
      let notices = [deciding ? summary.gameDataNotice : nil, summary.leftOutNotice]
      ForEach(notices.compactMap(\.self), id: \.self) { notice in
        Label(notice, systemImage: "info.circle")
          .font(.callout).fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 22).padding(.top, 12)
      }
      HStack {
        if let bytes = model.gameDataBytes, model.installing == item.id {
          VStack(alignment: .leading, spacing: 4) {
            if summary.obbBytes == 0 || bytes == summary.obbBytes {
              ProgressView("Waiting for Android to confirm game data…").controlSize(.small)
            } else {
              Text("Copying game data  ·  \(size(bytes)) of \(size(summary.obbBytes))")
              ProgressView(value: Double(bytes), total: Double(summary.obbBytes))
            }
          }
          Spacer()
          Button("Cancel", action: model.cancelInstall)
            .help("Keep the installed app and any completed files.")
        } else if item.result.complete && model.installing != item.id {
          Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
          Spacer()
          if model.refreshState == .refreshing {
            ProgressView("Refreshing applications…").controlSize(.small)
          } else if model.refreshState == .failed {
            Button("Refresh Applications", action: model.refresh).disabled(!session.ready)
          } else if session.library.contains(where: { $0.package == summary.packageName }) {
            Button("Show Applications", action: showApplications)
          } else {
            Text("No launcher listed for this package.").foregroundStyle(.secondary)
          }
        } else if model.installing == item.id {
          ProgressView().controlSize(.small)
          Text(model.installWait?.message ?? "Sending the app to Android…")
            .fixedSize(horizontal: false, vertical: true)
          Spacer()
          Button("Cancel", action: model.cancelInstall)
            .help("Stop the transfer. Android may finish an installation you already confirmed.")
          Button("Show Android System", action: model.openSystem)
            .help("If another app covers the prompt, right-click in Android System to go back.")
        } else if let reason = unavailable(summary) {
          Label("Installation unavailable", systemImage: "minus.circle").foregroundStyle(.secondary)
            .help(reason)
          Spacer()
          Button("Open Another…", action: model.choosePackages)
        } else if session.ready {
          Text("\(summary.parts.count) \(summary.parts.count == 1 ? "APK" : "APKs") selected")
            .foregroundStyle(.secondary)
          Spacer()
          let retry = item.result.needsCheck || item.lastCopy != nil
          Button(retry ? "Install Again…" : "Install…") {
            model.install(item.id, reviewed: archive)
          }
          .buttonStyle(.borderedProminent).disabled(model.installing != nil)
        } else {
          Text("Android must be running to install.").foregroundStyle(.secondary)
          Spacer()
          if session.phase == .stopped || session.phase == .paused {
            Button(startTitle, action: model.start).buttonStyle(.borderedProminent)
          } else {
            ProgressView().controlSize(.small)
          }
        }
      }
      .controlSize(.large).padding(.horizontal, 22).padding(.vertical, 12)
    }
  }

  @ViewBuilder private func checkInstallation(_ summary: PackageSummary) -> some View {
    if !session.ready {
      Text("Start or resume Android, then check Applications before installing again.")
    } else if model.refreshState == .refreshing {
      ProgressView("Refreshing applications…").controlSize(.small)
    } else {
      if model.refreshState == .failed {
        Text("Applications couldn't be refreshed. Check Android Settings before installing again.")
      } else if session.library.contains(where: { $0.package == summary.packageName }) {
        Text("This app appears in Applications. Check its version before installing again.")
        Button("Show Applications", action: showApplications)
      } else {
        Text("This app isn't listed. Check Android Settings before installing again.")
      }
      Button("Refresh Applications", action: model.refresh)
    }
  }

  private var startTitle: String {
    if session.phase == .paused { return "Resume Android" }
    if !session.settings.isConfigured { return "Set Up Android…" }
    return session.settings.mode == .attach ? "Connect" : "Start Android"
  }

  private func unavailable(_ summary: PackageSummary) -> String? {
    if let issue = summary.compatibility(forSDK: session.sdk).first(where: \.isBlocking) {
      return issue.message
    }
    if summary.hasLooseExpansions {
      return "Choose an XAPK that includes the game data."
    }
    return nil
  }

  private func size(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
  }

  private func row(_ label: String, _ value: String) -> some View {
    GridRow {
      Text(label).foregroundStyle(.secondary)
      Text(value).textSelection(.enabled)
    }
  }

  @ViewBuilder private func partList(_ name: String, _ parts: [String], expanded: Bool = false)
    -> some View
  {
    if expanded {
      VStack(alignment: .leading, spacing: 8) {
        Text("\(name) (\(parts.count))").font(.headline)
        partNames(parts)
      }
    } else {
      DisclosureGroup("\(name) (\(parts.count))") {
        partNames(parts).padding(.top, 6)
      }.disabled(parts.isEmpty)
    }
  }

  private func partNames(_ names: [String]) -> some View {
    // The archive decides how many there are.
    LazyVStack(alignment: .leading, spacing: 5) {
      ForEach(names.indices, id: \.self) { index in
        Text(names[index]).font(.callout.monospaced()).textSelection(.enabled)
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct PackageArtwork: View {
  let icon: PackageIcon?
  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: 17).fill(Color.secondary.opacity(0.1))
      switch icon {
      case .bitmap(let data): bitmap(data)
      case .adaptive(let background, .bitmap(let data), _):
        if case .color(let color) = background {
          Color(
            red: Double((color >> 16) & 255) / 255,
            green: Double((color >> 8) & 255) / 255,
            blue: Double(color & 255) / 255)
        }
        bitmap(data)
      default: fallback
      }
    }.frame(width: 72, height: 72).clipShape(RoundedRectangle(cornerRadius: 17))
  }

  @ViewBuilder private func bitmap(_ data: Data) -> some View {
    if let image = IconImage.decode(data) {
      Image(decorative: image, scale: 1).resizable().interpolation(.high).scaledToFit()
    } else {
      fallback
    }
  }

  private var fallback: some View {
    Image(systemName: "shippingbox.fill").font(.system(size: 34)).foregroundStyle(.secondary)
  }
}
