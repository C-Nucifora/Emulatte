import AccessibilityBridge
import AppKit
import EngineClient
import PlayerCore
import PlayerWindows
import SwiftUI

// A grouped form can lay out sibling views as a label and a value.
// Give the form a single footer, even when some paragraphs are conditional.
// Use only in a scrolling view. At zero proposed width, fixedSize can
// request enough height to put each character on a separate line.
struct RuntimeFooter<Content: View>: View {
  @ViewBuilder let content: () -> Content

  var body: some View {
    VStack(alignment: .leading, spacing: 6, content: content)
      .frame(maxWidth: .infinity, alignment: .leading)
      .multilineTextAlignment(.leading)
      .accessibilityElement(children: .contain)
      .fixedSize(horizontal: false, vertical: true)
  }
}

struct RuntimeView: View {
  @ObservedObject var model: LibraryModel
  @ObservedObject var session: RuntimeManager
  @ObservedObject var updates: InstanceUpdates
  @State private var availableGiB: Int?
  @State private var savedSharing: UUID?
  private let bundled = BundledRuntime.current
  private static let teamStatus = SystemSignatures().teamStatus
  private static let acceptsOwnParts = RuntimeLabels.current.development

  private var imageFolder: Binding<URL?> {
    Binding(get: { session.settings.images }, set: session.chooseImages)
  }

  private var stoppedInstance: UUID? {
    guard session.canChangeInstance, session.settings.mode == .managed,
      model.accessibilitySession == nil
    else { return nil }
    return session.settings.selection?.id
  }

  private var needsImage: Bool {
    session.phase == .stopped && session.settings.mode == .managed
      && session.settings.selection == nil && session.settings.images == nil
      && (session.imageSetup != nil
        || (bundled != nil && session.settings.executable == nil && session.settings.renderer == nil))
  }

  private func sound(_ level: OutputLevel, change: @escaping (OutputLevel.Change) -> Void) -> some View {
    Section("Sound") {
      Slider(value: Binding(get: { level.gain }, set: { change(.volume($0)) }), in: 0...1) {
        Text("Volume")
      }
      Toggle("Mute Android", isOn: Binding(get: { level.muted }, set: { change(.mute($0)) }))
        .toggleStyle(.switch)
        .accessibilityIdentifier("androidMuted")
      Text("Silences Android on this Mac, including headphones.")
        .font(.callout).foregroundStyle(.secondary)
    }
  }

  var body: some View {
    Form {
      if session.settings.mode == .managed {
        InstancePicker(model: model, session: session, updates: updates)
      }
      if let setup = session.imageSetup, session.settings.mode == .managed,
        needsImage || setup.manages(session.settings.images)
          || (session.settings.images == nil
            && (updates.snapshot?.state.current?.label != nil || updates.isWaiting || updates.problem != nil))
      {
        ImageSetupView(session: session, updates: updates, setup: setup) {
          choose(
            Self.acceptsOwnParts ? "Android image folder" : "Android system files",
            value: imageFolder, folder: true)
        }
        if needsImage {
          newDisk.disabled(!session.canChangeInstance)
        }
      } else if needsImage {
        AndroidImageSetup {
          choose(
            Self.acceptsOwnParts ? "Android image folder" : "Android system files",
            value: imageFolder, folder: true)
        }.disabled(!session.canChangeInstance)
      }
      UpdateSection(session: session, updates: updates)
      Section {
        HStack(spacing: 14) {
          Image(systemName: "cpu").font(.system(size: 28)).foregroundStyle(Color.accentColor)
          VStack(alignment: .leading, spacing: 3) {
            Text(session.phase.label).font(.headline)
            if session.phase == .waitingForAndroid, session.diskWarning == nil {
              StartProgress(updates: session.updates, fallback: statusDetail)
            } else {
              Text(statusDetail).font(.callout).foregroundStyle(.secondary)
            }
          }
          Spacer()
          controls
        }.padding(.vertical, 4)
        if session.damagedInstance != nil {
          VStack(alignment: .leading, spacing: 8) {
            Label("This Android instance can't start", systemImage: "exclamationmark.triangle.fill")
              .font(.callout.weight(.semibold)).foregroundStyle(.orange)
            Text(
              session.damagedInstanceIsRemovable
                ? "Move it to the Trash, or set it aside and start with an empty one. Setting it aside keeps its files in a renamed folder, which takes up space."
                : "Restore its folder from a backup, or set it aside and start with an empty one. Setting it aside keeps your old apps and data in a renamed folder."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
              Button("Set Aside and Start Fresh…", action: session.setAsideAndStartFresh)
              if session.damagedInstanceIsRemovable {
                Button("Move to Trash…", action: model.removeInstance)
              }
            }.disabled(!session.canChangeInstance)
          }
        }
        if session.instanceFolder != nil, session.hasControl || session.phase == .stopped {
          Button("Show in Finder", action: session.showInstanceInFinder)
            .help("Show the folder that holds this Android instance")
          Text(
            "Development versions of Android keep a log of system and app messages. After you stop Android, you can delete logcat.log and logcat.1.log from this folder."
          )
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if let identity = session.engineIdentity {
          if Self.acceptsOwnParts {
            LabeledContent("Engine version", value: identity.line)
          } else {
            LabeledContent("Android support version", value: identity.version)
          }
        }
        if session.hasControl {
          Button("Show Android System", action: model.openSystem)
          if session.ownsEngine, let runtime = session.runtime {
            LabeledContent(Self.acceptsOwnParts ? "Socket folder" : "Connection folder") {
              Text(runtime.path).textSelection(.enabled).font(.callout.monospaced())
            }
          }
        }
        if let elapsed = session.bootTime, session.ready {
          LabeledContent(
            "Time to load the app list",
            value: elapsed.formatted(
              .units(allowed: [.minutes, .seconds, .milliseconds], width: .abbreviated)))
        }
        if let stall = session.gpuStallMilliseconds, session.hasControl {
          LabeledContent("Last graphics delay", value: "\(stall) ms")
        }
      }
      if let output = session.output {
        sound(output.selected, change: session.changeOutput)
      } else if let id = stoppedInstance, let snapshot = updates.snapshot,
        snapshot.id == id, updates.supportsSound
      {
        sound(OutputPreferences.standard.load(id)) { change in
          guard stoppedInstance == id else { return }
          var level = OutputPreferences.standard.load(id)
          level.apply(change)
          OutputPreferences.standard.save(level, for: id)
          session.objectWillChange.send()
        }
      }
      if let accessibility = model.accessibilitySession {
        AndroidAccessibilitySettings(access: accessibility)
          .task(id: session.ready) {
            if session.ready { await accessibility.inspectPermission() }
          }
          .id(ObjectIdentifier(accessibility))
      } else {
        Section("Android accessibility") {
          if let id = stoppedInstance, savedSharing == id {
            Text("Android is stopped. You can withdraw this instance’s saved permission now.")
            Button("Stop Sharing Android Text and Controls") {
              guard stoppedInstance == id else { return }
              AccessibilityConsent.withdraw(managedInstance: id)
              savedSharing = nil
            }
          } else {
            Text("Start Android to manage sharing with VoiceOver and Switch Control.")
          }
        }
        .onChange(of: stoppedInstance, initial: true) {
          savedSharing = stoppedInstance.flatMap { id in
            AccessibilityConsent(managedInstance: id).canTurnOff ? id : nil
          }
        }
      }
      if let pid = session.enginePID {
        EngineMetricsView(pid: pid, session: session)
      }
      MatchMacSection(matcher: session.hostState)
      Section {
        // Saved settings can still say otherwise, and this is the way back.
        if Self.acceptsOwnParts || session.settings.mode == .attach {
          Picker("Connection", selection: Binding(
            get: { session.settings.mode },
            set: { if session.canChangeInstance { session.settings.mode = $0 } }
          )) {
            Text("Local engine").tag(RuntimeConfiguration.Mode.managed)
            Text("Running engine").tag(RuntimeConfiguration.Mode.attach)
          }.pickerStyle(.segmented)
        }
        if session.settings.mode == .managed {
          engineRow
          if let key = bundled?.avbKey {
            builtIn(
              Self.acceptsOwnParts ? "Android public key" : "Android verification",
              value: $session.settings.avbKey, folder: false,
              version: nil, detail: key.path, canOverride: Self.acceptsOwnParts)
          } else if Self.acceptsOwnParts {
            path("Android public key", value: $session.settings.avbKey, folder: false)
          }
          if !Self.acceptsOwnParts, let bundled, bundled.avbKey == nil {
            Text("Emulatte can’t verify Android. Reinstall Emulatte.")
          } else if Self.acceptsOwnParts,
            session.engineIdentity.map({ $0.variant == "developer" }) ?? session.settings.isDeveloperEngine
          {
            VStack(alignment: .leading, spacing: 4) {
              Label("Development setup", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)
              Text("Emulatte uses avo-vmm-dev. It skips image verification and relaxes SELinux.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
          } else if Self.acceptsOwnParts, session.settings.avbKey == nil, bundled?.avbKey == nil {
            Text("The release engine needs a public key. For a development image, choose avo-vmm-dev.")
              .font(.callout).foregroundStyle(.secondary)
          }
          if !needsImage {
            path(
              RuntimeLabels.current.systemFiles, value: imageFolder,
              empty: session.settings.selection == nil ? nil : "Saved with this instance")
            DataDiskRow(updates: updates) { newDisk }
          }
          rendererRow
        } else if Self.acceptsOwnParts {
          path("Socket folder", value: $session.settings.activeRuntime)
        }
      } header: {
        Text(Self.acceptsOwnParts ? "Runtime for development builds" : "Android setup")
      } footer: {
        RuntimeFooter {
          Text(runtimeHelp)
            .accessibilityIdentifier("runtime-footer-setup")
          if bundled != nil, session.settings.mode == .managed {
            Text(Self.teamStatus)
          }
          if session.settings.mode == .managed, !needsImage {
            if session.settings.selection == nil {
              let suggested = RuntimeConfiguration.suggestedDataSizeGiB
              Text(
                "The suggested limit is \(suggested) GiB (\(finderSize(suggested)) in Finder). Android uses space on this Mac as you add apps and data."
              ).task(id: session.phase) {
                availableGiB =
                  session.phase == .stopped ? RuntimeConfiguration.availableInstanceSpaceGiB : nil
              }
              if let availableGiB {
                Text(
                  availableGiB == 0
                    ? "Less than 1 GiB is available for Android on this Mac."
                    : "About \(finderSize(availableGiB)) is available for Android on this Mac."
                )
                if session.settings.dataSizeGiB > availableGiB {
                  Text("You can set a higher limit. If the disk fills up, Android waits until you free up space.")
                }
              }
            } else {
              Text(
                "Choosing a different folder sets up a new copy of Android. To return to your apps and data, choose this instance from the list above."
              )
              .accessibilityIdentifier("runtime-footer-data")
            }
          }
        }
      }.disabled(!session.canChangeInstance)
      if session.settings.mode == .managed {
        Section {
          numeric(.cpus, value: $session.settings.cpus, unit: "CPUs")
          numeric(.memory, value: $session.settings.memoryMiB, unit: "MB")
          systemDisplaySize
          numeric(.refreshRate, value: $session.settings.refreshRate, unit: "Hz")
        } header: {
          Text("Performance and display")
        } footer: {
          RuntimeFooter {
            Text(
              "This Mac has \(ProcessInfo.processInfo.processorCount) CPU cores and \(ProcessInfo.processInfo.physicalMemory >> 30) GB of memory (1,024 MB per GB)."
            )
            .accessibilityIdentifier("runtime-footer-mac")
            Text("All Android displays use the same refresh rate. Each app window sets its own size.")
              .accessibilityIdentifier("runtime-footer-display")
            if let maximum = RuntimeConfiguration.maximumCPUs,
              session.settings.cpus > ProcessInfo.processInfo.processorCount
            {
              Text(
                "You can give Android up to \(maximum) virtual CPUs. Choosing more than the number of cores on this Mac can slow Android down."
              )
              .accessibilityIdentifier("runtime-footer-cpus")
            }
            if session.settings.rendererFolder(with: bundled) != nil,
              ProcessInfo.processInfo.physicalMemory >> 30 > 30
            {
              Text("When Android uses this Mac’s graphics hardware, you can give Android up to 30,720 MB of memory.")
                .accessibilityIdentifier("runtime-footer-memory")
            }
          }
        }.disabled(session.phase != .stopped)
        if session.gates.memoryReturn {
          Section {
            Toggle("Return unused memory to this Mac", isOn: Binding(
              get: { session.instanceFeatures.returnFreeMemory },
              set: { session.setReturnFreeMemory($0) }
            ))
          } footer: {
            Text("Changes take effect the next time Android starts.")
          }
        }
      }
      Section {
        Toggle("Open at login", isOn: Binding(
          get: { BackgroundLogin.enabled }, set: model.setLogin
        )).disabled(model.changingLogin)
        Toggle("Keep Android ready", isOn: Binding(
          get: { session.background.keepReady }, set: model.setKeepReady
        )).disabled(!model.canChangeKeepReady)
        if session.settings.mode == .managed {
          Toggle("Pause Android when the last app closes", isOn: $session.pauseAfterLastApp)
        }
      } header: {
        Text("Background activity")
      } footer: {
        RuntimeFooter {
          if session.settings.mode == .managed {
            Text("Turn on Keep Android ready to start Android when Emulatte opens.")
              .accessibilityIdentifier("runtime-footer-ready")
            Text(
              "Android pauses 10 seconds after the last app closes, once the library and Android System are closed too. Pausing keeps Android in memory and stops background work, including notifications. Opening an app resumes Android."
            )
            .accessibilityIdentifier("runtime-footer-pause")
            Text(
              "Installs, transfers and folder sharing keep Android awake. So does showing Android notifications on this Mac, for as long as it is on."
            )
            .accessibilityIdentifier("runtime-footer-awake")
          } else {
            Text("To use Keep Android ready, let Emulatte start Android on this Mac.")
          }
        }
      }
    }.formStyle(.grouped)
  }

  private var statusDetail: String {
    if session.diskWarning != nil {
      return InstanceStorage.diskFullMessage(stopping: session.phase == .stopping)
    }
    if let gpu = session.graphics, session.phase != .stopping, session.phase != .paused {
      return session.gpuHasFrame
        ? "Using \(gpu) for graphics" : "\(gpu) · Waiting for Android to show a picture"
    }
    switch session.phase {
    case .stopped: return "You can review an app’s files without starting Android."
    case .waitingForAndroid:
      return "Waiting for Android to respond. Open Android System to see if it needs your attention."
    case .running:
      if session.settings.mode == .attach { return "Connected to Android API \(session.sdk)" }
      return session.settings.rendererFolder(with: bundled) == nil
        ? "Using software for graphics" : "Checking graphics hardware"
    case .paused: return "Resume to use your Android apps."
    default: return "Emulatte"
    }
  }

  @ViewBuilder private var controls: some View {
    switch session.phase {
    case .stopped:
      // The setup above has the one action until there is an image.
      if !needsImage {
        Button(
          session.settings.mode == .managed ? "Start Android" : "Connect", action: session.start
        )
        .disabled(!session.settings.isConfigured || !session.canChangeInstance).buttonStyle(.borderedProminent)
      }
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

  private var runtimeHelp: String {
    if !Self.acceptsOwnParts {
      if session.settings.mode == .attach {
        return "Choose Local engine to let Emulatte start Android on this Mac."
      }
      if bundled == nil { return "This copy of Emulatte is incomplete. Reinstall Emulatte." }
      return "If an app shows a blank screen or distorted graphics, stop Android and click Use Software next to Graphics. Click Use Built-in to switch back."
    }
    if session.settings.mode == .attach {
      return
        "Choose a private folder with control.sock and vsock.sock. Use one display manager per engine. Disconnecting leaves Android running."
    }
    if bundled != nil {
      return "Android needs a Cuttlefish image with Emulatte Guest Service. Override the built-in engine or renderer only for development."
    }
    return
      "Use a trusted avo-vmm executable and a Cuttlefish image with Emulatte Guest Service. Select a gfxstream folder for GPU acceleration. Without one, Android uses software rendering."
  }

  @ViewBuilder private var engineRow: some View {
    if let bundled {
      builtIn(
        Self.acceptsOwnParts ? "Engine" : "Android support",
        value: $session.settings.executable, folder: false,
        version: bundled.version.map { "Emulatte \($0)" }, canOverride: Self.acceptsOwnParts)
    } else if Self.acceptsOwnParts {
      path("Engine", value: $session.settings.executable, folder: false)
    }
  }

  @ViewBuilder private var rendererRow: some View {
    if let bundled {
      builtIn(
        RuntimeLabels.current.graphics,
        value: $session.settings.renderer, folder: true,
        version: bundled.rendererVersion, detail: bundled.rendererBuild,
        canOverride: Self.acceptsOwnParts, software: $session.settings.softwareRendering)
    } else if Self.acceptsOwnParts {
      path(RuntimeLabels.current.graphics, value: $session.settings.renderer, optional: true)
    }
  }

  private func path(
    _ title: String, value: Binding<URL?>, folder: Bool = true, optional: Bool = false,
    empty: String? = nil
  ) -> some View {
    LabeledContent(title) {
      HStack {
        Text(value.wrappedValue?.lastPathComponent ?? empty ?? (optional ? "Software" : "Not selected"))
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
        Button("Choose…") { choose(title, value: value, folder: folder) }
      }
    }
  }

  /// A row for a part the app carries. Choosing a file or folder overrides it.
  private func builtIn(
    _ title: String, value: Binding<URL?>, folder: Bool, version: String?, detail: String? = nil,
    canOverride: Bool = true, software: Binding<Bool>? = nil
  ) -> some View {
    let chosen = value.wrappedValue
    let usesSoftware = chosen == nil && software?.wrappedValue == true
    let name = ["Built in", version].compactMap { $0 }.joined(separator: " · ")
    return LabeledContent(title) {
      HStack {
        Text(chosen?.lastPathComponent ?? (usesSoftware ? "Software" : name))
          .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
          .help(chosen?.path ?? detail ?? title)
        if chosen != nil || usesSoftware {
          Button("Use Built-in") {
            value.wrappedValue = nil
            software?.wrappedValue = false
          }
        } else if let software {
          Button("Use Software") { software.wrappedValue = true }
        }
        if canOverride {
          Button("Override…") { choose(title, value: value, folder: folder) }
        }
      }
    }
  }

  private func choose(_ title: String, value: Binding<URL?>, folder: Bool) {
    guard session.canChangeInstance else { return }
    let requested = session.settings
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
    if panel.runModal() == .OK, session.canChangeInstance, session.settings == requested,
      let url = panel.url
    {
      value.wrappedValue = url
    }
  }

  @ViewBuilder private var systemDisplaySize: some View {
    let width = RuntimeLabels.Field.displayWidth
    let height = RuntimeLabels.Field.displayHeight
    let sizes = DisplayPreset.systemSizes
    let selection = Binding<DisplayPreset?>(
      get: {
        guard session.invalidNumbers[width] == nil, session.invalidNumbers[height] == nil
        else { return nil }
        return sizes.first {
          $0.width == session.settings.displayWidth && $0.height == session.settings.displayHeight
        }
      },
      set: { size in
        guard let size, session.phase == .stopped else { return }
        session.invalidNumbers[width] = nil
        session.invalidNumbers[height] = nil
        var settings = session.settings
        settings.displayWidth = size.width
        settings.displayHeight = size.height
        session.settings = settings
      })
    Picker("System display size", selection: selection) {
      Text("Custom").tag(nil as DisplayPreset?).disabled(true)
      ForEach(sizes, id: \.self) { size in
        Text(size.title).tag(Optional(size))
      }
    }.pickerStyle(.menu)
    numeric(width, value: $session.settings.displayWidth, unit: "px")
    numeric(height, value: $session.settings.displayHeight, unit: "px")
  }

  private func finderSize(_ gib: Int) -> String {
    InstanceStorage.formatted(Int64(gib) << 30)
  }

  private var newDisk: some View {
    let size = session.settings.dataSizeGiB
    // The disk is configured in whole GiB. Show the same capacity in Finder units
    // without changing the value used by validation.
    let equivalent: String?
    if session.invalidNumbers[.newDisk] == nil, size > 0, size <= Int.max >> 30 {
      equivalent = "\(finderSize(size)) in Finder"
    } else {
      equivalent = nil
    }
    return numeric(
      .newDisk, value: $session.settings.dataSizeGiB, unit: "GiB", detail: equivalent)
  }

  private func numeric(
    _ field: RuntimeLabels.Field, value: Binding<Int>, unit: String, detail: String? = nil
  ) -> some View {
    let label = RuntimeLabels.current.label(field)
    let text = Binding(
      get: { session.invalidNumbers[field] ?? String(value.wrappedValue) },
      set: { input in
        guard session.phase == .stopped else { return }
        guard let number = Int(input), number > 0 else {
          session.invalidNumbers[field] = input
          return
        }
        session.invalidNumbers[field] = nil
        value.wrappedValue = number
      })
    return LabeledContent {
      TextField(label, text: text)
        .labelsHidden().multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
        .frame(width: 88)
      Text(unit).foregroundStyle(.secondary).frame(width: 35, alignment: .leading)
    } label: {
      VStack(alignment: .leading, spacing: 2) {
        Text(label)
        if let detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
      }
    }
  }
}

/// A packaged app without a download source needs a local folder.
private struct AndroidImageSetup: View {
  let chooseFolder: @MainActor () -> Void

  private static let guide = URL(
    string: "https://github.com/C-Nucifora/Emulatte/blob/main/Android/Image/README.md")!

  var body: some View {
    Section {
      VStack(alignment: .leading, spacing: 10) {
        Text("Choose Android system files").font(.title2.weight(.semibold))
        Text("This build of Emulatte can’t download Android yet.")
        Text(
          "Choose the folder that contains the Android system files. The guide shows developers how to prepare these files."
        ).font(.callout).foregroundStyle(.secondary)
        HStack(spacing: 14) {
          Button("Choose Android Folder…", action: chooseFolder)
          .buttonStyle(.borderedProminent).controlSize(.large)
          Link("Developer guide", destination: Self.guide)
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      .padding(.vertical, 6)
    }
  }
}

private struct AndroidAccessibilitySettings: View {
  @ObservedObject var access: AccessibilitySession

  var body: some View {
    Section {
      Text(status)
      if access.state == .off || access.state == .revoked {
        Button("Share Android Text and Controls…") { access.requestPermission() }
      }
      if access.canTurnOff {
        if access.state == .off || access.state == .revoked {
          Button("Withdraw Saved Permission") { access.turnOff() }
        } else {
          Button("Stop Sharing Android Text and Controls") { access.turnOff() }
        }
      }
    } header: {
      Text("Android accessibility")
    } footer: {
      Text(AccessibilitySession.explanation)
    }
  }

  private var status: String {
    switch access.state {
    case .inactive:
      access.canTurnOff
        ? "Sharing is inactive. You can withdraw the saved permission now."
        : "To allow sharing, run Android and turn on VoiceOver or Switch Control."
    case .checking: "Checking Android accessibility permission…"
    case .unsupported: "Sharing is off. Update Android to share text and controls."
    case .unavailable: "Sharing is off. Android could not confirm accessibility permission."
    case .asking: "Waiting for your permission."
    case .off: "Sharing is off for this Android instance."
    case .revoked: "Sharing was turned off in Android. Allow it again here to resume."
    case .sharing: "Sharing text and controls from this Android instance."
    }
  }
}
