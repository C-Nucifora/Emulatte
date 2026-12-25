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

  public init(guest: GuestClient, display: Int, input: InputView) {
    self.display = display
    let permission = AccessibilityGrant(guest: guest)
    self.permission = permission
    let tree = AccessibilityTree(host: input) { [weak input] in
      guard let input, let window = input.window else {
        return DisplayGeometry(video: .zero, pixels: .zero)
      }
      // The picture's own size, which a covered window keeps. Its touch size is zero then.
      let video = window.convertToScreen(input.convert(input.pictureRect, to: nil))
      // The window has already turned. Use the displayed frame's dimensions,
      // since the panel mode from guest.displays() ignores rotation.
      return DisplayGeometry(video: video, pixels: input.pictureSize)
    }
    tree.canAct = { [weak input] asked in
      guard permission.current != nil, AccessibilityStream.needed,
        let input, input.isInputEnabled, let window = input.window,
        window.attachedSheet == nil
      else { return false }
      if asked && !window.isKeyWindow {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
      }
      return window.isKeyWindow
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
    mirror.setTyping = { [weak input] in input?.setAccessibilityTyping($0) }
    stream = AccessibilityStream(
      reset: { [weak input] in
        if input?.guestAccessibility === tree { input?.guestAccessibility = nil }
        mirror.clear()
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
  private var awaitingSnapshot = false
  private var actions: AsyncStream<ElementAction>.Continuation?
  private var sender: Task<Void, Never>?
  private var typingField: ElementState?
  private var typingEnabled = false
  var setTyping: (Bool) -> Void = { _ in }

  init(
    tree: AccessibilityTree,
    perform: @escaping @MainActor (ElementAction) async throws -> Void,
    announce: @escaping @MainActor (String, Bool) -> Void
  ) {
    self.tree = tree
    self.perform = perform
    self.announce = announce
    tree.send = { [weak self] in self?.enqueue($0) }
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
      tree.apply(snapshot)
      updateTyping()
    case .locked, .disconnected: clear()
    case .announce(let text, let high):
      guard !awaitingSnapshot, !text.isEmpty else { return }
      pendingAnnouncement?.cancel()
      highPriority = highPriority || high
      pendingAnnouncement = Task { [weak self] in
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        guard let self, !Task.isCancelled else { return }
        self.announce(text, self.highPriority)
        self.highPriority = false
        self.pendingAnnouncement = nil
      }
    }
  }

  func clear() {
    awaitingSnapshot = true
    pendingAnnouncement?.cancel()
    pendingAnnouncement = nil
    highPriority = false
    actions?.finish()
    actions = nil
    sender?.cancel()
    sender = nil
    typingField = nil
    typingEnabled = false
    setTyping(false)
    tree.clear()
  }

  /// Preserve edit order without making AppKit wait for a reply.
  private func enqueue(_ request: ElementAction) {
    if actions == nil {
      let (queue, continuation) = AsyncStream.makeStream(of: ElementAction.self)
      actions = continuation
      sender = Task { [weak self, perform] in
        for await request in queue {
          guard !Task.isCancelled else { return }
          // A newer snapshot may have cut the value while an earlier edit ran, and the person
          // may have moved on to another window.
          guard request.element.offers(request.action), self?.tree.canAct(false) == true
          else { continue }
          do {
            try await perform(request)
            guard !Task.isCancelled, request.element.tree != nil else { continue }
            self?.accepted(request)
          } catch GuestAccessibilityError.locked, GuestAccessibilityError.disabled {
            if !Task.isCancelled { self?.clear() }
            return
          } catch {
            // A refused or stale action changes nothing in the mirror.
          }
        }
      }
    }
    actions?.yield(request)
  }

  private func accepted(_ request: ElementAction) {
    // a11yFocus only asks Android to reveal the view. It can succeed without
    // moving input focus, even when the field already reports focus.
    guard request.element.node?.role.isField == true,
      request.action == .named("focus") || request.action == .named("click")
    else { return }
    if typingEnabled && tree.focusedElement !== request.element.proxy { setTyping(false) }
    typingField = request.element
    typingEnabled = false
    if tree.focusedElement === typingField?.proxy { updateTyping() }
  }

  // Either the snapshot or the action reply may arrive first.
  private func updateTyping() {
    guard let field = typingField else { return }
    let focused = tree.focusedElement === field.proxy && field.node?.role.isField == true
    if !focused && (typingEnabled || field.tree == nil) { typingField = nil }
    guard focused != typingEnabled else { return }
    typingEnabled = focused
    setTyping(focused)
  }
}
