import Foundation

/// What the app does while an update waits for its confirm. It holds no files,
/// processes or windows. The app tells it what happened and does what it answers.
///
/// The engine keeps the old release untouched until confirmation. Only the
/// identified new release can authorize deleting that copy.
public struct UpdateFlow: Equatable, Sendable {
  /// How long Android may take from `milestone start` to `milestone boot` before
  /// the app suggests going back. A first boot took 30 seconds on an M3 Pro.
  public static let bootPatience = Duration.seconds(300)
  /// The wait before retrying a confirm that could not be sent or saved.
  public static let confirmRetry = Duration.seconds(5)

  private static let confirmPatience = Duration.seconds(60)

  /// An update that waits.
  public struct Waiting: Equatable, Sendable {
    fileprivate let disks: InstanceState.Disks
    fileprivate let previous: InstanceState.Disks?
    /// The number of the `disks-<n>` folder that holds the new release.
    public var current: Int { disks.number }
    public var attempts: Int
    /// Nil if the release cannot be identified from the engine's label.
    public fileprivate(set) var expected: String?
    public fileprivate(set) var previousTooOld = false
    fileprivate var supportsGuardedRevert = false
    public var milestones: BootMilestones = []
    /// What Android answered, if that was not the new release.
    public var otherAnswer: String?
    public var confirm = Confirm.notSent
  }

  /// A guest reply or a scheduled retry belongs to one boot of one release.
  public struct Attempt: Equatable, Sendable {
    fileprivate let boot: UUID
    fileprivate let disks: InstanceState.Disks
    fileprivate let expected: String
    public var current: Int { disks.number }
  }

  public enum Confirm: Equatable, Sendable {
    case notSent
    case cannotConnect
    case sent
    case waitingForStart(since: ContinuousClock.Instant)
    case cannotConfirm
    /// The request may have succeeded. Only a state read can resolve it this boot.
    case unanswered
    /// The engine could not write its manifest. The app keeps trying.
    case notSaved(reason: String, tries: Int)
    case refused(reason: String)
  }

  public enum Question: Equatable, Sendable {
    /// Verification failed, but the update may contain changes.
    case verification
    /// Android asked to erase its data, and the engine stopped it with exit 82.
    case erase
    /// The new release stopped by itself more than once.
    case failed(attempts: Int)
  }

  public enum Choice: Equatable, Sendable { case goBack, tryAgain, later }

  public enum Notice: Equatable, Sendable {
    case confirmed
    /// `word` is the engine's word for why the new release failed its check.
    case wentBack(automatic: Bool, word: String?)
    /// The new release failed its check, and the old one did too.
    case neitherRuns
    /// The engine exited with 78 but did not identify an image failure.
    case unknownFailure
    case cannotGoBack(EngineRefusal)
    /// The update had already been confirmed.
    case tooLate
    /// Exit 79, 81, or 78 with `no-key`. The app passed something wrong.
    case ownMistake(EngineRefusal)
    case startedAgain
    case connectionFailed(String)
    case confirmNotSaved(reason: String)
    case replaced
    case revertFailed(String)

    package var afterStart: Self? { self == .replaced ? nil : self }
  }

  public enum Action: Equatable, Sendable {
    /// Start the engine on the instance.
    case start
    /// End the engine to go back.
    case stop
    case stopForReplacement
    /// Run `update --revert`, read `state`, then send `reverted`. `automatic`
    /// says that the app decided it, because the new release failed its check.
    case revert(automatic: Bool)
    case confirm(Attempt)
    /// Send the confirm again after `confirmRetry`.
    case confirmAgain(Attempt)
    /// Read `state` and send `read`.
    case readState
    case ask(Question)
    case tell(Notice)
  }

  public enum Stop: Equatable, Sendable {
    case requested, quit, goBack, replaced
    case failure(String)
  }

  public enum Event: Equatable, Sendable {
    case read(InstanceSnapshot)
    /// The engine process runs.
    case started(UUID)
    case milestone(BootMilestones)
    /// The guest service answered `image.info`.
    case answered(fingerprint: String, attempt: Attempt)
    /// The delay ended. A retry may no longer belong to the running release.
    case retry(Attempt)
    case confirm(ConfirmAnswer, attempt: Attempt)
    /// A nil stop means the engine ended on its own.
    /// `state` is what the engine says afterwards.
    case exited(EngineRefusal, stop: Stop?, androidRan: Bool, state: InstanceState?)
    /// The person chose "Go Back to the Previous Version" and agreed to the loss.
    case goBack
    case chose(Choice)
    /// `update --revert` ended. Nil means it worked.
    case reverted(EngineRefusal?, state: InstanceState?)
  }

  private enum GoingBack: Equatable, Sendable {
    case automatic(word: String?)
    case byHand(restart: Bool)
  }

  public private(set) var waiting: Waiting?
  private var boot: UUID?
  // The disk record can disappear between sending a command and learning its result.
  private struct Confirmation: Equatable, Sendable {
    let request: Attempt
    var unanswered: Bool = false
  }
  private var confirmation: Confirmation?
  package var needsExitState: Bool { waiting != nil || confirmation != nil || replaced }
  private var retriedData = false
  private var replaced = false
  public var running: Bool { boot != nil }
  public var attempt: Attempt? {
    guard let boot, !replaced, !isGoingBack, let waiting, let expected = waiting.expected else { return nil }
    return Attempt(boot: boot, disks: waiting.disks, expected: expected)
  }
  public private(set) var question: Question?
  private var goingBack: GoingBack?
  /// `attempts` stays 0 for a start that fails before Android runs, so the app
  /// counts its own restart too.
  private var restarted = false

  public init() {}

  /// True from the moment the app decides to go back until `--revert` has ended.
  public var isGoingBack: Bool { goingBack != nil }

  public mutating func handle(_ event: Event, now: ContinuousClock.Instant = .now) -> [Action] {
    switch event {
    case .read(let snapshot):
      // A read started before Go Back can finish during the stop. Keep the
      // pending disks until the exit checks which release to restart.
      if running && (isGoingBack || replaced) { return [] }
      let recovered = savedConfirmation(snapshot.state)
      if snapshot.state.kind == .confirmed || (snapshot.state.kind == .pending
        && snapshot.state.current != confirmation?.request.disks)
      {
        confirmation = nil
      }
      follow(snapshot.state, expected: snapshot.pendingFingerprint)
      waiting?.previousTooOld = snapshot.confirmedBelowMinimum
      waiting?.supportsGuardedRevert = snapshot.engine.contains(EngineWord.guardedRevert)
      return recovered ? [.tell(.confirmed)] : []

    case .started(let token):
      boot = token
      confirmation = nil
      retriedData = false
      replaced = false
      question = nil
      waiting?.milestones = []
      waiting?.otherAnswer = nil
      waiting?.confirm = .notSent
      return []

    case .milestone(let milestone):
      if running { waiting?.milestones.formUnion(milestone) }
      return []

    case .answered(let fingerprint, let request):
      guard request == attempt, let update = waiting else { return [] }
      switch update.confirm {
      case .sent, .waitingForStart, .cannotConfirm, .notSaved, .unanswered, .cannotConnect, .refused: return []
      case .notSent: break
      }
      guard request.expected == fingerprint else {
        waiting?.otherAnswer = fingerprint
        return []
      }
      waiting?.otherAnswer = nil
      confirmation = Confirmation(request: request)
      waiting?.confirm = .sent
      return [.confirm(request)]

    case .retry(let request):
      guard request == attempt, confirmation == nil, let update = waiting else { return [] }
      switch update.confirm {
      case .waitingForStart, .notSaved, .cannotConnect:
        confirmation = Confirmation(request: request)
        return [.confirm(request)]
      default: return []
      }

    case .confirm(let answer, let request):
      guard let sent = confirmation, request == sent.request, request.boot == boot,
        !sent.unanswered, !isGoingBack, !replaced else { return [] }
      confirmation = nil
      switch answer {
      case .confirmed where request == attempt:
        waiting = nil
        restarted = false
        return [.tell(.confirmed), .readState]
      case .confirmed, .noReply:
        // The reply or the release record went missing. Only the manifest
        // can resolve this command until the next boot.
        confirmation = Confirmation(request: request, unanswered: true)
        if waiting?.disks == request.disks { waiting?.confirm = .unanswered }
        return [.readState]
      case .replaced:
        replaced = true
        return [.stopForReplacement]
      case _ where request != attempt:
        if waiting?.disks == request.disks { waiting?.confirm = .notSent }
        return []
      case .notSaved(let reason):
        var tries = 1
        if case .notSaved(_, let before) = waiting?.confirm { tries = before + 1 }
        waiting?.confirm = .notSaved(reason: reason, tries: tries)
        let again = Action.confirmAgain(request)
        return tries == 1 ? [.tell(.confirmNotSaved(reason: reason)), again] : [again]
      case .notStarted:
        if case .waitingForStart = waiting?.confirm { return [.confirmAgain(request)] }
        waiting?.confirm = .waitingForStart(since: now)
        return [.confirmAgain(request)]
      case .noDataMilestone:
        // The matching guest already answered. Give the engine one retry
        // to catch up. An image that never signals data keeps both copies.
        guard !retriedData else {
          waiting?.confirm = .cannotConfirm
          return []
        }
        retriedData = true
        waiting?.confirm = .waitingForStart(since: now)
        return [.confirmAgain(request)]
      case .cannotConnect:
        waiting?.confirm = .cannotConnect
        return [.confirmAgain(request)]
      case .otherDisks:
        waiting?.confirm = .notSent
        return [.readState]
      case .refused(let reason):
        waiting?.confirm = .refused(reason: reason)
        return []
      }

    case .exited(let refusal, let stop, let androidRan, let state):
      let recovered = savedConfirmation(state)
      confirmation = nil
      boot = nil
      if replaced || stop == .replaced {
        self = UpdateFlow()
        return [.tell(.replaced), .readState]
      }
      if case .byHand(restart: true) = goingBack, let state, state.kind == .confirmed,
        let update = waiting, state.current == update.disks
      {
        // The engine saved a confirmation while we were stopping it.
        self = UpdateFlow()
        return [.tell(.tooLate), .start]
      }
      if recovered {
        self = UpdateFlow()
        return [.tell(.confirmed)]
      }
      if let state, state.kind == .pending, state.current != waiting?.disks {
        // This exit belongs to the previous disks. Never retry or undo a later update.
        self = UpdateFlow()
        return [.readState]
      }
      if let state { follow(state, expected: waiting?.expected) }
      if InstanceRecovery(refusal) != nil {
        goingBack = nil
        return []
      }
      guard let update = waiting else {
        goingBack = nil
        return []
      }
      // Go Back can be chosen while a connection failure is already stopping Android.
      if case .byHand = goingBack { return [.revert(automatic: false)] }
      switch stop {
      case .requested, .quit, .goBack, .replaced: return []
      case .failure, nil: break
      }
      // A lost connection may be the first sign of an engine refusal.
      switch refusal.status {
      case 75 where !androidRan:
        // The renderer failed before Android could use the update.
        return []
      case 78 where refusal.word(of: "verified boot") != "no-key":
        guard let word = refusal.imageFailure else { return [.tell(.unknownFailure)] }
        guard !androidRan, !update.previousTooOld, update.supportsGuardedRevert,
          let state, state.kind == .pending, state.current == update.disks,
          state.started == false, state.attempts == 0
        else {
          question = .verification
          return [.ask(.verification)]
        }
        goingBack = .automatic(word: word)
        return [.revert(automatic: true)]
      case 78, 79, 81:
        return [.tell(.ownMistake(refusal))]
      case 82:
        question = .erase
        return [.ask(.erase)]
      default:
        // The engine can exit cleanly in response to our shutdown request.
        if case .failure(let message) = stop { return failedStart(update, message: message) }
        // Android powered itself off.
        if refusal.status == 0 { return [] }
        return failedStart(update)
      }

    case .goBack:
      guard !replaced, waiting?.previousTooOld == false, goingBack == nil else { return [] }
      question = nil
      goingBack = .byHand(restart: running)
      return running ? [.stop] : [.revert(automatic: false)]

    case .chose(let choice):
      guard question != nil, waiting != nil, !running else { return [] }
      question = nil
      switch choice {
      case .goBack:
        guard waiting?.previousTooOld == false else { return [] }
        goingBack = .byHand(restart: true)
        return [.revert(automatic: false)]
      case .tryAgain: return [.start]
      case .later: return []
      }

    case .reverted(let refusal, let state):
      let reason = goingBack
      goingBack = nil
      // The engine may have switched disks before it died during cleanup.
      let restored = state?.kind == .confirmed && state?.current != nil
        && state?.current == waiting?.previous
      let sameRelease = waiting != nil && state?.current == waiting?.disks
      if let state, state.kind == .pending, !sameRelease {
        self = UpdateFlow()
        return [.readState]
      }
      if let state { follow(state, expected: state.current == waiting?.disks ? waiting?.expected : nil) }
      guard let refusal, !restored else {
        waiting = nil
        restarted = false
        switch reason {
        case .automatic(let word): return [.tell(.wentBack(automatic: true, word: word)), .start]
        case .byHand(let restart):
          return [.tell(.wentBack(automatic: false, word: nil))] + (restart ? [.start] : [])
        case nil: return [.tell(.wentBack(automatic: false, word: nil))]
        }
      }
      if refusal.status == 80, refusal.word(of: "update") == "not-pending" {
        waiting = nil
        if case .byHand(restart: true) = reason, sameRelease, state?.kind == .confirmed {
          return [.tell(.tooLate), .start]
        }
        return [.tell(.tooLate)]
      }
      if case .automatic = reason, refusal.status == 80,
        refusal.word(of: "update") == "not-unused", waiting != nil
      {
        question = .verification
        return [.ask(.verification)]
      }
      if refusal.imageFailure == "rollback" {
        waiting?.previousTooOld = true
      }
      if refusal.imageFailure != nil, case .automatic = reason {
        return [.tell(.neitherRuns)]
      }
      return [.tell(.cannotGoBack(refusal))]
    }
  }

  private func savedConfirmation(_ state: InstanceState?) -> Bool {
    guard let request = confirmation?.request, request.boot == boot else { return false }
    return state?.kind == .confirmed && state?.current == request.disks
  }

  private mutating func failedStart(_ update: Waiting, message: String? = nil) -> [Action] {
    let failure = message.map { Action.tell(.connectionFailed($0)) }
    if update.attempts <= 1, !restarted {
      restarted = true
      return [failure ?? .tell(.startedAgain), .start]
    }
    let question = Question.failed(attempts: max(update.attempts, 2))
    self.question = question
    return [failure, .ask(question)].compactMap { $0 }
  }

  private mutating func follow(_ state: InstanceState, expected: String?) {
    guard state.kind == .pending, let current = state.current else {
      waiting = nil
      question = nil
      restarted = false
      return
    }
    if waiting?.disks == current {
      waiting?.attempts = state.attempts
      if waiting?.expected != expected {
        waiting?.expected = expected
        waiting?.otherAnswer = nil
        waiting?.confirm = .notSent
      }
    } else {
      waiting = Waiting(disks: current, previous: state.previous, attempts: state.attempts, expected: expected)
      question = nil
      restarted = false
    }
    if let confirmation, confirmation.request.boot == boot, confirmation.request.disks == current,
      waiting?.confirm == .notSent
    {
      waiting?.confirm = confirmation.unanswered ? .unanswered : .sent
    }
  }
}

extension UpdateFlow {
  /// What the update waits for right now.
  public enum Stage: Equatable, Sendable {
    /// No reliable fingerprint for the pending disks.
    case unidentified
    /// Android is not running.
    case stopped
    /// Android runs, and the image has said nothing about how far it is.
    case starting
    /// Android has started and has not finished booting.
    case booting
    /// The same, for longer than `bootPatience`.
    case slow
    /// Android has finished booting and waits for its owner.
    case locked
    /// Android is unlocked. Its service has yet to answer.
    case unlocked
    /// The service answered with another fingerprint than the new release's.
    case otherRelease(String)
    case confirming
    case stillConfirming
    case cannotConfirm
    case unanswered
    case notSaved(reason: String)
    case goingBack
  }

  /// `sinceStart` is the time since `milestone start`, if it came.
  public func stage(sinceStart: Duration?, now: ContinuousClock.Instant = .now) -> Stage? {
    guard let update = waiting else { return nil }
    if isGoingBack { return .goingBack }
    if update.expected == nil { return .unidentified }
    guard running else { return .stopped }
    switch update.confirm {
    case .sent: return .confirming
    case .waitingForStart(let since):
      return now - since >= Self.confirmPatience ? .stillConfirming : .confirming
    case .cannotConfirm: return .cannotConfirm
    case .unanswered, .cannotConnect, .refused: return .unanswered
    case .notSaved(let reason, _): return .notSaved(reason: reason)
    case .notSent: break
    }
    if let other = update.otherAnswer { return .otherRelease(other) }
    let seen = update.milestones
    if seen.contains(.unlock), seen.contains(.boot) { return .unlocked }
    if seen.contains(.boot) { return .locked }
    guard seen.contains(.start) else { return .starting }
    if let sinceStart, sinceStart > Self.bootPatience { return .slow }
    return .booting
  }
}

/// The words a person reads about an update. They say what happened and what
/// the person can do.
public enum UpdateText {
  public static let goBackCommand = "Go Back to the Previous Android Version…"

  public static let previousTooOld =
    "The previous Android version is too old for this copy of Emulatte. Both versions are still on disk. Try starting the update again, or restore the whole instance from a backup with a supported Android version."

  public static func beforeUpdate(confirmedBelowMinimum: Bool) -> String {
    if confirmedBelowMinimum {
      return "The update keeps your apps and data. Your current Android version is too old for this copy of Emulatte, so you can't go back to it. Back up the whole instance before updating."
    }
    return "The update keeps your apps and data. Emulatte keeps the previous version until it confirms the new one. You can go back if the previous version passes its checks."
  }

  /// Shown before going back, and beside the command.
  public static let goBackWarning =
    "If the previous version passes its checks, Emulatte restores it. You lose everything you did in Android since the update, including new apps, messages, photos and settings. Going back turns off accessibility sharing for this instance. After Android starts, you can allow it again under \(RuntimeLabels.accessibility) in \(RuntimeLabels.page)."

  public static func stage(_ stage: UpdateFlow.Stage) -> String {
    switch stage {
    case .unidentified:
      "Emulatte can't identify this update and has kept both versions. Stop Android and check for updates in \(RuntimeLabels.page) if that option is available. If Emulatte still can’t identify the update, restore the whole instance from a backup."
    case .stopped:
      "The update is installed. Start Android to finish it."
    case .starting:
      "The new version is starting. The update finishes once Android is unlocked and answers Emulatte."
    case .booting: "The new version is starting."
    case .slow:
      "The new version has not finished starting after \(UpdateFlow.bootPatience.components.seconds / 60) minutes. You can keep waiting."
    case .locked: "Unlock Android in the Android System window to finish the update."
    case .unlocked: "Android is unlocked. The update finishes when its apps are ready."
    case .otherRelease:
      "Android reported a different version than the update expected. Emulatte has kept both versions. Restart Android. \(RuntimeLabels.report)"
    case .confirming: "Finishing the update."
    case .stillConfirming: InstanceText.stillConfirming
    case .cannotConfirm: InstanceText.missingData
    case .unanswered:
      "Emulatte couldn't tell whether Android finished updating. If this message stays, stop Android and start it again."
    case .notSaved:
      "The Mac couldn't save that the update worked. Emulatte keeps trying. Free up space on the volume that holds this Android."
    case .goingBack: "Going back to the previous version."
    }
  }

  public static func question(
    _ question: UpdateFlow.Question, instance: InstanceRecord, previousTooOld: Bool = false
  ) -> (title: String, detail: String) {
    switch question {
    case .verification:
      (
        "\(instance.displayName)\nThe new Android version failed verification",
        previousTooOld ? self.previousTooOld
          : "Emulatte kept both versions. The update may contain changes. \(goBackWarning)"
      )
    case .erase:
      (
        "\(instance.displayName)\nAndroid asked to erase its data after the update",
        previousTooOld
          ? "Emulatte stopped Android before anything was erased. The previous version is too old for this copy of Emulatte. Restore the whole instance from a backup with a supported Android version."
          : "Emulatte stopped Android before anything was erased. \(goBackWarning)"
      )
    case .failed(let attempts):
      (
        "\(instance.displayName)\nThe new Android version stopped \(attempts) times",
        previousTooOld ? self.previousTooOld
          : "It may not work on this Mac. Try starting the new version again, or try going back to the previous version. Going back loses what you did in Android since the update."
      )
    }
  }

  public static func notice(_ notice: UpdateFlow.Notice) -> String {
    switch notice {
    case .replaced:
      return InstanceText.stoppedForReplacement
    case .confirmed: return "Android is up to date. You can no longer go back."
    case .wentBack(true, let word):
      return "The new Android version failed its check, so Emulatte went back to the previous version. Your apps and data are as they were before the update. Wait for a newer release.\(engineWord(word))"
    case .wentBack(false, _):
      return "Emulatte went back to the previous Android version. Your apps and data are as they were before the update."
    case .neitherRuns:
      return "Neither Android version passed verification. Nothing was erased. Keep both versions and restore the whole instance from a backup with a supported Android version."
    case .unknownFailure:
      return "Emulatte couldn’t verify the Android update. It kept both versions. \(RuntimeLabels.retryStart)"
    case .cannotGoBack(let refusal):
      if let issue = InstanceRecovery(refusal) { return InstanceText.recovery(issue) }
      if refusal.imageFailure == "rollback" { return previousTooOld }
      return "Emulatte couldn't go back to the previous version. \(explain(revert: refusal)) The update is still waiting, and nothing was erased."
    case .tooLate:
      return "The update had already finished. You can no longer go back. Android stays on the new version."
    case .ownMistake(let refusal):
      let advice = BootFailure.message(refusal, wasRunning: false)
        ?? InstanceText.refusedStart(refusal) ?? RuntimeLabels.retryStart
      return "The update is still waiting. \(advice)"
    case .connectionFailed(let message), .revertFailed(let message): return message
    case .startedAgain:
      return "The new Android version stopped by itself. Emulatte is starting it once more."
    case .confirmNotSaved(let reason):
      return stage(.notSaved(reason: reason))
    }
  }

  /// An interrupted update may have switched disks before the command stopped.
  public static func explain(update refusal: EngineRefusal, after: InstanceSnapshot? = nil) -> String {
    if let issue = InstanceRecovery(refusal) { return InstanceText.recovery(issue) }
    if let after, after.state.kind == .pending {
      if after.inUse { return UpdateDecision.Refusal.inUse.explanation }
      return stage(after.pendingFingerprint == nil ? .unidentified : .stopped)
    }
    switch (refusal.status, refusal.word) {
    case (78, "no-key"):
      return RuntimeLabels.cannotVerify
    case (78, let word):
      return "The Android update failed verification. Nothing changed. Wait for a newer release.\(engineWord(word))"
    case (79, _):
      return "Emulatte couldn’t verify this Android instance’s startup settings. Nothing changed. Try updating with the copy of Emulatte that created it."
    case (80, "no-clone"):
      return UpdateDecision.Refusal.noClone.explanation
    case (80, "no-space"):
      return "There isn't enough free space to update Android. The update keeps your old Android until the new one has started, so it needs room for both.\(space(refusal.reason)) Free up space on the volume that holds this Android and try again."
    case (80, "pending"):
      return UpdateDecision.Refusal.pending.explanation
    case (80, "older"):
      return UpdateDecision.Refusal.older.explanation
    case (80, "developer"):
      return UpdateDecision.Refusal.developer.explanation
    case (80, "io"):
      return "The Mac couldn't read or write a file during the update. Check free space and make sure the instance folder belongs to this Mac account and is private to it. Then try again."
    case (81, "busy"):
      return "Android or another update is using this instance. Stop Android, wait a moment and try again."
    case (81, "none"):
      return "This instance has no Android yet, so there is nothing to update. Start Android once first."
    case (81, _):
      return UpdateDecision.Refusal.unusable.explanation
    case (80, "not-pending"):
      return "No Android update is waiting, so there is nothing to finish or undo. Check for updates again."
    default:
      let status = refusal.status < 0 ? "" : " (status \(refusal.status))"
      let next = after?.state.kind == .confirmed
        ? "Check for updates again in \(RuntimeLabels.page)."
        : "If an update is waiting in \(RuntimeLabels.page), start Android to finish it. Otherwise, check for updates again."
      return "The Android update stopped\(status). \(next) \(RuntimeLabels.report)"
    }
  }

  /// The two numbers that the engine puts in its reason for `no-space`: the bytes
  /// it needs and the bytes that are free. The reason itself is never shown,
  /// because it can name a folder.
  static func space(_ reason: String?) -> String {
    let numbers = (reason ?? "").split(whereSeparator: \.isWhitespace)
      .filter { !$0.contains("/") }.flatMap { $0.split(whereSeparator: { !$0.isNumber }) }.suffix(2)
    guard numbers.count == 2, let needed = numbers.first.flatMap({ Int64($0) }),
      let free = numbers.last.flatMap({ Int64($0) }), needed > free else { return "" }
    return " It needs \(InstanceStorage.formatted(needed)), and \(InstanceStorage.formatted(free)) is free."
  }

  /// The engine's word for a failed check, for a report to the developers.
  private static func engineWord(_ word: String?) -> String {
    guard let word, word == "no-key" || EngineRefusal.imageErrors.contains(word) else { return "" }
    return " Verification error “\(word)”."
  }

  static func explain(revert refusal: EngineRefusal) -> String {
    switch (refusal.status, refusal.word) {
    case (..<0, _): "Emulatte stopped while restoring Android. \(RuntimeLabels.restartMac)"
    case (78, "no-key"): RuntimeLabels.cannotVerify
    case (78, _): "The previous version failed verification. Restore the whole instance from a backup."
    case (79, _): "Emulatte couldn’t verify this Android instance’s startup settings. Use the copy of Emulatte that created it."
    case (81, "busy"): "Android is still running or stopping. Stop Android and try again."
    case (80, "io"):
      "The Mac couldn't read or write a file. Check free space and make sure the instance folder belongs to this Mac account and is private to it."
    default: "Emulatte stopped restoring Android (status \(refusal.status)). \(RuntimeLabels.restartMac)"
    }
  }
}
