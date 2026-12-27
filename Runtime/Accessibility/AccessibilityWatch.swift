import AppKit
import PlayerCore
import PlayerInput

/// One window, bound to an Android logical display id for this launch.
@MainActor
public final class AccessibilityWatch {
  public let display: Int
  private let stream: AccessibilityStream
  private let permission: AccessibilityGrant
  private var paused = false

  package init(
    guest: GuestClient, session: UUID?, display: Int, input: InputView,
    panel: @escaping @MainActor () -> GuestDisplayState?
  ) {
    self.display = display
    let permission = AccessibilityGrant(guest: guest, session: session)
    self.permission = permission
    let tree = AccessibilityTree(host: input) { [weak input] in
      guard let input, let window = input.window else {
        return DisplayGeometry(video: .zero, pixels: .zero)
      }
      // The picture's own size, which a covered window keeps. Its touch size is zero then.
      let video = window.convertToScreen(input.convert(input.pictureRect, to: nil))
      return DisplayGeometry(video: video, pixels: input.pictureSize, panel: panel())
    }
    tree.canAct = { [weak input, weak tree] asked in
      guard permission.current != nil, AccessibilityStream.needed,
        let input, let tree, input.guestAccessibility === tree,
        input.isInputEnabled, let window = input.window,
        window.attachedSheet == nil
      else { return false }
      if asked {
        if !NSApp.isActive { NSApp.activate() }
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
      }
      // DisplayWindow focuses the video when its window becomes key. Leave
      // an existing native responder in charge of its own keyboard.
      return input.isAccessibilityInputTarget
    }
    let mirror = DisplayMirror(
      tree: tree,
      perform: { request in
        guard !Task.isCancelled, AccessibilityStream.needed, let grant = permission.current,
          permission.allows(grant)
        else { throw GuestAccessibilityError.disabled }
        try await guest.accessibilityAction(
          grant: grant, display: display, node: request.element.id, action: request.action,
          text: request.text, selection: request.selection)
      },
      announce: { [weak input] text, high in
        guard AccessibilityStream.needed, let grant = permission.current, permission.allows(grant),
          let window = input?.window
        else { return }
        let priority: NSAccessibilityPriorityLevel = high ? .high : .low
        NSAccessibility.post(
          element: window, notification: .announcementRequested,
          userInfo: [.announcement: text, .priority: priority.rawValue])
      })
    mirror.willPressField = { [weak input, weak tree] in
      guard let input, let tree, input.guestAccessibility === tree else { return }
      input.willPressAccessibilityField()
    }
    mirror.setTyping = { [weak input, weak tree] field in
      guard let input, let tree, input.guestAccessibility === tree else { return }
      input.setAccessibilityTyping(
        display: display, password: field.map { $0.node?.password == true })
    }
    stream = AccessibilityStream(
      reset: { [weak input] in
        mirror.clear()
        if input?.guestAccessibility === tree { input?.guestAccessibility = nil }
      },
      run: { [weak input] in
        guard !Task.isCancelled, AccessibilityStream.needed, let grant = permission.current,
          permission.allows(grant)
        else { throw GuestAccessibilityError.disabled }
        try await guest.watchAccessibility(grant: grant, display: display) { [weak input] event in
          guard !Task.isCancelled, AccessibilityStream.needed, permission.allows(grant) else {
            return
          }
          if case .ready = event { input?.guestAccessibility = tree }
          mirror.receive(event)
        }
      })
    permission.changed = { [weak self] in
      guard let self else { return }
      // Even two consecutive grants need separate trees and action queues.
      self.stream.setPaused(true)
      self.setPaused(self.paused)
    }
    setPaused(false)
    stream.observeWorkspace()
  }

  public func sessionPublished(_ id: UUID) { permission.sessionPublished(id) }

  public func setPaused(_ paused: Bool) {
    self.paused = paused
    stream.setPaused(paused || permission.current == nil)
  }

  public func stop() { stream.stop() }
}

@MainActor
final class DisplayMirror {
  private let tree: AccessibilityTree
  private let perform: @MainActor (ElementAction) async throws -> Void
  private let announce: @MainActor (String, Bool) -> Void
  private var pendingAnnouncement: Task<Void, Never>?
  private var highPriority = false
  private var awaitingSnapshot = true
  private var actions: AsyncStream<ElementAction>.Continuation?
  private var sender: Task<Void, Never>?
  private struct FieldPress {
    let request: ElementAction
    let previousFocus: NSAccessibilityElement?
    var accepted = false
    var hadFocus = false
  }
  private var fieldPress: FieldPress?
  private var typingField: ElementState?
  var willPressField: () -> Void = {}
  var setTyping: (ElementState?) -> Void = { _ in }

  init(
    tree: AccessibilityTree,
    perform: @escaping @MainActor (ElementAction) async throws -> Void,
    announce: @escaping @MainActor (String, Bool) -> Void
  ) {
    self.tree = tree
    self.perform = perform
    self.announce = announce
    tree.send = { [weak self] in self?.enqueue($0) }
    tree.onInputFocusLost = { [weak self] in self?.inputFocusLost() }
  }

  deinit {
    pendingAnnouncement?.cancel()
    sender?.cancel()
  }

  func receive(_ event: GuestAccessibilityEvent) {
    guard !Task.isCancelled else { return }
    switch event {
    case .ready: break
    case .snapshot(let snapshot):
      awaitingSnapshot = false
      apply(snapshot)
    case .locked, .disconnected: clear()
    case .announce(let text, let high):
      guard !awaitingSnapshot, !text.isEmpty else { return }
      guard tree.canAct(false) else { return cancelAnnouncement() }
      pendingAnnouncement?.cancel()
      highPriority = highPriority || high
      pendingAnnouncement = Task { [weak self] in
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        guard let self, !Task.isCancelled else { return }
        let high = self.highPriority
        self.highPriority = false
        self.pendingAnnouncement = nil
        if self.tree.canAct(false) { self.announce(text, high) }
      }
    }
  }

  func clear() {
    awaitingSnapshot = true
    inputFocusLost()
    tree.clear()
  }

  private func cancelAnnouncement() {
    pendingAnnouncement?.cancel()
    pendingAnnouncement = nil
    highPriority = false
  }

  /// Keep the tree readable while covered, but never resume an old request
  /// or announcement when the window gets the keyboard back.
  private func inputFocusLost() {
    cancelAnnouncement()
    actions?.finish()
    actions = nil
    sender?.cancel()
    sender = nil
    cancelTyping()
  }

  private func cancelTyping() {
    fieldPress = nil
    if typingField != nil {
      typingField = nil
      setTyping(nil)
    }
  }

  // Editing a paragraph with a link can retire its number. The guest can identify
  // the same editor in the next snapshot. Keep only an existing typing session.
  // The old element and every action queued against it still expire.
  private func apply(_ snapshot: GuestAccessibilitySnapshot) {
    guard let field = typingField else {
      tree.apply(snapshot)
      updateTyping()
      return
    }
    let previous = field.node
    let sequence = tree.sequence
    let wasComplete = !tree.truncated
    let isNew = snapshot.focus.map { tree.element(id: $0) == nil } == true
    tree.apply(snapshot)
    // AppKit can move focus while the tree posts its notifications.
    guard typingField === field else { return }
    guard let previous, tree.canAct(false),
      let focus = tree.focusedElement as? AndroidElement, let node = focus.state.node,
      node.isEnabled, node.role == previous.role, (node.password == true) == (previous.password == true)
    else { return cancelTyping() }
    guard focus.state !== field else { return }
    guard isNew, field.tree == nil, let sequence, sequence < Int.max, snapshot.seq == sequence + 1,
      tree.sequence == snapshot.seq, wasComplete, !tree.truncated,
      previous.truncated != true, node.truncated != true,
      previous.focused == true, node.focused == true, node.password != true,
      node.previousField == previous.id
    else { return cancelTyping() }
    typingField = focus.state
  }

  /// Preserve edit order without making AppKit wait for a reply.
  private func enqueue(_ request: ElementAction) {
    if request.pressed {
      cancelTyping()
      if request.element.node?.role.isField == true {
        willPressField()
        fieldPress = FieldPress(request: request, previousFocus: tree.focusedElement)
        updateTyping()
      }
    } else if request.action == .named("focus"),
      request.element !== (typingField ?? fieldPress?.request.element)
    {
      cancelTyping()
    }
    if actions == nil {
      let (queue, continuation) = AsyncStream.makeStream(of: ElementAction.self)
      actions = continuation
      sender = Task { [weak self, perform] in
        for await request in queue {
          guard !Task.isCancelled else { return }
          // A newer snapshot may have cut the value while an earlier edit ran, and the person
          // may have moved on to another window.
          guard self?.tree.canAct(false) == true else {
            self?.inputFocusLost()
            return
          }
          guard request.canSend else {
            if self?.fieldPress?.request === request { self?.cancelTyping() }
            continue
          }
          do {
            try await perform(request)
            guard !Task.isCancelled, self?.fieldPress?.request === request else { continue }
            self?.fieldPress?.accepted = true
            self?.updateTyping()
          } catch GuestAccessibilityError.locked, GuestAccessibilityError.disabled {
            if !Task.isCancelled { self?.clear() }
            return
          } catch {
            if self?.fieldPress?.request === request { self?.cancelTyping() }
          }
        }
      }
    }
    actions?.yield(request)
  }

  // The reply and the focused snapshot can arrive in either order. Once
  // focus leaves the pressed field, a late answer cannot select it again.
  private func updateTyping() {
    guard let press = fieldPress else { return }
    guard press.request.hasSameTarget, tree.canAct(false) else { return cancelTyping() }
    let field = press.request.element
    guard tree.focusedElement === field.proxy else {
      if press.hadFocus
        || (tree.focusedElement != nil && tree.focusedElement !== press.previousFocus)
      {
        cancelTyping()
      }
      return
    }
    fieldPress?.hadFocus = true
    guard press.accepted else { return }
    fieldPress = nil
    typingField = field
    setTyping(field)
  }
}
