import AppKit
import PlayerCore

@MainActor
final class InlineLinkTarget {
  weak var owner: ElementState?
  let span: GuestAccessibilityActions.Link

  init(owner: ElementState, span: GuestAccessibilityActions.Link) {
    self.owner = owner
    self.span = span
  }
}

/// A span has an action and a text range but no character geometry. Leave hit
/// testing on the Android view, which owns the only bounds the guest supplies.
final class InlineLink: NSAccessibilityElement, NSAccessibilityElementProtocol {
  let target: InlineLinkTarget
  // Android can reuse a span's action ID. Give each live rotor target its own identity.
  private let linkID = UUID()

  @MainActor
  init(owner: ElementState, span: GuestAccessibilityActions.Link) {
    target = InlineLinkTarget(owner: owner, span: span)
    super.init()
  }

  private func onMain<T>(
    _ fallback: T, _ read: @MainActor (ElementState, InlineLinkTarget) -> T
  ) -> T {
    guard Thread.isMainThread else { return fallback }
    let target = self.target
    return MainActor.assumeIsolated {
      target.owner.map { CallbackResult(value: read($0, target)) }
    }?.value ?? fallback
  }

  override func isAccessibilityElement() -> Bool { onMain(false) { _, _ in true } }
  override func accessibilityIdentifier() -> String { linkID.uuidString }
  override func accessibilityRole() -> NSAccessibility.Role? { isAccessibilityElement() ? .link : nil }
  override func accessibilityTitle() -> String? { onMain(nil) { _, link in link.span.text } }
  override func accessibilityParent() -> Any? { onMain(nil) { owner, _ in owner.proxy } }
  override func accessibilityWindow() -> Any? { onMain(nil) { owner, _ in owner.tree?.host?.window } }
  override func accessibilityTopLevelUIElement() -> Any? { accessibilityWindow() }
  override func accessibilityFrame() -> NSRect {
    onMain(.zero) { owner, _ in owner.proxy?.accessibilityFrame() ?? .zero }
  }

  override func isAccessibilityEnabled() -> Bool {
    onMain(false) { owner, link in owner.offers(link.span.action, link: link) }
  }

  override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
    if NSStringFromSelector(selector) == "accessibilityPerformPress" {
      return isAccessibilityEnabled()
    }
    return super.isAccessibilitySelectorAllowed(selector)
  }

  override func accessibilityPerformPress() -> Bool {
    onMain(false) { owner, link in
      owner.proxy?.perform(link.span.action, link: link) ?? false
    }
  }
}
