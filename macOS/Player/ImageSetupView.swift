import PlayerCore
import SwiftUI

struct ImageSetupView: View {
  @ObservedObject var session: RuntimeManager
  let setup: ImageSourceModel
  let chooseFolder: () -> Void
  @State private var retry = UUID()

  private var firstRun: Bool { session.settings.images == nil }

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
          } else if let offer = setup.offer {
            details(offer)
          }
          if let message = setup.message {
            Text(message).foregroundStyle(.secondary)
          }
          HStack(spacing: 12) {
            if firstRun || setup.offer?.canInstall == true {
              Button(installTitle, action: install)
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(
                  setup.offer?.canInstall != true || setup.checking || session.phase != .stopped
                    || session.invalidNumbers["New data disk"] != nil)
            }
            if setup.message != nil && setup.offer == nil {
              Button("Check Again") { retry = UUID() }
            } else if !firstRun && !setup.checking {
              Button("Check for Updates") { retry = UUID() }
            }
            if firstRun {
              Button("Choose Image Folder…", action: chooseFolder)
            }
          }
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      .padding(.vertical, 6)
    }
    .task(id: retry) { await setup.check(selection: session.settings.selection) }
    .id(session.settings.selection?.id)
  }

  private var installTitle: String {
    if setup.offer?.isRepair == true { return "Repair Images" }
    return firstRun || setup.offer?.isUpdate == false ? "Download Android" : "Install Update"
  }

  @ViewBuilder private func details(_ offer: ImageOffer) -> some View {
    if offer.isRepair && offer.canInstall {
      Text("Android \(offer.version)")
      Text(
        "Emulatte can't confirm its saved copy of these images. Repairing it downloads only what is missing or damaged, at most \(size(offer.downloadBytes)). Your apps and data stay."
      )
      if session.phase != .stopped { Text("Stop Android to repair the images.") }
    } else if offer.isUpdate {
      Text("Android update available · \(offer.version) (\(String(offer.sequence)))").font(.headline)
      if !offer.canInstall {
        Text("This release needs a separate data disk. Emulatte can't move your apps and data yet.")
      } else if session.phase != .stopped {
        Text("Stop Android to install the update.")
      } else {
        Text("This release keeps your current images and data disk.")
      }
    } else {
      Text("Android \(offer.version)")
      Text("Download \(size(offer.downloadBytes)) · About \(size(offer.spaceBytes)) of free space needed")
        .foregroundStyle(.secondary)
      Text("Saved parts are reused. The data disk grows as you use Android.")
        .font(.callout).foregroundStyle(.secondary)
      if offer.leavesInstance {
        Text(
          "This Mac has an Android instance made from other images. This release starts with an empty data disk. The other instance keeps its apps and data in its own folder."
        )
        .font(.callout).foregroundStyle(.secondary)
      }
    }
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
    guard session.phase == .stopped else { return }
    setup.install(settings: session.settings) { images, selection in
      var settings = session.settings
      settings.images = images
      settings.selection = selection
      session.settings = settings
    }
  }
}
