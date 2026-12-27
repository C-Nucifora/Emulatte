import AppKit
import AppLaunchers
import EngineClient
import Foundation
import OSLog
import PlayerCore
import Synchronization

/// The manager's side of every launcher's private link, for one run of Android.
///
/// A launcher names nothing that this could take on trust. Its app comes from
/// the bundle that the kernel started, and its panel from the lock it holds.
/// `Docs/Design/Admission.md` has the reasons.
final class LauncherHost: Sendable {
  private final class Launcher: LauncherLink {
    private struct Work {
      var isOver = false
      var last = 0
      var running: [Int: Task<Void, Never>] = [:]
    }
    let id = UUID()
    let process: pid_t
    /// Tells it from a later process with the same number.
    private let started: UInt64?
    let app: LauncherApp
    let drop = DropFiles()
    private let connection = Mutex<LauncherConnection?>(nil)
    private let work = Mutex(Work())

    init(process: pid_t, app: LauncherApp) {
      self.process = process
      started = EnginePeer.startTime(of: process)
      self.app = app
    }

    var isOver: Bool { work.withLock { $0.isOver } }
    var hasExited: Bool { started == nil || EnginePeer.startTime(of: process) != started }

    func opened(_ connection: LauncherConnection) { self.connection.withLock { $0 = connection } }

    /// Everything that a launcher asks for runs here, so that nothing outlives it.
    @discardableResult
    func start(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
      work.withLock { work in
        guard !work.isOver else { return nil }
        work.last += 1
        let number = work.last
        let task = Task {
          await operation()
          self.work.withLock { $0.running[number] = nil }
        }
        work.running[number] = task
        return task
      }
    }

    func close() {
      let running = work.withLock { work in
        work.isOver = true
        defer { work.running = [:] }
        return Array(work.running.values)
      }
      for task in running { task.cancel() }
      drop.end()
      connection.withLock { $0 }?.close()
    }
  }

  /// The steps of the queue in which displays change.
  private final class Moves: Sendable {
    private let steps = Mutex(0)
    var count: Int { steps.withLock { $0 } }
    func add() { steps.withLock { $0 += 1 } }
  }

  private let session: UUID
  private let owner: LauncherOwner
  private let channel: EngineChannel
  private let guest: GuestClient
  /// For the manager itself. What `guest` asks counts towards the launchers.
  private let own: GuestClient
  private let watch: AnswerWatch
  private let panels: WindowPanels<UUID>
  /// Why somebody has no link. The words are fixed and name nobody. One for all sessions, so
  /// that a restart of Android doesn't start its count again.
  private static let faults = FaultLog { reason, leftOut in
    Logger(subsystem: PlayerPaths.identifier, category: "launchers")
      .notice(
        "Refused or ended a launcher's connection: \(reason.rawValue, privacy: .public). Left out before: \(leftOut)"
      )
  }
  private let launchers = LauncherLinks<Launcher>(onFault: { LauncherHost.faults.report($0) })
  private let service = Mutex<ConnectionService?>(nil)
  private let windowPort = Mutex<Bool?>(nil)

  /// Whether Android keeps each window's requests to its own display. Nil until
  /// it has said.
  var isolatesWindows: Bool? { windowPort.withLock { $0 } }
  /// Where launchers ask.
  var name: String? { service.withLock { $0?.name } }

  /// `onStall` hears, on any thread, which operation the engine leaves without an
  /// answer, and nil when it answers again.
  init(
    session: UUID, owner: LauncherOwner, channel: EngineChannel, control: EngineControl,
    onStall: @escaping @Sendable (AnswerWatch.Operation?) -> Void
  ) throws {
    self.session = session
    self.owner = owner
    self.channel = channel
    guest = GuestClient(route: .passed(LauncherErrands(channel)))
    let own = GuestClient(route: .passed(channel))
    self.own = own
    let watch = AnswerWatch(onChange: onStall)
    self.watch = watch
    channel.report(to: watch)
    control.report(to: watch)
    // In turn with the windows that open and close, which have their own.
    let moves = Moves()
    let changes = PanelChanges(guest: own, onMove: { moves.add() }) { try await control.finish($0) }
    panels = WindowPanels(isStalled: { watch.isStalled }, moves: { moves.count }) { lease in
      // No step has a limit. A command that was sent can still reach the engine
      // after we stop waiting, and would then hit the next window. Each ends when
      // the engine answers or goes.
      try? await channel.end(lease)
      // Always, whoever has the lock by now. The last window may still run, with a link
      // that has ended, or have died after the next one took its lock. That one can't
      // switch its panel on before this returns. A second "off" does no harm.
      try? await changes.unplug(lease.display)
    }
    let service = try ConnectionService(onRefusal: { Self.faults.report($0) }) { [weak self] request in
      guard let self else { return }
      let number = launchers.next()
      // Reads whole files, so one launcher must not hold up the others.
      DispatchQueue.global(qos: .userInitiated).async { self.check(request, number) }
    }
    self.service.withLock { $0 = service }
  }

  /// Ends every link. The launchers see that and quit.
  func stop() {
    service.withLock { $0 = nil }
    launchers.closeAll()
  }

  /// Its lock is free already, but its panel is not until the engine has let go.
  ///
  /// macOS can report this after another launcher has got the same number. That one
  /// keeps its link.
  func exited(_ process: pid_t) { launchers.close(process: process) { $0.hasExited } }

  // MARK: Admission

  private func check(_ request: ConnectionService.Request, _ number: Int) {
    switch request.kind {
    case .link: admit(request, number)
    case .report: report(to: request)
    }
  }

  /// Only for this same program, which `--diagnostics` runs in a development build. A
  /// launcher has a signature of its own and doesn't pass.
  private func report(to request: ConnectionService.Request) {
    guard
      CommandLineDiagnostics.managerAnswers(
        isDevelopmentBuild: SystemSignatures().isDevelopmentBuild),
      EngineTrust.isSameProgram(request.peer)
    else { return request.refuse(.notAnswered) }
    Task {
      var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
      bundle.passedRoute = .passed(channel)
      bundle.isolatesWindows = isolatesWindows
      guard let data = try? JSONEncoder().encode(await bundle.engineReport()),
        let (own, other) = try? OwnedDescriptor.socketPair()
      else { return request.refuse(.noSocket) }
      guard request.accept(other) else { return }
      // The reader may be slow or stuck, so not on Swift's own threads.
      DispatchQueue.global(qos: .utility).async {
        try? own.write(Array(data), within: LinkLimits.reportTransfer)
        own.close()
      }
    }
  }

  private func admit(_ request: ConnectionService.Request, _ number: Int) {
    let process = request.peer.process
    guard let bundle = AppLauncher.bundle(ofProcess: request.peer) else {
      return request.refuse(.noProgram)
    }
    guard let program = try? AppLauncher.program,
      let app = AppLauncher.app(
        ofProcess: request.peer, launcher: bundle, in: PlayerPaths.launchers, executable: program)
    else { return request.refuse(.notOurs) }
    guard app.owner == owner else { return request.refuse(.otherAndroid) }
    guard let (own, other) = try? OwnedDescriptor.socketPair() else {
      return request.refuse(.noSocket)
    }
    let launcher = Launcher(process: process, app: app)
    let id = launcher.id
    guard launchers.open(launcher, number: number) else { return request.refuse(.newerLink) }
    launcher.opened(
      LauncherConnection(
        own, onRequest: { [weak self] in self?.receive($0, from: launcher, reply: $1) },
        onEnd: { [weak self] in self?.ended(launcher, $0) }))
    Task {
      await panels.add(id)
      // The host may have stopped meanwhile, or the launcher may have a newer link.
      // Then nobody else would close this.
      let isOpen = service.withLock { $0 != nil }
      if launcher.isOver {
        // The end of its link has a line of its own, unless the launcher just left.
        request.refuse(nil)
      } else if !isOpen {
        request.refuse(.androidStopped)
      }
      if !request.accept(other) {
        launcher.close()
        await panels.close(id)
      }
    }
  }

  private func ended(_ launcher: Launcher, _ reason: EngineError) {
    launcher.close()
    launchers.ended(launcher, reason)
    Task { await panels.close(launcher.id) }
  }

  // MARK: Requests

  /// Called in the order of the requests, so what belongs to a drop is settled
  /// here and not in a task.
  private func receive(
    _ request: LinkRequest, from launcher: Launcher, reply: LauncherConnection.Reply
  ) {
    let drop = launcher.drop.current
    var names: [String] = []
    switch request {
    case .cancelDrop, .deliver(text: nil): names = launcher.drop.end()
    default: break
    }
    let task = launcher.start { [self, names] in
      do {
        try await answer(request, from: launcher, drop: drop, names: names, reply: reply)
      } catch let refusal as LinkRefusal {
        reply(.refused(refusal))
      } catch EngineError.connectionRefused(let code) {
        reply(.refused(code))
      } catch {
        reply(.refused(Self.refusal(for: error)))
      }
    }
    // The launcher has its answer then and waits no longer.
    if let task { reply.whenLate { task.cancel() } }
    if case .importFile = request, let task {
      launcher.drop.onEnd(of: drop) { task.cancel() }
    }
  }

  private func answer(
    _ request: LinkRequest, from launcher: Launcher, drop: Int, names: [String],
    reply: LauncherConnection.Reply
  ) async throws {
    let app = launcher.app
    switch request {
    case .freePanels:
      if watch.isStalled { throw LinkRefusal.engineStalled }
      let apps = try await guest.list().apps
      guard apps.contains(where: { $0.package == app.package && $0.activity == app.activity })
      else { throw LinkRefusal.notInstalled }
      // One whose last window hasn't settled looks free to Android.
      let used = Set(try await guest.displays().map(\.port))
      reply(.panels(used.union(await panels.unavailable)))
    case .panel:
      let held = (1...15).filter {
        DisplayLease.owns(port: $0, session: session, pid: launcher.process)
      }
      guard held.count == 1 else { throw LinkRefusal.noPanel }
      _ = try await panels.fix(held[0], for: launcher.id)
      reply(.done)
    case .control:
      reply(
        .connection(
          try await panels.run(for: launcher.id) { [self] lease in
            try checkLock(of: lease, launcher)
            return try await channel.accepted(.control, as: .window(lease)).value()
          }))
    case .guest:
      reply(
        .connection(
          try await panels.run(for: launcher.id) { [self] lease in
            try checkLock(of: lease, launcher)
            let known = try await keepsWindowsApart(asking: guest)
            guard let role = ConnectionRole.guest(of: lease, hasWindowPort: known) else {
              throw LinkRefusal.notReady
            }
            return try await channel.accepted(.guest, as: role).value()
          }))
    case .launch:
      try await act(for: launcher) { [guest] display in
        try await guest.launch(
          GuestApp(package: app.package, activity: app.activity, label: app.label), display: display)
      }
      reply(.done)
    case .deliver(let text):
      guard text != nil || !names.isEmpty else { throw LinkRefusal.failed }
      try await act(for: launcher) { [guest] display in
        try await guest.offer(
          files: text == nil ? names : nil, text: text, package: app.package, display: display)
      }
      reply(.done)
    case .importFile(let file):
      let name = try await panels.run(for: launcher.id) { [self] lease in
        try checkLock(of: lease, launcher)
        return try await GuestFiles(route: guest.route).send(file)
      }
      reply(launcher.drop.arrived(name, for: drop) ? .done : .refused(.failed))
    case .cancelDrop:
      guard await panels.lease(of: launcher.id) != nil else { throw LinkRefusal.noPanel }
      reply(.done)
    }
  }

  /// Checked again for every request, because the kernel frees the lock before
  /// the manager hears that a launcher has gone.
  private func checkLock(of lease: WindowLease, _ launcher: Launcher) throws {
    guard DisplayLease.owns(port: lease.display, session: session, pid: launcher.process)
    else { throw LinkRefusal.noPanel }
  }

  /// Acts on Android's own number for the panel, which can change at any time.
  /// `WindowPanels` makes sure that it is still this window's.
  private func act(
    for launcher: Launcher, _ action: @escaping @Sendable (Int) async throws -> Void
  ) async throws {
    try await panels.run(
      for: launcher.id,
      looking: { [self] lease -> Int in
        try checkLock(of: lease, launcher)
        let displays = try await guest.displayStates()
        guard let display = GuestDisplayState.confirmed(on: lease.display, in: displays)
        else { throw LinkRefusal.notReady }
        try checkLock(of: lease, launcher)
        return display.id
      }, then: action)
  }

  /// Asks Android once what its image can do, before the first launcher needs it.
  func learnImage() async { _ = try? await keepsWindowsApart(asking: own) }

  /// An older image has one port for everybody. That is no reason to refuse its
  /// windows, but Diagnostics says so.
  private func keepsWindowsApart(asking client: GuestClient) async throws -> Bool {
    if let known = isolatesWindows { return known }
    // An error is no answer. Never take it for an older image.
    guard let image = try? await client.answering(within: LinkLimits.imageAnswers).imageFeatures() else {
      throw LinkRefusal.notReady
    }
    let isolates = image.contains("window-port")
    windowPort.withLock { $0 = isolates }
    return isolates
  }

  fileprivate static func refusal(for error: any Error) -> LinkRefusal {
    switch error {
    case GuestError.locked: .locked
    case GuestError.unavailable, GuestError.transport, EngineError.noReply: .notReady
    case GuestOfferError.unsupported: .cannotOpen
    default: .failed
    }
  }
}
