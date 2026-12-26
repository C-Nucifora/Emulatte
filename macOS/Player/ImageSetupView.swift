import PlayerCore
import SwiftUI

struct ImageSetupView: View {
  @ObservedObject var session: RuntimeManager
  @ObservedObject var updates: InstanceUpdates
  let setup: ImageSourceModel
  let chooseFolder: @MainActor () -> Void
  @State private var retry = UUID()

  /// A new check follows a click, and anything the engine says anew about the instance.
  private struct CheckKey: Equatable {
    let retry: UUID
    let instance: InstanceSnapshot?
    let failed: Bool
  }

  private var firstRun: Bool { session.settings.images == nil && session.settings.selection == nil }

  private var currentOffer: ImageOffer? {
    guard updates.problem == nil, session.settings.selection?.id == updates.snapshot?.id else {
      return nil
    }
    return setup.offer(for: updates.snapshot)
  }

  var body: some View {
    Section {
      VStack(alignment: .leading, spacing: 10) {
        if firstRun {
          Text("Set up Android").font(.title2.weight(.semibold))
        }
        if let host = setup.testHost {
          Label("Test images from \(host)", systemImage: "exclamationmark.triangle.fill")
            .font(.callout.weight(.semibold)).foregroundStyle(.orange)
          Text(
            "The environment that opened Emulatte chose this address and the key that signs the images. These images and settings stay apart from the ones Emulatte normally uses."
          )
          .font(.callout).foregroundStyle(.secondary)
        }
        if let step = setup.step {
          progress(step)
        } else {
          if setup.checking {
            HStack {
              Text(firstRun ? "Checking the Android download…" : "Checking for Android updates…")
              Spacer()
              Button("Cancel", action: setup.cancel)
            }
          } else if let offer = currentOffer {
            details(offer)
          }
          if let message = updates.problem ?? setup.message {
            Text(message).foregroundStyle(.secondary)
          }
          HStack(spacing: 12) {
            if firstRun || currentOffer?.canInstall == true {
              Button(installTitle, action: install)
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(
                  currentOffer?.canInstall != true || setup.checking || !session.canChangeInstance
                    || session.invalidNumbers["New data disk"] != nil)
            }
            if updates.problem != nil {
              Button("Check Again", action: updates.refresh)
            } else if setup.message != nil && currentOffer == nil {
              Button("Check Again") { retry = UUID() }
            } else if !firstRun && !setup.checking {
              Button("Check for Updates") { retry = UUID() }
            }
            if firstRun {
              Button("Choose Android Folder…", action: chooseFolder)
                .disabled(!session.canChangeInstance)
            }
          }
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      .padding(.vertical, 6)
    }
    .task(id: CheckKey(retry: retry, instance: updates.snapshot, failed: updates.problem != nil)) {
      // Without the engine's word on the instance, an offer could only be a guess.
      let instance = updates.snapshot
      guard updates.problem == nil, session.settings.selection?.id == instance?.id else { return }
      await setup.check(instance: instance) {
        // A fresh state read checks the label and key again under the instance
        // lock before the recovered note can reach the record.
        guard session.settings.mode == .managed, session.settings.selection?.id == instance?.id,
          updates.snapshot == instance else { return }
        updates.refresh()
      }
    }
    .id(session.settings.selection?.id)
  }

  private var installTitle: String {
    firstRun || currentOffer?.isUpdate != true ? "Download Android" : "Install Update"
  }

  @ViewBuilder private func details(_ offer: ImageOffer) -> some View {
    if let refusal = offer.refusal {
      Text("Android \(offer.version) (\(String(offer.sequence))) can't update this Android").font(.headline)
      if updates.stage == .unidentified {
        Text(
          "The available download doesn’t match the waiting update. If you set up another copy of Android, it starts without your apps and data. Both versions stay on this Mac."
        )
      } else {
        Text(refusal)
      }
    } else if offer.isUpdate {
      Text("Android update available · \(offer.version) (\(String(offer.sequence)))").font(.headline)
      Text(UpdateText.beforeUpdate(confirmedBelowMinimum: updates.snapshot?.confirmedBelowMinimum == true))
      if session.phase != .stopped {
        Text("Stop Android to install the update.")
      } else {
        sizes(offer)
      }
      if let note = offer.wentBackNote {
        Text(note).font(.callout).foregroundStyle(.secondary)
      }
    } else {
      Text("Android \(offer.version)")
      sizes(offer)
      Text("Android uses space on this Mac as you add apps and data.")
        .font(.callout).foregroundStyle(.secondary)
      if offer.leavesInstance {
        Text(
          "This download sets up a new copy of Android. To open your existing apps and data, choose your previous instance from the list above."
        )
        .font(.callout).foregroundStyle(.secondary)
      }
    }
  }

  private func sizes(_ offer: ImageOffer) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      if offer.downloadBytes < offer.fullDownloadBytes {
        if offer.downloadBytes == 0 {
          Text("All the files appear to be on this Mac.")
        } else {
          Text("Estimated download · \(size(offer.downloadBytes))")
        }
        Text("Up to \(size(offer.fullDownloadBytes)) if saved files can’t be reused.")
      } else {
        Text("Download up to \(size(offer.fullDownloadBytes))")
      }
      Text("A fresh install needs about \(size(offer.spaceBytes)) of free space.")
      if offer.isUpdate {
        Text("Allow more space while both versions are kept.")
      }
    }
    .foregroundStyle(.secondary)
  }

  @ViewBuilder private func progress(_ step: String) -> some View {
    HStack {
      Text(setup.cancelling ? "Stopping…" : step)
      Spacer()
      Button("Cancel", action: setup.cancel).disabled(setup.cancelling)
    }
    if setup.bytesTotal > 0 {
      ProgressView(value: Double(setup.bytesDone), total: Double(setup.bytesTotal))
      Text("\(size(setup.bytesDone)) of \(size(setup.bytesTotal))").monospacedDigit()
    } else {
      ProgressView().controlSize(.small)
    }
  }

  private func size(_ bytes: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
  }

  private func install() {
    guard session.canChangeInstance, currentOffer?.canInstall == true else { return }
    let requested = session.settings
    setup.install(settings: requested, onFailure: {
      guard session.settings.mode == .managed, session.settings.selection == requested.selection else {
        return
      }
      updates.refresh()
    }) { images, selection, updated in
      // The download can outlive this page. Leave a later selection alone.
      guard session.settings.mode == .managed, session.settings.selection == requested.selection,
        session.settings.images == requested.images else { return }
      var settings = session.settings
      if !updated || requested.images != nil { settings.images = images }
      settings.selection = selection
      session.settings = settings
      if updated {
        // Let the model finish the install before the manager tries to start.
        Task { @MainActor in
          guard session.settings.mode == .managed, session.settings.selection == selection else { return }
          session.start()
        }
      } else if requested.selection == selection {
        updates.refresh()
      }
    }
  }
}
