import AppKit
import EngineClient
import Foundation
import PlayerCore

/// Follows the instance that starts next: what the engine says about it, and an
/// update that waits for its confirm. `UpdateFlow` decides. This class asks the
/// engine, shows the questions and does what the flow answers.
@MainActor
final class InstanceUpdates: ObservableObject {
  /// The instance as the engine last described it. Nil if the settings name none.
  @Published private(set) var snapshot: InstanceSnapshot? {
    didSet { recheckIfHeld() }
  }
  @Published private(set) var flow = UpdateFlow()
  /// The last thing the app did about an update.
  @Published private var lastNotice: UpdateFlow.Notice?
  var notice: String? { lastNotice.map(UpdateText.notice) }
  @Published private(set) var identity = IdentityNotice()
  /// Why the engine couldn't say anything about the instance.
  @Published private(set) var problem: String?
  /// The app reads the state or goes back. Android can't start meanwhile.
  @Published private(set) var busy = false
  /// How far Android got in this start, from the image's milestones.
  @Published private(set) var milestones: BootMilestones = []
  private var bootStarted: ContinuousClock.Instant?

  private unowned let session: RuntimeManager
  /// A later selection cannot redirect a read, and a new boot of the same
  /// instance cannot receive an old confirmation.
  private var boot: (plan: RuntimePlan, settings: RuntimeConfiguration)?
  private var connection: (guest: GuestClient, control: EngineControl)?
  @Published private var reading: Task<Void, Never>?
  // An update needs its exit event even if Quit interrupts the read.
  private var exitRead: (@MainActor () async -> Void)?
  private var refreshAfterQuit = false
  private var probeAfterQuit = false
  private var heldCheck: Task<Void, Never>?
  private var answering: Task<Void, Never>?
  private var confirming: Task<Void, Never>?

  init(session: RuntimeManager) {
    self.session = session
  }

  var inUse: Bool { boot == nil && snapshot?.id == target && snapshot?.inUse == true }

  var recovery: String? {
    guard session.phase == .stopped, !inUse else { return nil }
    if problem == nil, let snapshot, snapshot.id == target, let issue = InstanceRecovery(snapshot.state.kind) {
      return InstanceText.recovery(issue, leftover: snapshot.state.leftover)
    }
    return session.exitRecovery.map { InstanceText.recovery($0) }
  }

  var isWaiting: Bool { flow.waiting != nil }
  var previousTooOld: Bool { flow.waiting?.previousTooOld == true }

  var dataDisk: AndroidStorage.DataDisk {
    let activity: AndroidStorage.Activity
    if reading != nil || busy {
      activity = .checking
    } else if session.phase == .starting || session.phase == .waitingForAndroid {
      activity = .starting
    } else {
      activity = boot == nil && session.phase == .stopped ? .idle : .running
    }
    return AndroidStorage.disk(
      selected: session.settings.selection?.id, snapshot: problem == nil ? snapshot : nil,
      activity: activity)
  }

  private var target: UUID? {
    if let boot { return boot.plan.selection?.id }
    return session.settings.mode == .managed ? session.settings.selection?.id : nil
  }

  /// What the update waits for. Ask again as time passes, since a slow boot
  /// changes the answer.
  var stage: UpdateFlow.Stage? {
    flow.stage(sinceStart: bootStarted.map { ContinuousClock.now - $0 })
  }

  private nonisolated static func read(
    _ id: UUID, _ settings: RuntimeConfiguration, _ source: ImageSource?, running: RuntimePlan? = nil
  ) async -> Result<InstanceSnapshot?, any Error> {
    let task = Task.detached(executorPreference: OwnThreadExecutor.shared, priority: .userInitiated) {
      Result { try settings.instanceSnapshot(of: id, source: source, running: running) }
    }
    return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
  }

  @Published private(set) var supportsSound = false
  private var soundProbe: Task<Void, Never>?

  // A different engine can add or remove sound controls. Leave the instance
  // and its update notices alone when only the executable changes.
  func checkSoundSupport() {
    cancelProbe()
    probeAfterQuit = session.quitPending
    guard !probeAfterQuit else { return }
    supportsSound = false
    let settings = session.settings
    guard settings.mode == .managed, settings.selection != nil else { return }
    soundProbe = session.instanceTasks.start { [weak self] in
      let supported = try? await onOwnThread {
        try settings.instanceTools()?.features.contains(OutputLevel.feature)
      }
      guard let self, !Task.isCancelled else { return }
      self.soundProbe = nil
      self.supportsSound = supported == true
    }
  }

  private func cancelProbe() {
    soundProbe?.cancel()
    soundProbe = nil
  }

  func quitChanged() {
    if session.quitPending {
      refreshAfterQuit = reading != nil || heldCheck != nil
      probeAfterQuit = soundProbe != nil
      cancelRead()
      cancelProbe()
    } else {
      if probeAfterQuit { checkSoundSupport() }
      if refreshAfterQuit { refresh() }
    }
  }

  // Keep the disk size visible while waiting between checks. A new read,
  // selection or start cancels the delay along with any outstanding read.
  private func recheckIfHeld() {
    heldCheck?.cancel()
    heldCheck = nil
    guard inUse, !session.quitPending else { return }
    heldCheck = Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))
      guard !Task.isCancelled, let self, self.inUse else { return }
      self.refresh()
    }
  }

  private func cancelRead() {
    heldCheck?.cancel()
    heldCheck = nil
    guard let reading else { return }
    reading.cancel()
    self.reading = nil
    // An exit read holds the instance busy until it finishes or is superseded.
    if busy { busy = false }
  }

  /// Asks the engine about the instance. Call it when the app opens, when the
  /// settings name another instance, and after anything that can change the state.
  func refresh() {
    // An exit or a revert reads its own result before following a new selection.
    guard !busy else { return }
    refreshAfterQuit = session.quitPending
    guard !refreshAfterQuit else { return }
    cancelRead()
    if let exitRead {
      busy = true
      reading = session.instanceTasks.start(exitRead)
      return
    }
    let settings = boot?.settings ?? session.settings
    identity.follow(target)
    if snapshot?.id != target || !settings.isConfigured {
      snapshot = nil
      problem = nil
      lastNotice = nil
      flow = UpdateFlow()
    }
    guard let id = target, settings.isConfigured else { return }
    reading = session.instanceTasks.start {
      [weak self, source = session.imageSetup?.source, plan = boot?.plan] in
      let result = await Self.read(id, settings, source, running: plan)
      guard let self, !Task.isCancelled else { return }
      self.reading = nil
      guard self.target == id else { return }
      if self.session.settings.executable == settings.executable, case .success(let found) = result {
        self.cancelProbe()
        self.supportsSound = found?.engine.contains(OutputLevel.feature) == true
      }
      self.take(result)
    }
  }

  private func take(_ result: Result<InstanceSnapshot?, any Error>) {
    switch result {
    case .success(let found):
      problem = nil
      if let found { take(found) } else { snapshot = nil }
    case .failure(let error):
      // The start itself reports this with more to offer. Keep the last answer.
      problem = error.localizedDescription
      recheckIfHeld()
    }
  }

  private func take(_ found: InstanceSnapshot) {
    if snapshot?.id != found.id {
      flow = UpdateFlow()
      lastNotice = nil
    }
    if let id = found.record.returnNotice, id != snapshot?.record.returnNotice,
      found.state.kind == .confirmed
    {
      perform([.tell(.wentBack(automatic: true, word: nil))])
    }
    identity.read(found.record)
    problem = nil
    snapshot = found
    let before = flow.attempt
    perform(flow.handle(.read(found)))
    if flow.attempt != before { askGuest() }
  }

  func engineStarted(_ plan: RuntimePlan, token: UUID) {
    cancelRead()
    exitRead = nil
    boot = (plan, session.settings)
    milestones = []
    bootStarted = nil
    identity.engineStarted()
    lastNotice = lastNotice?.afterStart
    if let found = plan.snapshot {
      cancelProbe()
      supportsSound = found.engine.contains(OutputLevel.feature)
      take(found)
    }
    perform(flow.handle(.started(token)))
  }

  /// Nothing about this is urgent, so it waits on the Runtime page and opens no window.
  func identityReplaced() {
    guard let id = boot?.plan.selection?.id else { return }
    try? identity.replaced(in: id)
  }

  func dismissIdentityNotice() {
    do { try identity.dismiss() } catch { session.error = error.localizedDescription }
  }

  func milestone(_ milestone: BootMilestones) {
    if milestone == .start, !milestones.contains(.start) { bootStarted = .now }
    milestones.formUnion(milestone)
    perform(flow.handle(.milestone(milestone)))
  }

  /// The guest service answers. While an update waits, ask which Android it is
  /// until it says. Its answer is what confirms the update.
  func guestReady(_ guest: GuestClient, control: EngineControl) {
    connection = (guest, control)
    guard isWaiting else {
      // A first start has just made the instance. Learn its size and release.
      refresh()
      return
    }
    askGuest()
  }

  private func askGuest() {
    answering?.cancel()
    guard let guest = connection?.guest, let attempt = flow.attempt else { return }
    answering = Task { [weak self] in
      while !Task.isCancelled {
        if let info = try? await guest.imageInfo() {
          guard let self, !Task.isCancelled else { return }
          let actions = self.flow.handle(.answered(fingerprint: info.fingerprint, attempt: attempt))
          if self.flow.attempt == attempt, self.flow.waiting?.otherAnswer != nil {
            self.boot?.plan.log?.recordUpdateMismatch()
          }
          self.perform(actions)
          return
        }
        try? await Task.sleep(for: .seconds(2))
      }
    }
  }

  func engineStopped() {
    boot = nil
    answering?.cancel()
    answering = nil
    confirming?.cancel()
    confirming = nil
    connection = nil
    bootStarted = nil
    milestones = []
    cancelRead()
    exitRead = nil
    if !flow.needsExitState { flow = UpdateFlow() }
  }

  /// The engine ended. `usual` is what the app would say about that exit code
  /// without an update. It stays unsaid if the flow goes back, starts again or asks.
  func engineExited(_ refusal: EngineRefusal, stop: UpdateFlow.Stop?, androidRan: Bool, usual: String?) {
    let ended = boot
    engineStopped()
    guard let ended, let id = ended.plan.selection?.id else {
      if let usual { session.report(usual) }
      return
    }
    let settings = ended.settings
    exitRead = { [weak self, source = session.imageSetup?.source] in
      let result = await Self.read(id, settings, source)
      guard let self, !Task.isCancelled else { return }
      self.exitRead = nil
      self.reading = nil
      self.busy = false
      guard self.target == id else {
        self.refresh()
        return
      }
      // Only .exited may advance the pending update. A stale snapshot can
      // still identify the instance for Go Back, but cannot give its capacity.
      let state: InstanceState?
      switch result {
      case .success(let found):
        self.problem = nil
        self.snapshot = found
        state = found?.state
      case .failure(let error):
        self.problem = error.localizedDescription
        state = nil
      }
      let actions = self.flow.handle(
        .exited(refusal, stop: stop, androidRan: androidRan, state: state))
      let takesOver = actions.contains { action in
        switch action {
        case .start, .revert, .ask: true
        default: false
        }
      }
      if !takesOver, let usual { self.session.report(usual) }
      self.perform(actions)
    }
    refresh()
  }

  /// The person has read how the last update ended.
  func dismissNotice() {
    if let snapshot, let id = snapshot.record.returnNotice {
      do {
        try InstanceRecord.update(in: snapshot.folder) { $0.dismissReturnNotice(id) }
      } catch {
        session.error = error.localizedDescription
        return
      }
    }
    lastNotice = nil
  }

  /// The command that is on offer for as long as an update waits.
  func goBack() {
    guard let record = snapshot?.record, record.id == target, let current = flow.waiting?.current,
      !inUse, !session.selectingInstance, !session.quitPending, !previousTooOld, !flow.isGoingBack,
      !busy
    else { return }
    let id = record.id
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Go back to the previous Android version for \(record.displayName)?"
    alert.informativeText = UpdateText.goBackWarning
    alert.addActions(destructive: "Go Back")
    NSApp.activate()
    guard alert.runModal() == .alertFirstButtonReturn, !busy, !inUse, !session.quitPending,
      !session.selectingInstance, !previousTooOld, !flow.isGoingBack, target == id,
      snapshot?.id == id, flow.waiting?.current == current else { return }
    perform(flow.handle(.goBack))
  }

  private func perform(_ actions: [UpdateFlow.Action]) {
    for action in actions {
      switch action {
      case .start:
        if let id = snapshot?.id, target == id { session.start() }
      case .stop:
        if let id = snapshot?.id, boot?.plan.selection?.id == id { session.endForUpdate() }
      case .stopForReplacement:
        if let id = snapshot?.id, boot?.plan.selection?.id == id { session.endForReplacement() }
      case .revert(let automatic): revert(automatic: automatic)
      case .confirm(let attempt): confirm(attempt)
      case .confirmAgain(let attempt):
        Task { [weak self] in
          try? await Task.sleep(for: UpdateFlow.confirmRetry)
          guard let self, !Task.isCancelled, self.boot != nil else { return }
          self.perform(self.flow.handle(.retry(attempt)))
        }
      case .readState: refresh()
      case .ask(let question): ask(question)
      case .tell(.confirmNotSaved):
        // The current stage already explains the retry. A separate notice
        // would outlive the retry if the next reply went missing.
        lastNotice = nil
        session.onShowLibrary?()
      case .tell(let told):
        lastNotice = told
        switch told {
        case .confirmed, .startedAgain: break
        // The person has to read these, also with the library closed.
        default: session.onShowLibrary?()
        }
      }
    }
  }

  private func confirm(_ attempt: UpdateFlow.Attempt) {
    guard attempt == flow.attempt, let plan = boot?.plan, let process = plan.process,
      let manager = connection?.control
    else { return }
    confirming?.cancel()
    confirming = Task { [weak self, route = plan.route, log = plan.log] in
      guard !Task.isCancelled else { return }
      guard self?.flow.attempt == attempt, self?.session.hasControl == true else {
        // The release record or connection changed before the command was sent.
        if let self {
          self.confirming = nil
          self.perform(self.flow.handle(.confirm(.cannotConnect, attempt: attempt)))
        }
        return
      }
      let answer: ConfirmAnswer
      do {
        // A dropped reply must leave pause, resume and shutdown on a working connection.
        let control = try EngineControl(route: route)
        defer { control.close() }
        if case .passed = route {
          // Nobody but the engine that this process started has the channel.
        } else {
          guard let original = manager.peer, let peer = control.peer,
            peer.matches(original, process: process.processIdentifier), process.isRunning
          else { throw EngineError.untrustedPeer }
        }
        try await control.perform(.updateConfirm(current: attempt.current))
        answer = .confirmed
      } catch let error as EngineError {
        log?.recordConnectionFailure(error)
        answer = ConfirmAnswer(.failure(error), features: plan.snapshot?.engine ?? [])
      } catch {
        // Cancellation ends the wait. The engine's exit checks what it saved.
        return
      }
      guard let self, !Task.isCancelled else { return }
      self.confirming = nil
      self.perform(self.flow.handle(.confirm(answer, attempt: attempt)))
    }
  }

  private func revert(automatic: Bool) {
    guard let id = snapshot?.id, target == id, let current = flow.waiting?.current else { return }
    cancelRead()
    busy = true
    let settings = session.settings
    session.instanceTasks.start { [weak self] in
      let result = await Task.detached(executorPreference: OwnThreadExecutor.shared, priority: .userInitiated) {
        Result { try settings.goBack(id, automatic: automatic, current: current) }
      }.value
      guard let self else { return }
      self.busy = false
      guard self.target == id else {
        self.refresh()
        return
      }
      switch result {
      case .success(let (refusal, after)):
        self.problem = nil
        self.snapshot = after
        self.perform(self.flow.handle(.reverted(refusal, state: after.state)))
      case .failure(let error):
        let actions = self.flow.handle(.reverted(EngineRefusal(status: -1), state: nil))
        if let failure = error as? PlayerError {
          self.lastNotice = .revertFailed(failure.message)
          self.session.onShowLibrary?()
        } else {
          self.perform(actions)
        }
        self.refresh()
      }
    }
  }

  private func ask(_ question: UpdateFlow.Question) {
    guard let record = snapshot?.record, record.id == target, let current = flow.waiting?.current else { return }
    // A revert can finish after Quit has started. Leave the question for
    // later without opening a modal window that would hold up shutdown.
    guard !session.quitPending else {
      perform(flow.handle(.chose(.later)))
      return
    }
    let id = record.id
    let text = UpdateText.question(question, instance: record, previousTooOld: previousTooOld)
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = text.title
    alert.informativeText = text.detail
    let choices = alert.addUpdateActions(for: question, previousTooOld: previousTooOld)
    session.onShowLibrary?()
    NSApp.activate()
    let index = alert.runUpdateModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    guard !busy, !inUse, target == id, snapshot?.id == id, flow.waiting?.current == current,
      flow.question == question else { return }
    let choice = !session.quitPending && choices.indices.contains(index) ? choices[index] : .later
    perform(flow.handle(.chose(choice)))
  }
}
