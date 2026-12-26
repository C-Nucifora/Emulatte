import AppKit
import AppLaunchers
import EngineClient
import Foundation
import PlayerCore
import Synchronization

/// The manager's side of every launcher's private link, for one run of Android.
///
/// A launcher names nothing that this could take on trust. Its app comes from
/// the bundle that the kernel started, and its panel from the lock it holds.
/// `Docs/Design/Admission.md` has the reasons.
final class LauncherHost: Sendable {
  private final class Launcher: Sendable {
    struct Drop {
      /// Changes when a drop ends, so that a late import isn't added to the next.
      var number = 0
      var names: [String] = []
      var importing: [Task<Void, Never>] = []
    }
    let id = UUID()
    let process: pid_t
    let app: LauncherApp
    private let connection = Mutex<LauncherConnection?>(nil)
    private let drop = Mutex(Drop())

    init(process: pid_t, app: LauncherApp) {
      self.process = process
      self.app = app
    }

    func opened(_ connection: LauncherConnection) { self.connection.withLock { $0 = connection } }

    func close() {
      endDrop()
      connection.withLock { $0 }?.close()
    }

    /// Imports a file for the drop that is under way.
    func add(
      _ file: OwnedDescriptor, to guest: GuestClient, reply: LauncherConnection.Reply
    ) {
      drop.withLock { drop in
        let number = drop.number
        drop.importing.append(
          Task {
            do {
              let name = try await GuestFiles(route: guest.route).send(file)
              let isCurrent = self.drop.withLock { drop in
                guard drop.number == number else { return false }
                drop.names.append(name)
                return true
              }
              reply(isCurrent ? .done : .refused(.failed))
            } catch {
              reply(.refused(LauncherHost.refusal(for: error)))
            }
          })
      }
    }

    /// Stops what still copies and returns the files that arrived.
    @discardableResult func endDrop() -> [String] {
      drop.withLock { drop in
        for task in drop.importing { task.cancel() }
        defer { drop = Drop(number: drop.number + 1) }
        return drop.names
      }
    }
  }

  /// Which process had each panel last, to unplug it if the process didn't.
  private final class Processes: Sendable {
    private let last = Mutex<[Int: pid_t]>([:])
    subscript(display: Int) -> pid_t? {
      get { last.withLock { $0[display] } }
      set { last.withLock { $0[display] = newValue } }
    }
  }

  private let session: UUID
  private let owner: LauncherOwner
  private let channel: EngineChannel
  private let guest: GuestClient
  private let panels: WindowPanels<UUID>
  private let processes = Processes()
  private let launchers = Mutex<[UUID: Launcher]>([:])
  private let service = Mutex<ConnectionService?>(nil)
  private let windowPort = Mutex<Bool?>(nil)

  /// Whether Android keeps each window's requests to its own display. Nil until
  /// it has said.
  var isolatesWindows: Bool? { windowPort.withLock { $0 } }
  /// Where launchers ask.
  var name: String? { service.withLock { $0?.name } }

  init(session: UUID, owner: LauncherOwner, channel: EngineChannel, control: EngineControl) throws {
    self.session = session
    self.owner = owner
    self.channel = channel
    guest = GuestClient(route: .passed(channel))
    panels = WindowPanels { [processes] lease in
      // Fails only if the engine is gone, and its connections with it.
      try? await channel.end(lease)
      guard let process = processes[lease.display] else { return }
      for lock in await DisplayLease.abandoned(session: session, pid: process) {
        try? await control.perform(.touch(display: lock.index, contacts: []))
        if (try? await control.perform(.displayOff(lock.index))) != nil { lock.markDisconnected() }
      }
    }
    let service = try ConnectionService { [weak self] request in
      guard let self else { return }
      // Reads whole files, so one launcher must not hold up the others.
      DispatchQueue.global(qos: .userInitiated).async { self.check(request) }
    }
    self.service.withLock { $0 = service }
  }

  /// Ends every link. The launchers see that and quit.
  func stop() {
    service.withLock { $0 = nil }
    let open = launchers.withLock { launchers in
      defer { launchers = [:] }
      return launchers.values.map(\.self)
    }
    for launcher in open { launcher.close() }
  }

  /// Its lock is free already, but its panel is not until the engine has let go.
  func exited(_ process: pid_t) {
    let gone = launchers.withLock { $0.values.filter { $0.process == process } }
    for launcher in gone { launcher.close() }
  }

  // MARK: Admission

  /// Dropping the request refuses it.
  private func check(_ request: ConnectionService.Request) {
    switch request.kind {
    case .link: admit(request)
    case .report: report(to: request)
    }
  }

  /// Only for this same program, which `--diagnostics` runs. A launcher has a
  /// signature of its own and doesn't pass.
  private func report(to request: ConnectionService.Request) {
    guard EngineTrust.isSameProgram(request.peer) else { return }
    Task {
      var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
      bundle.passedRoute = .passed(channel)
      bundle.isolatesWindows = isolatesWindows
      guard let data = try? JSONEncoder().encode(await bundle.engineReport()),
        let (own, other) = try? OwnedDescriptor.socketPair(), request.accept(other)
      else { return }
      // The reader may be slow, so not on Swift's own threads.
      DispatchQueue.global(qos: .utility).async {
        try? FileHandle(fileDescriptor: own.descriptor, closeOnDealloc: false).write(contentsOf: data)
        withExtendedLifetime(own) {}
      }
    }
  }

  private func admit(_ request: ConnectionService.Request) {
    let process = request.peer.process
    guard let bundle = NSRunningApplication(processIdentifier: process)?.bundleURL,
      let program = try? AppLauncher.program,
      let app = AppLauncher.app(
        ofProcess: request.peer, launcher: bundle, in: PlayerPaths.launchers, executable: program),
      app.owner == owner, let (own, other) = try? OwnedDescriptor.socketPair()
    else { return }
    let launcher = Launcher(process: process, app: app)
    let id = launcher.id
    launchers.withLock { $0[id] = launcher }
    launcher.opened(
      LauncherConnection(
        own, onRequest: { [weak self] in self?.receive($0, from: launcher, reply: $1) },
        onEnd: { [weak self] in self?.ended(launcher) }))
    // The host may have stopped meanwhile, and then nobody else would close this.
    let isOpen = service.withLock { $0 != nil }
    if !isOpen || !request.accept(other) { launcher.close() }
  }

  private func ended(_ launcher: Launcher) {
    launcher.endDrop()
    launchers.withLock { $0[launcher.id] = nil }
    Task { await panels.close(launcher.id) }
  }

  // MARK: Requests

  /// Called in the order of the requests, so a drop is handled here and not in a task.
  private func receive(
    _ request: LinkRequest, from launcher: Launcher, reply: LauncherConnection.Reply
  ) {
    switch request {
    case .importFile(let file): return launcher.add(file, to: guest, reply: reply)
    case .cancelDrop:
      launcher.endDrop()
      return reply(.done)
    default: break
    }
    let names: [String] = if case .deliver(text: nil) = request { launcher.endDrop() } else { [] }
    Task {
      do {
        try await answer(request, from: launcher, names: names, reply: reply)
      } catch let refusal as LinkRefusal {
        reply(.refused(refusal))
      } catch {
        reply(.refused(Self.refusal(for: error)))
      }
    }
  }

  private func answer(
    _ request: LinkRequest, from launcher: Launcher, names: [String],
    reply: LauncherConnection.Reply
  ) async throws {
    let app = launcher.app
    switch request {
    case .freePanels:
      let apps = try await guest.list().apps
      guard apps.contains(where: { $0.package == app.package && $0.activity == app.activity })
      else { throw LinkRefusal.notInstalled }
      reply(.panels(Set(try await guest.displays().map(\.port))))
    case .panel:
      let held = (1...15).filter {
        DisplayLease.owns(port: $0, session: session, pid: launcher.process)
      }
      guard held.count == 1 else { throw LinkRefusal.noPanel }
      guard let lease = await panels.fix(held[0], for: launcher.id) else { throw LinkRefusal.noPanel }
      processes[lease.display] = launcher.process
      reply(.done)
    case .control:
      try open(.control, as: .window(try await lease(of: launcher)), reply: reply)
    case .guest:
      let lease = try await lease(of: launcher)
      try open(.guest, as: try await keepsWindowsApart() ? .window(lease) : .manager, reply: reply)
    case .launch:
      let display = try await display(of: launcher)
      try await guest.launch(
        GuestApp(package: app.package, activity: app.activity, label: app.label), display: display)
      reply(.done)
    case .deliver(let text):
      guard text != nil || !names.isEmpty else { throw LinkRefusal.failed }
      let display = try await display(of: launcher)
      try await guest.offer(
        files: text == nil ? names : nil, text: text, package: app.package, display: display)
      reply(.done)
    case .importFile, .cancelDrop: break
    }
  }

  /// Checked again for every request, because the kernel frees the lock first.
  private func lease(of launcher: Launcher) async throws -> WindowLease {
    guard let lease = await panels.lease(of: launcher.id),
      DisplayLease.owns(port: lease.display, session: session, pid: launcher.process)
    else { throw LinkRefusal.noPanel }
    return lease
  }

  /// Android's own number for the panel, which can change at any time.
  private func display(of launcher: Launcher) async throws -> Int {
    let lease = try await lease(of: launcher)
    guard let display = GuestDisplayState.confirmed(
      on: lease.display, in: try await guest.displayStates())
    else { throw LinkRefusal.notReady }
    return display.id
  }

  private func open(
    _ kind: ConnectionKind, as role: ConnectionRole, reply: LauncherConnection.Reply
  ) throws {
    let waiting = PendingConnection(reply)
    waiting.set(
      try channel.open(kind, as: role) { result in
        switch result {
        case .success: waiting.accepted()
        case .failure(.connectionRefused(let code)): reply(.refused(code))
        case .failure: reply(.refused(.failed))
        }
      })
  }

  /// An older image has one port for everybody. That is no reason to refuse its
  /// windows, but Diagnostics says so.
  private func keepsWindowsApart() async throws -> Bool {
    if let known = isolatesWindows { return known }
    // An error is no answer. Never take it for an older image.
    guard let image = try? await guest.imageFeatures() else { throw LinkRefusal.notReady }
    let isolates = image.contains("window-port")
    windowPort.withLock { $0 = isolates }
    return isolates
  }

  fileprivate static func refusal(for error: any Error) -> LinkRefusal {
    switch error {
    case GuestError.locked: .locked
    case GuestError.unavailable, GuestError.transport: .notReady
    case GuestOfferError.unsupported: .cannotOpen
    default: .failed
    }
  }
}

/// The engine can accept a connection before `open` has returned it.
private final class PendingConnection: Sendable {
  private struct State {
    var descriptor: OwnedDescriptor?
    var isAccepted = false
  }
  private let state = Mutex(State())
  private let reply: LauncherConnection.Reply

  init(_ reply: LauncherConnection.Reply) { self.reply = reply }

  func set(_ descriptor: OwnedDescriptor) { update { $0.descriptor = descriptor } }
  func accepted() { update { $0.isAccepted = true } }

  private func update(_ change: (inout State) -> Void) {
    let ready = state.withLock { state -> OwnedDescriptor? in
      change(&state)
      return state.isAccepted ? state.descriptor : nil
    }
    if let ready { reply(.connection(ready)) }
  }
}
