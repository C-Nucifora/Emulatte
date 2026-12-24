import AppKit
import PlayerCore
import SwiftUI

struct RuntimeView: View {
  @ObservedObject var model: LibraryModel
  @ObservedObject var session: RuntimeManager
  @State private var availableGiB: Int?

  var body: some View {
    Form {
      Section {
        HStack(spacing: 14) {
          Image(systemName: "cpu").font(.system(size: 28)).foregroundStyle(Color.accentColor)
          VStack(alignment: .leading, spacing: 3) {
            Text(session.phase.label).font(.headline)
            Text(statusDetail).font(.callout).foregroundStyle(.secondary)
          }
          Spacer()
          controls
        }.padding(.vertical, 4)
        if session.damagedInstance != nil {
          VStack(alignment: .leading, spacing: 8) {
            Label("This Android instance can't start", systemImage: "exclamationmark.triangle.fill")
              .font(.callout.weight(.semibold)).foregroundStyle(.orange)
            Text(
              "Restore its folder from a backup, or set it aside and start with an empty one. Setting it aside keeps your old apps and data in a renamed folder."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Set Aside and Start Fresh…", action: session.setAsideAndStartFresh)
          }
        }
        if session.instanceFolder != nil, session.hasControl || session.phase == .stopped {
          Button("Show in Finder", action: session.showInstanceInFinder)
            .help("Show the folder that holds this Android instance")
        }
        if let identity = session.engineIdentity {
          LabeledContent("Engine version", value: identity.line)
        }
        if session.hasControl {
          Button("Show Android System", action: model.openSystem)
          if session.ownsEngine, let runtime = session.runtime {
            LabeledContent("Socket folder") {
              Text(runtime.path).textSelection(.enabled).font(.callout.monospaced())
            }
          }
        }
        if let elapsed = session.bootTime, session.ready {
          LabeledContent(
            "Time to app list",
            value: elapsed.formatted(
              .units(allowed: [.minutes, .seconds, .milliseconds], width: .abbreviated)))
        }
        if let stall = session.gpuStallMilliseconds, session.hasControl {
          LabeledContent("Last GPU stall", value: "\(stall) ms")
        }
      }
      if let pid = session.enginePID {
        EngineMetricsView(pid: pid, session: session)
      }
      MatchMacSection(matcher: session.hostState)
      Section {
        Picker("Connection", selection: $session.settings.mode) {
          Text("Local engine").tag(RuntimeConfiguration.Mode.managed)
          Text("Running engine").tag(RuntimeConfiguration.Mode.attach)
        }.pickerStyle(.segmented)
        if session.settings.mode == .managed {
          path("Engine", value: $session.settings.executable, folder: false)
          if session.engineIdentity.map({ $0.variant == "developer" }) ?? session.settings.isDeveloperEngine {
            VStack(alignment: .leading, spacing: 4) {
              Label("Developer engine", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)
              Text("This build is for development images and relaxes SELinux.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
          }
          path("Android images", value: $session.settings.images)
          if session.settings.selection != nil {
            LabeledContent("Data disk", value: "\(session.settings.dataSizeGiB) GiB")
          } else {
            numeric("New data disk", value: $session.settings.dataSizeGiB, unit: "GiB")
          }
          path("GPU renderer", value: $session.settings.renderer, optional: true)
        } else {
          path("Socket folder", value: $session.settings.activeRuntime)
        }
      } header: {
        Text("Runtime")
      } footer: {
        Text(
          session.settings.mode == .managed
            ? "Use a trusted avo-vmm executable and a Cuttlefish image with Emulatte Guest Service. Select a gfxstream folder for GPU acceleration. Without one, Android uses software rendering."
            : "Choose a private folder with control.sock and vsock.sock. Use one display manager per engine. Disconnecting leaves Android running."
        )
        if session.settings.mode == .managed {
          if session.settings.selection == nil {
            Text(
              "The suggested capacity is \(RuntimeConfiguration.suggestedDataSizeGiB) GiB. The disk grows as Android writes data. Matching images keep their existing disk and capacity."
            ).task(id: session.phase) {
              availableGiB =
                session.phase == .stopped ? RuntimeConfiguration.availableInstanceSpaceGiB : nil
            }
            if let availableGiB {
              Text(
                availableGiB == 0
                  ? "Less than 1 GiB is free on the volume for Android data."
                  : "\(availableGiB) GiB is free on the volume for Android data."
              )
              if session.settings.dataSizeGiB > availableGiB {
                Text("You can choose a larger disk. Android waits if the volume fills up.")
              }
            }
          } else {
            Text(
              "Emulatte starts from a private copy. Choose the image folder again to import a new build. A different build starts with its own data disk."
            )
          }
        }
      }.disabled(session.phase != .stopped)
      if session.settings.mode == .managed {
        Section {
          numeric("Virtual CPUs", value: $session.settings.cpus, unit: "CPUs")
          numeric("Memory", value: $session.settings.memoryMiB, unit: "MiB")
          numeric("System display width", value: $session.settings.displayWidth, unit: "px")
          numeric("System display height", value: $session.settings.displayHeight, unit: "px")
          numeric("Refresh rate", value: $session.settings.refreshRate, unit: "Hz")
        } header: {
          Text("Virtual machine")
        } footer: {
          Text(
            "This Mac has \(ProcessInfo.processInfo.processorCount) CPU cores and \(ProcessInfo.processInfo.physicalMemory >> 30) GiB of memory. All Android displays use the same refresh rate. Each app window sets its own size."
          )
          if let maximum = RuntimeConfiguration.maximumCPUs,
            session.settings.cpus > ProcessInfo.processInfo.processorCount
          {
            Text(
              "The hypervisor allows up to \(maximum) virtual CPUs. Assigning more than the physical core count can slow Android down."
            )
          }
          if session.settings.renderer != nil, ProcessInfo.processInfo.physicalMemory >> 30 > 30 {
            Text("GPU rendering supports up to 30,720 MiB of guest memory.")
          }
        }.disabled(session.phase != .stopped)
        Section {
          Toggle("Pause Android when the last app closes", isOn: $session.pauseAfterLastApp)
        } header: {
          Text("Background activity")
        } footer: {
          Text(
            "Android pauses 10 seconds after the last app closes, once the library and Android System are closed too. Pausing keeps Android in memory and stops background work, including notifications. Opening an app resumes Android."
          )
          Text(
            "Installs, transfers and folder sharing keep Android awake. So does showing Android notifications on this Mac, for as long as it is on."
          )
        }
      }
    }.formStyle(.grouped)
  }

  private var statusDetail: String {
    if let warning = session.diskWarning {
      return session.phase == .stopping
        ? "\(warning) Android can then finish stopping." : warning
    }
    if let gpu = session.graphics, session.phase != .stopping, session.phase != .paused {
      return session.gpuHasFrame
        ? "Rendering on \(gpu)" : "\(gpu) · Waiting for the first GPU frame"
    }
    switch session.phase {
    case .stopped: return "Inspect packages without starting Android."
    case .waitingForAndroid:
      return "Waiting for the guest service. Check Android System for prompts."
    case .running:
      if session.settings.mode == .attach { return "Connected to Android API \(session.sdk)" }
      return session.settings.renderer == nil ? "Software rendering" : "Waiting for GPU information"
    case .paused: return "Resume to use your Android apps."
    default: return "Emulatte"
    }
  }

  @ViewBuilder private var controls: some View {
    switch session.phase {
    case .stopped:
      Button(session.settings.mode == .managed ? "Start Android" : "Connect", action: session.start)
        .disabled(!session.settings.isConfigured).buttonStyle(.borderedProminent)
    case .starting, .waitingForAndroid:
      ProgressView().controlSize(.small)
      if session.hasControl, !session.ownsEngine {
        Button("Resume Engine", action: session.togglePause)
      }
      Button("Cancel", action: session.requestStop)
    case .running, .paused:
      Button(session.ready ? "Pause" : "Resume", action: session.togglePauseByHand)
      Button(session.ownsEngine ? "Stop" : "Disconnect", action: session.requestStop)
    case .stopping:
      ProgressView().controlSize(.small)
      if session.ownsEngine { Button("Force Stop…", action: session.forceStop) }
    }
  }

  private func path(
    _ title: String, value: Binding<URL?>, folder: Bool = true, optional: Bool = false
  ) -> some View {
    LabeledContent(title) {
      HStack {
        Text(value.wrappedValue?.lastPathComponent ?? (optional ? "Software" : "Not selected"))
          .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
          .help(value.wrappedValue?.path ?? title)
        if value.wrappedValue != nil {
          Button {
            value.wrappedValue = nil
          } label: {
            Label("Clear", systemImage: "xmark.circle.fill")
          }
          .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
        }
        Button("Choose…") {
          let panel = NSOpenPanel()
          panel.title = title
          panel.canChooseDirectories = folder
          panel.canChooseFiles = !folder
          panel.allowsMultipleSelection = false
          panel.directoryURL = value.wrappedValue?.deletingLastPathComponent()
          if panel.directoryURL == nil, !folder {
            let engine = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "Engine")
            if FileManager.default.fileExists(atPath: engine.appending(path: "avo-vmm").path) {
              panel.directoryURL = engine
            }
          }
          if panel.runModal() == .OK, session.phase == .stopped { value.wrappedValue = panel.url }
        }
      }
    }
  }

  private func numeric(_ name: String, value: Binding<Int>, unit: String) -> some View {
    let text = Binding(
      get: { session.invalidNumbers[name] ?? String(value.wrappedValue) },
      set: { input in
        guard session.phase == .stopped else { return }
        guard let number = Int(input), number > 0 else {
          session.invalidNumbers[name] = input
          return
        }
        session.invalidNumbers[name] = nil
        value.wrappedValue = number
      })
    return LabeledContent(name) {
      TextField(name, text: text)
        .labelsHidden().multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
        .frame(width: 88)
      Text(unit).foregroundStyle(.secondary).frame(width: 35, alignment: .leading)
    }
  }
}
