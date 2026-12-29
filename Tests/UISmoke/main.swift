import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import CryptoKit

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(1)
}

func press(_ element: AXUIElement) -> AXError {
  let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
  if result != .success {
    FileHandle.standardError.write(Data("AXPress returned \(result.rawValue)\n".utf8))
  }
  return result
}

// Only a read can return EX_TEMPFAIL. Never replay an action on an AX error.
func isObservation() -> Bool {
  let args = CommandLine.arguments
  switch args[1] {
  case "state", "inspect", "window-ids", "app-grid", "buttons", "texts", "enabled-button", "bar", "status",
    "instance-state", "toggle-state", "sheets", "row-state", "button-state", "button-selection",
    "name-value", "alert-ready", "full-screen-state", "window-texts", "focused-window",
    "library-visible", "macro-fields", "macro-speed-state": return true
  case "android-snapshot": return true
  case "instance": return args.count == 3
  case "hid":
    return ["focused", "focus-info", "button-point", "text-point", "selected-app",
            "label-ready", "label-value", "label-text", "label-range"].contains(args[2])
  default: return false
  }
}

// The driver handles one command at a time. Defer errors only while searching
// siblings. A read of the matched control itself must still succeed.
var scanErrors: [String]?

func unavailable(_ errors: [String] = []) -> Never {
  for error in errors + (scanErrors ?? []) { print(error) }
  exit(75)
}

func scan<T>(_ read: () -> T) -> (T, [String]) {
  precondition(scanErrors == nil)
  scanErrors = []
  defer { scanErrors = nil }
  let result = read()
  return (result, scanErrors ?? [])
}

func locate(_ lookup: () -> AXUIElement?) -> AXUIElement? {
  if scanErrors != nil || !isObservation() { return lookup() }
  let (match, errors) = scan(lookup)
  if match == nil && !errors.isEmpty {
    unavailable(errors)
  }
  return match
}

// Missing entries can never prove absence. Exit 75 even with a partial list.
// The caller can still use a positive match in the returned entries.
func printList<T: Encodable>(_ read: () -> [T]) throws {
  let (items, errors) = scan(read)
  let json = String(decoding: try JSONEncoder().encode(items), as: UTF8.self)
  if !errors.isEmpty {
    unavailable(errors + ["Partial \(json)"])
  }
  print(json)
}

func describeElement(_ element: AXUIElement) -> String {
  // Bypass attribute() so an error reading the role or title can't recurse.
  func string(_ key: String) -> String {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success,
      let text = value as? String else { return "<unavailable>" }
    return String(reflecting: text)
  }
  return "role=\(string(kAXRoleAttribute)) title=\(string(kAXTitleAttribute))"
    + " description=\(string(kAXDescriptionAttribute))"
}

func attribute(
  _ element: AXUIElement, _ key: String, required: Bool = false, parameter: CFTypeRef? = nil
) -> CFTypeRef? {
  var result: CFTypeRef?
  let status: AXError
  if let parameter {
    status = AXUIElementCopyParameterizedAttributeValue(element, key as CFString, parameter, &result)
    // AppKit reports no value when AndroidElement denies range geometry.
    if !required && key == kAXBoundsForRangeParameterizedAttribute && status == .noValue { return nil }
    if !required && status == .parameterizedAttributeUnsupported { return nil }
    guard status != .success || result != nil else { unavailable(["Empty reply for \(key)"]) }
  } else {
    status = AXUIElementCopyAttributeValue(element, key as CFString, &result)
  }
  if isObservation() || scanErrors != nil {
    switch status {
    case .success: break
    case .attributeUnsupported, .noValue:
      // Optional labels and the children of leaves can be absent.
      if parameter == nil && !required && key != kAXRoleAttribute && key != kAXWindowsAttribute { return nil }
      fallthrough
    default:
      let error = "Unavailable \(key), AX error \(status.rawValue) \(describeElement(element))"
      if scanErrors != nil && !required && key != kAXWindowsAttribute {
        scanErrors?.append(error)
        return nil
      }
      unavailable([error])
    }
  }
  return status == .success ? result : nil
}

func appWindows(_ pid: pid_t) -> [AXUIElement] {
  if let windows = attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] {
    return windows
  }
  if isObservation() { unavailable() }
  return []
}

func title(_ window: AXUIElement) -> String {
  attribute(window, kAXTitleAttribute) as? String ?? ""
}

func appWindow(_ pid: pid_t, title wanted: String? = nil) -> AXUIElement {
  let windows = appWindows(pid).filter { wanted == nil || title($0) == wanted }
  guard windows.count == 1 else {
    if isObservation() { unavailable() }
    fail("Expected one accessible window for \(pid)")
  }
  return windows[0]
}

func children(_ element: AXUIElement) -> [AXUIElement] {
  attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func frame(_ element: AXUIElement) -> CGRect? {
  var point = CGPoint.zero
  var size = CGSize.zero
  guard let origin = attribute(element, kAXPositionAttribute),
    let bounds = attribute(element, kAXSizeAttribute),
    AXValueGetValue(origin as! AXValue, .cgPoint, &point),
    AXValueGetValue(bounds as! AXValue, .cgSize, &size),
    size.width > 0, size.height > 0
  else { return nil }
  return CGRect(origin: point, size: size)
}

// SwiftUI can put a button's label in AXDescription instead of AXTitle.
func buttonLabels(_ element: AXUIElement) -> [String]? {
  guard attribute(element, kAXRoleAttribute) as? String == kAXButtonRole else { return nil }
  return buttonText(element)
}

func buttonText(_ element: AXUIElement) -> [String] {
  return [title(element), attribute(element, kAXDescriptionAttribute) as? String ?? ""]
    .filter { !$0.isEmpty }
}

func find(_ elements: [AXUIElement], matching test: (AXUIElement) -> Bool) -> AXUIElement? {
  locate {
    for element in elements {
      if test(element) { return element }
      if let match = find(children(element), matching: test) { return match }
    }
    return nil
  }
}

// AppKit names the search field's buttons differently across releases.
func isSearchField(_ element: AXUIElement, role: String?) -> Bool {
  role == "AXSearchField" || (role == kAXTextFieldRole
    && attribute(element, kAXSubroleAttribute) as? String == "AXSearchField")
}

func buttonTarget(_ pid: pid_t, title: String, direct: Bool, message: String?) -> AXUIElement? {
  func enabled(_ element: AXUIElement) -> Bool {
    buttonLabels(element)?.contains(title) == true
      && attribute(element, kAXEnabledAttribute) as? Bool == true
  }

  for window in appWindows(pid) {
    // A confirmation must belong to the window with the question.
    if let message, find([window], matching: {
      attribute($0, kAXRoleAttribute) as? String == kAXStaticTextRole
        && attribute($0, kAXValueAttribute) as? String == message
    }) == nil { continue }
    if direct {
      if let button = children(window).first(where: enabled) { return button }
    } else if let button = find([window], matching: enabled) {
      return button
    }
  }
  return nil
}

func waitForButton(_ command: String, pid: pid_t, title: String, message: String?) -> AXUIElement {
  let deadline = Date(timeIntervalSinceNow: 10)
  repeat {
    if let button = buttonTarget(pid, title: title, direct: command == "press", message: message) {
      return button
    }
    Thread.sleep(forTimeInterval: 0.1)
  } while Date() < deadline
  let found = appWindows(pid).flatMap { buttonNames($0) }
  fail("No enabled button \(title) for \(command) in pid \(pid): \(found)")
}

// AppKit can handle a press before returning an error. Never dispatch it in a lookup loop.
func pressButton(_ command: String, pid: pid_t, title: String, message: String?) {
  let button = waitForButton(command, pid: pid, title: title, message: message)
  if command == "open-dialog" { AXUIElementSetMessagingTimeout(button, 0.5) }
  pressOnce(button, command: command, pid: pid, title: title)
}

func pressOnce(_ button: AXUIElement, command: String, pid: pid_t, title: String) {
  let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
  let detail = "AXPress \(command) pid \(pid) \(String(reflecting: title)) returned \(result.rawValue)"
  FileHandle.standardError.write(Data((detail + "\n").utf8))
  switch result {
  case .success: return
  case .invalidUIElement where command == "click" && title == "Stop Sharing Android Text and Controls":
    // SwiftUI removes this button on withdrawal. The walk must see the
    // saved decision change for the same instance before it can continue.
    fallthrough
  case .cannotComplete, .attributeUnsupported:
    // AppKit can report an error after acting. Never press again.
    print(detail)
    exit(2)
  default: exit(1)
  }
}

func buttonNames(_ element: AXUIElement, skipSearch: Bool = false) -> [String] {
  let role = attribute(element, kAXRoleAttribute) as? String
  if skipSearch && isSearchField(element, role: role) { return [] }
  if role == kAXButtonRole { return buttonText(element) }
  return children(element).flatMap { buttonNames($0, skipSearch: skipSearch) }
}

/// AppKit can dismiss the alert before replying to AXPress. Only a fresh
/// reading of the windows can confirm that the press reached the right alert.
func dismissAlert(_ pid: pid_t, message: String, dismiss: String) {
  let app = AXUIElementCreateApplication(pid)
  let deadline = Date(timeIntervalSinceNow: 10)
  var pressed = false
  repeat {
    var complete = true
    func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
      var value: CFTypeRef?
      let result = AXUIElementCopyAttributeValue(element, key as CFString, &value)
      // A leaf can have no children or label. A failed read can't prove dismissal.
      if result != .success && result != .attributeUnsupported && result != .noValue {
        complete = false
      }
      return value
    }

    let windows = read(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    var hasContent = false
    var hasMessage = false
    var hasDismiss = false
    var button: AXUIElement?
    for window in windows {
      var found = false
      var candidate: AXUIElement?
      func visit(_ element: AXUIElement) {
        guard let role = read(element, kAXRoleAttribute) as? String else {
          complete = false
          return
        }
        if role == kAXStaticTextRole, read(element, kAXValueAttribute) as? String == message {
          found = true
        } else if role == kAXButtonRole,
          read(element, kAXTitleAttribute) as? String == dismiss
            || read(element, kAXDescriptionAttribute) as? String == dismiss
        {
          candidate = element
        }
        for child in read(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { visit(child) }
      }
      let contents = read(window, kAXChildrenAttribute) as? [AXUIElement] ?? []
      if !contents.isEmpty { hasContent = true }
      contents.forEach(visit)
      hasMessage = hasMessage || found
      hasDismiss = hasDismiss || candidate != nil
      if found, let candidate, read(window, kAXMinimizedAttribute) as? Bool != true {
        button = candidate
      }
    }
    guard Date() < deadline else { break }
    if pressed {
      if complete, hasContent, !hasMessage, !hasDismiss { return }
    } else if complete {
      guard let button else {
        fail("Expected ‘\(message)’ before AXPress. Message \(hasMessage), \(dismiss) \(hasDismiss)")
      }
      if read(button, kAXEnabledAttribute) as? Bool == true, Date() < deadline {
        let result = press(button)
        // AppKit can return attributeUnsupported (-25205) while dismissing an
        // alert. Check the windows again before accepting either result.
        if result == .cannotComplete || result == .attributeUnsupported {
          var value: CFTypeRef?
          let query = AXUIElementCopyAttributeValue(button, kAXEnabledAttribute as CFString, &value)
          let detail =
            "\(dismiss) after AXPress returned \(query.rawValue), enabled \(String(describing: value))\n"
          FileHandle.standardError.write(Data(detail.utf8))
        } else if result != .success {
          fail("Could not dismiss ‘\(message)’")
        }
        pressed = true
        continue
      }
    }
    Thread.sleep(forTimeInterval: 0.1)
  } while Date() < deadline
  fail(pressed
    ? "Alert or \(dismiss) still present after AXPress" : "No enabled \(dismiss) for ‘\(message)’")
}

// Only retry a missing read. A concrete state (including false) wins on
// the first observation. Keep menu opening, AXPress and AXCancel outside.
func menuRead<T>(_ what: String, _ read: () -> T?) -> T {
  for _ in 0..<5 {
    if let value = read() { return value }
    Thread.sleep(forTimeInterval: 0.1)
  }
  guard let value = read() else { fail("Cannot read \(what) for \(args.dropFirst())") }
  return value
}

func menuRoot(_ pid: pid_t, named name: String, requireActive: Bool = true)
  -> (root: AXUIElement, roots: [AXUIElement])
{
  menuRead("\(name) menu at pid \(pid)") {
    if requireActive && NSRunningApplication(processIdentifier: pid)?.isActive != true { return nil }
    guard let bar = attribute(AXUIElementCreateApplication(pid), kAXMenuBarAttribute) else { return nil }
    let roots = children(bar as! AXUIElement)
    guard let root = roots.first(where: { title($0) == name }) else { return nil }
    return (root, roots)
  }
}

func menuText(_ item: AXUIElement, _ key: String) -> String {
  menuRead(key) {
    var value: CFTypeRef?
    switch AXUIElementCopyAttributeValue(item, key as CFString, &value) {
    case .success: return value as? String
    // Separators have no title. An unchecked item can have no mark.
    case .noValue, .attributeUnsupported: return ""
    default: return nil
    }
  }
}

func menuEntries(_ menu: AXUIElement) -> [(item: AXUIElement, title: String)] {
  let entries: [AXUIElement] = menuRead("menu entries") {
    let items = children(menu)
    return items.isEmpty ? nil : items
  }
  return entries.map { ($0, menuText($0, kAXTitleAttribute)) }
}

func menuItem(_ menu: AXUIElement, named name: String) -> AXUIElement {
  menuRead(name) {
    children(menu).first { title($0) == name }
  }
}

func menuEnabled(_ item: AXUIElement) -> Bool {
  menuRead(kAXEnabledAttribute) { attribute(item, kAXEnabledAttribute, required: true) as? Bool }
}

func menuState(_ item: AXUIElement) -> String {
  let enabled = menuEnabled(item)
  let mark = menuText(item, "AXMenuItemMarkChar")
  return (enabled ? "enabled" : "disabled") + (mark.isEmpty ? " off" : " on")
}

/// One look, without waiting, for callers that poll.
func statusItemNow(_ app: AXUIElement) -> AXUIElement? {
  guard let bar = attribute(app, kAXExtrasMenuBarAttribute) else { return nil }
  return children(bar as! AXUIElement).first
}

/// macOS can report that an app has launched before Accessibility shows its
/// status item, so allow it ten seconds.
func statusItem(_ pid: pid_t) -> AXUIElement {
  let app = AXUIElementCreateApplication(pid)
  // A busy app must not use up the whole wait in one call.
  AXUIElementSetMessagingTimeout(app, 1)
  let deadline = Date(timeIntervalSinceNow: 10)
  repeat {
    if let item = statusItemNow(app) { return item }
    Thread.sleep(forTimeInterval: 0.1)
  } while Date() < deadline
  fail("Emulatte has no status item after 10 seconds")
}

func openStatusMenu(_ pid: pid_t) -> AXUIElement {
  openMenu(statusItem(pid))
}

func menuChild(_ item: AXUIElement) -> AXUIElement? {
  children(item).first(where: {
    attribute($0, kAXRoleAttribute) as? String == kAXMenuRole && !children($0).isEmpty
  })
}

func requestMenu(_ item: AXUIElement) {
  // AppKit can keep the first press pending while it tracks the menu.
  AXUIElementSetMessagingTimeout(item, 0.5)
  let result = press(item)
  guard result == .success || result == .cannotComplete else {
    fail("Opening the menu failed with \(result.rawValue)")
  }
}

func openMenu(_ item: AXUIElement) -> AXUIElement {
  requestMenu(item)
  let deadline = Date(timeIntervalSinceNow: 5)
  repeat {
    if let menu = menuChild(item) { return menu }
    Thread.sleep(forTimeInterval: 0.1)
  } while Date() < deadline
  fail("The menu did not open")
}

/// A shortcut can leave Edit highlighted when we ask for File. AppKit can
/// then open Edit, even though File exposes its AX children (see "bar").
/// Pressing Open there dispatches it without ending menu tracking.
func openMainMenu(_ item: AXUIElement, roots: [AXUIElement], pid: pid_t) -> AXUIElement {
  let deadline = Date(timeIntervalSinceNow: 5)
  var requested = false
  repeat {
    if let selected = roots.first(where: { attribute($0, kAXSelectedAttribute) as? Bool == true }) {
      if requested, let menu = menuChild(selected) {
        if CFEqual(selected, item) { return menu }
        // Cancel only a different menu opened by this request. Wait for it
        // to close before asking for the intended one. No command has run.
        AXUIElementPerformAction(menu, kAXCancelAction as CFString)
        requested = false
      }
    } else if !hasMenuWindow(pid) {
      // AppKit can also dismiss a menu during a window transition.
      requestMenu(item)
      requested = true
      if let menu = menuChild(item), attribute(item, kAXSelectedAttribute) as? Bool == true {
        return menu
      }
    }
    Thread.sleep(forTimeInterval: 0.1)
  } while Date() < deadline
  fail("The menu did not open for \(args.dropFirst())")
}

func hasMenuWindow(_ pid: pid_t) -> Bool {
  let level = Int(CGWindowLevelForKey(.popUpMenuWindow))
  let windows: [[String: Any]] = menuRead("on-screen windows") {
    CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
  }
  return windows.contains {
    $0["kCGWindowOwnerPID"] as? pid_t == pid && $0["kCGWindowLayer"] as? Int == level
  }
}

/// AppKit runs the chosen action once its menu has closed. Another press before
/// then can replace that choice.
func waitForMenuToClose(_ pid: pid_t, root: AXUIElement? = nil) {
  let deadline = Date(timeIntervalSinceNow: 5)
  repeat {
    let deselected = root.map { attribute($0, kAXSelectedAttribute) as? Bool == false } ?? true
    if deselected && !hasMenuWindow(pid) { return }
    Thread.sleep(forTimeInterval: 0.05)
  } while Date() < deadline
  fail("The menu did not close for \(args.dropFirst())")
}

func selectStatusItem(_ pid: pid_t, title: String) {
  let menu = openStatusMenu(pid)
  let action = menuItem(menu, named: title)
  guard menuEnabled(action), press(action) == .success else {
    fail("Cannot select \(title)")
  }
  waitForMenuToClose(pid)
}

/// The titles in the status menu, with a tick in front of the ones that are on.
func readStatusMenu(_ pid: pid_t) -> [String] {
  let menu = openStatusMenu(pid)
  let items = menuEntries(menu).map { entry in
    let mark = menuText(entry.item, "AXMenuItemMarkChar")
    return (mark.isEmpty ? "" : "✓ ") + entry.title
  }
  AXUIElementPerformAction(menu, kAXCancelAction as CFString)
  waitForMenuToClose(pid)
  return items
}

func requireHostedRunner() {
  let environment = ProcessInfo.processInfo.environment
  guard environment["GITHUB_ACTIONS"] == "true",
    environment["RUNNER_ENVIRONMENT"] == "github-hosted"
  else { fail("This smoke test requires a GitHub-hosted runner") }
}

// Only acknowledge this driver's tagged key pair on the intended process's
// event stream. Posting to the HID tap alone says nothing about its destination.
final class Delivery {
  let tag = Int64.random(in: 1...Int64.max)
  var down = false
  var up = false
}

func deliver(_ code: CGKeyCode, flags: CGEventFlags, to pid: pid_t, source: CGEventSource) {
  let delivery = Delivery()
  let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
    | (CGEventMask(1) << CGEventType.keyUp.rawValue)
  guard let tap = CGEvent.tapCreateForPid(
    pid: pid, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask,
    callback: { _, type, event, context in
      let receipt = Unmanaged<Delivery>.fromOpaque(context!).takeUnretainedValue()
      if event.getIntegerValueField(.eventSourceUserData) == receipt.tag {
        if type == .keyDown { receipt.down = true }
        if type == .keyUp && receipt.down { receipt.up = true }
      }
      return Unmanaged.passUnretained(event)
    }, userInfo: Unmanaged.passUnretained(delivery).toOpaque())
  else { fail("Cannot observe key delivery to \(pid)") }
  let listener = CFMachPortCreateRunLoopSource(nil, tap, 0)!
  CFRunLoopAddSource(CFRunLoopGetCurrent(), listener, .defaultMode)
  defer {
    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), listener, .defaultMode)
    CFMachPortInvalidate(tap)
  }
  CGEvent.tapEnable(tap: tap, enable: true)
  for down in [true, false] {
    guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
    else { fail("Cannot create key event") }
    event.flags = flags
    event.setIntegerValueField(.eventSourceUserData, value: delivery.tag)
    event.post(tap: .cghidEventTap)
  }
  let deadline = Date(timeIntervalSinceNow: 30)
  while !delivery.up {
    let remaining = deadline.timeIntervalSinceNow
    guard remaining > 0 else { fail("Key \(code) did not reach \(pid)") }
    CFRunLoopRunInMode(.defaultMode, remaining, true)
  }
}

let args = CommandLine.arguments
switch args[1] {
case "hid":
  requireHostedRunner()
  guard CGPreflightPostEventAccess() else {
    fail("Core Graphics denied PostEvent access. Accessibility trusted: \(AXIsProcessTrusted())")
  }
  switch args[2] {
  case "keyboard-navigation":
    print(NSApplication.shared.isFullKeyboardAccessEnabled ? "on" : "off")
  case "focus-info":
    let pid = pid_t(args[3])!
    guard NSRunningApplication(processIdentifier: pid)?.isActive == true,
      let focused = attribute(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute)
    else { exit(0) }
    let element = focused as! AXUIElement
    let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute, kAXTitleAttribute,
                kAXDescriptionAttribute]
    let info = keys.map { attribute(element, $0) as? String ?? "" }
    print(String(decoding: try JSONEncoder().encode(info), as: UTF8.self))
  case "label-ready", "label-value", "label-focus", "label-caret", "label-selection", "label-range", "label-text":
    let pid = pid_t(args[3])!
    guard NSRunningApplication(processIdentifier: pid)?.isActive == true,
      let field = find(appWindows(pid), matching: { element in
        attribute(element, kAXRoleAttribute) as? String == kAXTextFieldRole
          && attribute(element, kAXIdentifierAttribute) as? String == "control-label"
      }), attribute(field, kAXEnabledAttribute, required: true) as? Bool == true
    else {
      if isObservation() { unavailable() }
      fail("No enabled control label")
    }
    if args[2] == "label-ready" {
      print("ready")
      exit(0)
    }
    if args[2] == "label-value" {
      // Check which marker was selected without sending Undo to a text field.
      guard let value = attribute(field, kAXValueAttribute, required: true) as? String
      else { unavailable() }
      print(value)
      exit(0)
    }
    if args[2] == "label-focus" {
      let result = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
      guard result == .success || result == .cannotComplete else {
        fail("Cannot focus the control label")
      }
      exit(0)
    }
    guard attribute(field, kAXFocusedAttribute, required: true) as? Bool == true else {
      if isObservation() { unavailable() }
      fail("The control label lost focus")
    }
    if args[2] == "label-caret" || args[2] == "label-selection" {
      var range = args[2] == "label-selection"
        ? CFRange(location: 1, length: 1) : CFRange(location: 2, length: 0)
      let result = AXUIElementSetAttributeValue(
        field, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange, &range)!)
      guard result == .success || result == .cannotComplete else {
        fail("Cannot set the selection in the control label")
      }
      exit(0)
    }
    guard let value = attribute(field, kAXValueAttribute, required: true) as? String else { unavailable() }
    if args[2] == "label-range" {
      var range = CFRange(location: 0, length: 0)
      guard value == "Tap", let selection = attribute(field, kAXSelectedTextRangeAttribute, required: true),
        AXValueGetValue(selection as! AXValue, .cfRange, &range)
      else { unavailable() }
      if range.length == 1, attribute(field, kAXSelectedTextAttribute, required: true) as? String != "a" {
        unavailable()
      }
      print(range.location, range.length)
    } else {
      print(value)
    }
  case "selected-app", "button-point", "text-point":
    let pid = pid_t(args[3])!
    guard NSRunningApplication(processIdentifier: pid)?.isActive == true,
      let target = find(appWindows(pid), matching: { element in
        if args[2] == "text-point" {
          return attribute(element, kAXRoleAttribute) as? String == kAXStaticTextRole
            && attribute(element, kAXValueAttribute) as? String == args[4]
        }
        return buttonLabels(element)?.contains(args[4]) == true
      })
    else { exit(0) }
    if args[2] == "selected-app" {
      if attribute(target, kAXIdentifierAttribute, required: true) as? String == "selected-app" {
        print(args[4])
      }
      exit(0)
    }
    guard let origin = attribute(target, kAXPositionAttribute, required: true),
      let size = attribute(target, kAXSizeAttribute, required: true)
    else { exit(0) }
    var point = CGPoint.zero
    var bounds = CGSize.zero
    guard AXValueGetValue(origin as! AXValue, .cgPoint, &point),
      AXValueGetValue(size as! AXValue, .cgSize, &bounds)
    else { fail("Cannot locate \(args[4])") }
    print(Int(point.x + bounds.width / 2), Int(point.y + bounds.height / 2))
  case "pointer":
    guard let point = CGEvent(source: nil)?.location else { fail("Cannot read the pointer") }
    print(Int(point.x), Int(point.y))
  case "focus":
    let app = AXUIElementCreateApplication(pid_t(args[3])!)
    guard AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
      == .success else { fail("Cannot bring the launcher forward") }
  case "focused":
    let pid = pid_t(args[3])!
    let app = AXUIElementCreateApplication(pid)
    guard NSRunningApplication(processIdentifier: pid)?.isActive == true,
      let focused = attribute(app, kAXFocusedWindowAttribute) else { exit(0) }
    let window = appWindow(pid)
    if CFEqual(focused, window), attribute(window, kAXMainAttribute) as? Bool == true,
      attribute(window, kAXMinimizedAttribute) as? Bool == false
    { print("yes") }
  case "input-state":
    print("Focus at timeout", NSWorkspace.shared.frontmostApplication?.localizedName ?? "none")
    if let point = CGEvent(source: nil)?.location {
      print("Pointer at timeout", Int(point.x), Int(point.y))
    }
    let down = CGEventSource.buttonState(.combinedSessionState, button: .left)
    print("Left button down in session", down)
  case "secure":
    print(IsSecureEventInputEnabled() ? "yes" : "no")
  case "events":
    // Keep the posting process and source alive from mouse down through mouse up,
    // and across key presses, releases and switches between windows.
    guard let source = CGEventSource(stateID: .hidSystemState) else { fail("No HID source") }
    let types: [Substring: CGEventType] = [
      "move": .mouseMoved, "down": .leftMouseDown, "drag": .leftMouseDragged, "up": .leftMouseUp,
    ]
    var shift = false
    while let line = readLine() {
      let fields = line.split(separator: " ")
      guard let action = fields.first else { fail("Empty HID action") }
      if action == "tap" {
        guard fields.count >= 3, let pid = pid_t(fields[1]), let code = CGKeyCode(fields[2])
        else { fail("Invalid tap") }
        var flags: CGEventFlags = shift ? .maskShift : []
        if fields.contains("command") { flags.insert(.maskCommand) }
        if fields.contains("shift") { flags.insert(.maskShift) }
        deliver(code, flags: flags, to: pid, source: source)
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
        continue
      }
      if action != "press" && action != "release" && action != "release-ack" {
        guard fields.count == 3, let x = Int(fields[1]), let y = Int(fields[2])
        else { fail("Invalid pointer action") }
        let point = CGPoint(x: x, y: y)
        let event: CGEvent?
        if let type = types[action] {
          event = CGEvent(
            mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
          event?.setIntegerValueField(.mouseEventClickState, value: 1)
        } else if action == "scroll" {
          event = CGEvent(
            scrollWheelEvent2Source: source, units: .line, wheelCount: 1,
            wheel1: 1, wheel2: 0, wheel3: 0)
          event?.location = point
        } else {
          fail("Unknown pointer action")
        }
        guard let event else { fail("Cannot create a pointer event") }
        event.post(tap: .cghidEventTap)
        // Acknowledge posting. Only the socket trace can confirm delivery.
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
        continue
      }
      guard fields.count >= 2, let code = CGKeyCode(fields[1])
      else { fail("Invalid keyboard action") }
      let down = action == "press"
      guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
      else { fail("Cannot create a key event") }
      if Int(code) == kVK_Shift {
        shift = down
        event.type = .flagsChanged
      }
      event.flags = shift ? .maskShift : []
      if fields.contains("command") { event.flags.insert(.maskCommand) }
      if fields.last == "substitute" {
        // The text system sees q. The password path reads the physical A key instead.
        var unit: UniChar = 0x71
        event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
      }
      event.post(tap: .cghidEventTap)
      if action == "release-ack" {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
      }
    }
  default:
    fail("Unknown HID action")
  }
case "removal-marker":
  requireHostedRunner()
  guard args.count == 4, args[2].hasPrefix("removalSmoke"), !args[3].isEmpty else {
    fail("Expected a removal marker key and value")
  }
  let defaults = UserDefaults.standard
  guard defaults.synchronize() else { fail("Could not read the runner’s preferences") }
  if let value = defaults.persistentDomain(forName: "org.local.emulatte")?[args[2]] {
    guard let string = value as? String, string == args[3] else {
      fail("Unexpected runner preferences marker value")
    }
    print("value present")
  } else {
    print("key absent")
  }
case "temporary-directory":
  requireHostedRunner()
  print(FileManager.default.temporaryDirectory.path)
case "image-key":
  print(P256.Signing.PrivateKey().publicKey.pemRepresentation)
case "library-elements":
  // Diagnostic only. Keep the rest of the tree even if a field is unavailable.
  var rows: [[String: Any]] = []
  func visit(_ element: AXUIElement) {
    let role = attribute(element, kAXRoleAttribute) as? String ?? ""
    let subrole = attribute(element, kAXSubroleAttribute) as? String ?? ""
    let heading = [role, subrole].contains { $0.contains("Heading") || $0.contains("Header") }
    if role == kAXStaticTextRole || role == kAXGroupRole || heading {
      var row: [String: Any] = [
        "role": role, "subrole": subrole, "title": title(element),
        "description": attribute(element, kAXDescriptionAttribute) as? String ?? "",
        "value": attribute(element, kAXValueAttribute) as? String ?? "",
        "frame": NSNull(),
      ]
      if let rect = frame(element) {
        row["frame"] = [rect.minX, rect.minY, rect.width, rect.height].map { Double($0) }
      }
      rows.append(row)
    }
    children(element).forEach(visit)
  }
  appWindows(pid_t(args[2])!).forEach(visit)
  print(String(decoding: try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys]), as: UTF8.self))
case "library-visible":
  let apps = Set(args.dropFirst(3))
  for window in appWindows(pid_t(args[2])!) {
    guard let bounds = frame(window) else { continue }
    var rows = 0
    var tiles: [String] = []
    var guide = false
    func visit(_ element: AXUIElement) {
      let role = attribute(element, kAXRoleAttribute) as? String
      if isSearchField(element, role: role) { return }
      let row = role == kAXRowRole
      let labels = role == kAXButtonRole ? buttonText(element) : []
      if role == kAXButtonRole, labels.isEmpty,
        let id = attribute(element, kAXIdentifierAttribute) as? String,
        id == "app" || id == "selected-app"
      {
        unavailable(["Unnamed app button \(describeElement(element))"])
      }
      let matches = apps.intersection(labels)
      guard matches.count <= 1 else {
        print("Ambiguous app button \(labels)")
        unavailable()
      }
      if row || !matches.isEmpty || labels.contains("Get F-Droid") {
        guard let rect = frame(element) else {
          unavailable(["Unavailable frame for \(describeElement(element))"])
        }
        guard bounds.contains(rect) else { return }
        if row { rows += 1 }
        else if let name = matches.first { tiles.append(name) }
        else { guide = true }
        return
      }
      children(element).forEach(visit)
    }
    let (_, errors) = scan { visit(window) }
    // A skipped row or duplicate tile would change the exact counts.
    if !errors.isEmpty { unavailable(errors) }
    if guide && rows == 4 && tiles.count == apps.count && Set(tiles) == apps {
      print("Visible sidebar and \(tiles.count) system apps")
    }
  }
case "app-grid":
  // Follow the same buttons as buttonNames. An unrelated element can fail
  // AXIdentifier even when the buttons and their frames are readable.
  let apps = Set(args.dropFirst(3))
  var points: [String: [Int]] = [:]
  func visit(_ element: AXUIElement) {
    let role = attribute(element, kAXRoleAttribute) as? String
    if isSearchField(element, role: role) { return }
    guard role == kAXButtonRole else {
      children(element).forEach(visit)
      return
    }
    let labels = buttonText(element)
    let matches = apps.intersection(labels)
    guard let name = matches.first else { return }
    guard matches.count == 1, points[name] == nil else {
      print("Ambiguous app button \(labels)")
      unavailable()
    }
    var point = CGPoint.zero
    var size = CGSize.zero
    guard let origin = attribute(element, kAXPositionAttribute, required: true),
      AXValueGetValue(origin as! AXValue, .cgPoint, &point)
    else {
      print("Unavailable AXPosition for \(name)")
      unavailable()
    }
    guard let bounds = attribute(element, kAXSizeAttribute, required: true),
      AXValueGetValue(bounds as! AXValue, .cgSize, &size), size.width > 0, size.height > 0
    else {
      print("Unavailable AXSize for \(name)")
      unavailable()
    }
    points[name] = [Int(point.x + size.width / 2), Int(point.y + size.height / 2)]
  }
  let windows = appWindows(pid_t(args[2])!)
  let (_, errors) = scan { windows.forEach(visit) }
  if points.count != apps.count && !errors.isEmpty {
    unavailable(errors)
  }
  print(String(decoding: try JSONEncoder().encode(points), as: UTF8.self))
case "sheets":
  let windows = appWindows(pid_t(args[2])!)
  guard !windows.isEmpty else { unavailable() }
  try printList {
    let sheets = windows.compactMap { window in
      find([window]) { attribute($0, kAXRoleAttribute) as? String == kAXSheetRole }
    }
    return sheets.map { buttonNames($0) }
  }
case "buttons":
  let windows = appWindows(pid_t(args[2])!)
  let library = args.count == 4 && args[3] == "library"
  try printList { windows.flatMap { buttonNames($0, skipSearch: library) } }
case "enabled-button", "button-state", "button-selection":
  if let button = find(
    appWindows(pid_t(args[2])!),
    matching: {
      buttonLabels($0)?.contains(args[3]) == true
    }) {
    if args[1] == "button-selection" {
      if let selected = attribute(button, kAXSelectedAttribute) as? Bool {
        print(selected ? "selected" : "unselected")
      } else {
        print("unsupported")
      }
      exit(0)
    }
    guard let enabled = attribute(button, kAXEnabledAttribute, required: true) as? Bool else { unavailable() }
    if args[1] == "button-state" || enabled { print(enabled ? "enabled" : "disabled") }
  }
case "row-state", "select-row":
  let windows = appWindows(pid_t(args[2])!)
  if let row = find(windows, matching: { element in
    guard attribute(element, kAXRoleAttribute) as? String == kAXRowRole else { return false }
    return find([element]) { item in
      title(item) == args[3] || attribute(item, kAXDescriptionAttribute) as? String == args[3]
        || attribute(item, kAXValueAttribute) as? String == args[3]
    } != nil
  }) {
    if args[1] == "row-state" {
      guard let selected = attribute(row, kAXSelectedAttribute, required: true) as? Bool else { unavailable() }
      print(selected ? "selected" : "available")
      exit(0)
    }
    let result = AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
    guard result == .success else { fail("Selecting \(args[3]) failed with \(result.rawValue)") }
    print("selected")
  }
case "toggle-state":
  if let control = find(appWindows(pid_t(args[2])!), matching: {
    guard let role = attribute($0, kAXRoleAttribute) as? String,
      role == kAXCheckBoxRole || role == "AXSwitch" || role == kAXButtonRole
    else { return false }
    return attribute($0, kAXIdentifierAttribute) as? String == args[3]
  }) {
    guard let value = attribute(control, kAXValueAttribute, required: true) as? Int else { unavailable() }
    print(value)
  }
case "toggle":
  let windows = appWindows(pid_t(args[2])!)
  if let control = find(windows, matching: {
    attribute($0, kAXIdentifierAttribute) as? String == args[3]
  }) {
    guard attribute(control, kAXValueAttribute) as? Int == 0 else { fail("Expected \(args[3]) off") }
    let result = press(control)
    guard result == .success else { fail("Pressing \(args[3]) failed with \(result.rawValue)") }
    print("pressed")
  }
case "make":
  let launcher = try AppLauncher.make(
    in: FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications/Emulatte"),
    executable: URL(filePath: args[2]),
    app: LauncherApp(
      owner: LauncherOwner(args[3])!, package: args[4], activity: args[5], label: args[6]),
    icns: nil)
  print(launcher.url.path)
case "android-snapshot":
  try readAndroidWindow(pid_t(args[2])!, sequence: args[3])
case "inspect", "window-ids":
  let pids = args.dropFirst(2).compactMap { pid_t($0) }
  guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                               kCGNullWindowID) as? [[String: Any]]
  else { unavailable() }
  let screen = NSScreen.main!
  var result: [[String: Any]] = []
  for pid in pids {
    guard let app = NSRunningApplication(processIdentifier: pid), app.isFinishedLaunching,
      let bundle = app.bundleIdentifier else { unavailable() }
    let windows = info.filter { window in
      guard window["kCGWindowOwnerPID"] as? pid_t == pid,
        let layer = window["kCGWindowLayer"] as? Int
      else { return false }
      return layer == NSWindow.Level.normal.rawValue || layer == NSWindow.Level.floating.rawValue
    }
    if args[1] == "window-ids" {
      // Window numbers are available even when macOS withholds the titles.
      let ids = windows.compactMap { $0["kCGWindowNumber"] as? CGWindowID }
      guard ids.count == windows.count else { unavailable() }
      print(String(decoding: try JSONEncoder().encode(ids), as: UTF8.self))
      exit(0)
    }
    var row: [String: Any] = ["pid": pid, "bundle": bundle, "count": windows.count]
    row["copies"] =
      NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
      .filter { !$0.isTerminated }.count
    if let window = windows.first {
      guard let bounds = window["kCGWindowBounds"] as? [String: CGFloat],
        let width = bounds["Width"], let height = bounds["Height"],
        let x = bounds["X"], let y = bounds["Y"] else { unavailable() }
      let frame = NSRect(x: 0, y: 0, width: width, height: height)
      row["window"] = window["kCGWindowNumber"]
      row["floating"] = window["kCGWindowLayer"] as? Int == NSWindow.Level.floating.rawValue
      row["corner"] = [x, y].map(Int.init)
      if let title = window["kCGWindowName"] as? String, !title.isEmpty {
        row["title"] = title
      } else {
        row["title"] = attribute(appWindow(pid), kAXTitleAttribute) as? String
      }
      row["scale"] = screen.backingScaleFactor
      row["frame"] = [frame.width, frame.height].map {
        Int(($0 * screen.backingScaleFactor).rounded())
      }
    }
    result.append(row)
  }
  print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
case "placement":
  // Read the launcher's defaults before WindowHost.prepare can overwrite them.
  struct Placement: Decodable {
    let frame: CGRect
  }
  let key = "Display." + args[3] + "/" + args[4]
  if let data = UserDefaults(suiteName: args[2])?.data(forKey: key) {
    if let placement = try? JSONDecoder().decode(Placement.self, from: data) {
      print(String(decoding: try JSONEncoder().encode(placement.frame), as: UTF8.self))
    } else {
      print("invalid frame")
    }
  } else {
    print("missing")
  }
case "place":
  let window = appWindow(pid_t(args[2])!)
  var point = CGPoint(x: Int(args[3])!, y: args.count > 4 ? Int(args[4])! : 70)
  let result = AXUIElementSetAttributeValue(
    window, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &point)!)
  guard result == .success else { fail("Moving window failed with \(result.rawValue)") }
case "minimize", "restore":
  let window = appWindow(pid_t(args[2])!)
  let result = AXUIElementSetAttributeValue(
    window, kAXMinimizedAttribute as CFString, NSNumber(value: args[1] == "minimize"))
  guard result == .success else { fail("Changing minimization failed with \(result.rawValue)") }
case "hide", "unhide":
  requireHostedRunner()
  let app = AXUIElementCreateApplication(pid_t(args[2])!)
  let result = AXUIElementSetAttributeValue(
    app, kAXHiddenAttribute as CFString, NSNumber(value: args[1] == "hide"))
  guard result == .success else { fail("Changing visibility failed with \(result.rawValue)") }
case "full-screen-state":
  guard let full = attribute(appWindow(pid_t(args[2])!), "AXFullScreen") as? Bool
  else { unavailable() }
  print(full ? "on" : "off")
case "full-screen":
  requireHostedRunner()
  let result = AXUIElementSetAttributeValue(
    appWindow(pid_t(args[2])!), "AXFullScreen" as CFString, NSNumber(value: args[3] == "on"))
  guard result == .success else { fail("Changing full screen failed with \(result.rawValue)") }
case "focused-window":
  let pid = pid_t(args[2])!
  if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
    let window = attribute(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute)
  {
    print(title(window as! AXUIElement))
  }
case "state":
  let pid = pid_t(args[2])!
  guard let application = NSRunningApplication(processIdentifier: pid) else { unavailable() }
  let state: [String: Any] = [
    "titles": appWindows(pid).map(title),
    // A regular app has a Dock icon and a menu bar. An accessory has neither.
    "regular": application.activationPolicy == .regular,
  ]
  print(String(decoding: try JSONSerialization.data(withJSONObject: state), as: UTF8.self))
case "close":
  let pid = pid_t(args[2])!
  let title = args.count > 3 ? args[3] : nil
  let window = appWindow(pid, title: title)
  guard let button = attribute(window, kAXCloseButtonAttribute)
  else { fail("Could not find the window close button") }
  pressOnce(button as! AXUIElement, command: "close", pid: pid, title: title ?? "")
case "resize":
  let window = appWindow(pid_t(args[2])!)
  var size = CGSize.zero
  guard let current = attribute(window, kAXSizeAttribute),
    AXValueGetValue(current as! AXValue, .cgSize, &size)
  else { fail("Cannot read window size") }
  size.width += CGFloat(Int(args[3])!)
  size.height += CGFloat(Int(args[4])!)
  let result = AXUIElementSetAttributeValue(
    window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
  guard result == .success else { fail("Setting window size failed with \(result.rawValue)") }
case "status":
  guard AXIsProcessTrusted() else { fail("Window smoke test requires Accessibility") }
  if statusItemNow(AXUIElementCreateApplication(pid_t(args[2])!)) != nil { print("ready") }
case "menu":
  guard AXIsProcessTrusted() else { fail("Window smoke test requires Accessibility") }
  selectStatusItem(pid_t(args[2])!, title: args[3])
case "command", "command-state":
  requireHostedRunner()
  let pid = pid_t(args[2])!
  let (root, roots) = menuRoot(pid, named: args[3])
  var menu = openMainMenu(root, roots: roots, pid: pid)
  for name in args.dropFirst(4).dropLast() {
    let parent = menuItem(menu, named: name)
    guard menuEnabled(parent) else { fail("\(name) is disabled") }
    menu = openMenu(parent)
  }
  let item = menuItem(menu, named: args.last!)
  if args[1] == "command-state" {
    print(menuState(item))
    AXUIElementPerformAction(menu, kAXCancelAction as CFString)
  } else {
    let path = args.dropFirst(3).joined(separator: " > ")
    guard menuEnabled(item) else { fail("\(path) is disabled") }
    let result = press(item)
    if args.count > 5, result == .cannotComplete || result == .attributeUnsupported {
      // The caller checks the effect of the nested command before continuing.
      waitForMenuToClose(pid, root: root)
      print("AXPress \(path) returned \(result.rawValue)")
      exit(2)
    }
    guard result == .success else { fail("Cannot select \(path)") }
  }
  waitForMenuToClose(pid, root: root)
case "preset":
  requireHostedRunner()
  let pid = pid_t(args[2])!
  // Opening View > Size makes AppKit validate the presets for this window.
  let root = menuRoot(pid, named: "View").root
  requestMenu(root)
  let view: AXUIElement = menuRead("View submenu") { menuChild(root) }
  let size = menuItem(view, named: "Size")
  guard menuEnabled(size) else { fail("Size is disabled") }
  requestMenu(size)
  let menu: AXUIElement = menuRead("Size submenu") { menuChild(size) }
  if args.count == 4 {
    let preset = menuItem(menu, named: args[3])
    guard menuEnabled(preset), press(preset) == .success else { fail("Could not choose \(args[3])") }
  } else {
    var states: [String: String] = [:]
    for entry in menuEntries(menu) where !entry.title.isEmpty {
      states[entry.title] = menuState(entry.item)
    }
    AXUIElementPerformAction(menu, kAXCancelAction as CFString)
    AXUIElementPerformAction(view, kAXCancelAction as CFString)
    print(String(decoding: try JSONEncoder().encode(states), as: UTF8.self))
  }
case "reopen":
  requireHostedRunner()
  guard AXIsProcessTrusted() else { fail("Window smoke test requires Accessibility") }
  let pid = pid_t(args[2])!
  guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == args[3]
  else { fail("Expected the launcher at pid \(pid)") }
  // Reopen targets the verified launcher even when it isn't frontmost.
  let (file, roots) = menuRoot(pid, named: "File", requireActive: false)
  let menu = openMainMenu(file, roots: roots, pid: pid)
  let capture = ["Save Screenshot", "Copy Screenshot", "Start Recording"]
  let entries = menuEntries(menu)
  guard Set(entries.map { $0.title }).isDisjoint(with: capture)
  else { fail("Capture requires a source that removes private content") }
  guard let item = entries.first(where: { $0.title == "Reopen App" })?.item, menuEnabled(item),
    let trace = FileHandle(forReadingAtPath: args[4]), let offset = try? trace.seekToEnd(),
    press(item) == .success
  else { fail("Cannot select File > Reopen App") }
  print(offset)
  waitForMenuToClose(pid, root: file)
case "status-state":
  // Read enabled states as well as titles. Close the menu even if a query fails.
  let pid = pid_t(args[2])!
  let menu = openStatusMenu(pid)
  var complete = true
  func read(_ element: AXUIElement, _ key: String, optional: Bool = false) -> CFTypeRef? {
    var value: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(element, key as CFString, &value)
    if status != .success && !(optional && (status == .noValue || status == .attributeUnsupported)) {
      complete = false
    }
    return value
  }
  var states: [String: Bool] = [:]
  if let entries = read(menu, kAXChildrenAttribute) as? [AXUIElement] {
    for entry in entries {
      guard let label = read(entry, kAXTitleAttribute, optional: true) as? String, !label.isEmpty
      else { continue }
      guard let enabled = read(entry, kAXEnabledAttribute) as? Bool else {
        complete = false
        break
      }
      let mark = read(entry, "AXMenuItemMarkChar", optional: true) as? String ?? ""
      states[(mark.isEmpty ? "" : "✓ ") + label] = enabled
    }
  }
  AXUIElementPerformAction(menu, kAXCancelAction as CFString)
  waitForMenuToClose(pid)
  guard complete, !states.isEmpty else { unavailable() }
  print(String(decoding: try JSONEncoder().encode(states), as: UTF8.self))
case "items":
  guard AXIsProcessTrusted() else { fail("Window smoke test requires Accessibility") }
  let items = readStatusMenu(pid_t(args[2])!)
  print(String(decoding: try JSONEncoder().encode(items), as: UTF8.self))
case "open-package":
  requireHostedRunner()
  let pid = pid_t(args[2])!
  guard let manager = NSRunningApplication(processIdentifier: pid), !manager.isTerminated,
    manager.bundleIdentifier == "org.local.emulatte", let bundle = manager.bundleURL
  else { fail("Expected the Emulatte manager at pid \(pid)") }
  // Use the same document handoff as a second copy of the app. Only the
  // manager that owns the simulated session should see these files.
  let settings = NSWorkspace.OpenConfiguration()
  settings.environment = ProcessInfo.processInfo.environment.filter {
    ["HOME", "CFFIXED_USER_HOME"].contains($0.key)
  }
  settings.arguments = ["--wake"]
  NSWorkspace.shared.open(
    [URL(filePath: args[3])], withApplicationAt: bundle, configuration: settings
  ) {
    app, error in
    if let error { fail("Could not open package: \(error.localizedDescription)") }
    guard app == manager else { fail("Package opened in a different process") }
    exit(0)
  }
  RunLoop.main.run()
case "open":
  // The library opens apps this way. Launch Services gives the new process its
  // own environment, so the temporary home has to be passed along.
  let settings = NSWorkspace.OpenConfiguration()
  settings.arguments = Array(args.dropFirst(3))
  settings.environment = ProcessInfo.processInfo.environment.filter {
    ["HOME", "CFFIXED_USER_HOME"].contains($0.key)
  }
  NSWorkspace.shared.openApplication(at: URL(filePath: args[2]), configuration: settings) {
    app, error in
    guard let app else { fail("Launch Services could not open the app: \(error!)") }
    print(app.processIdentifier)
    exit(0)
  }
  RunLoop.main.run(until: Date(timeIntervalSinceNow: 20))
  fail("Launch Services did not answer in 20 seconds")
case "alert-ready":
  if buttonTarget(pid_t(args[2])!, title: args[3], direct: true, message: args[4]) != nil {
    print("ready")
  }
case "press", "click", "open-dialog":
  pressButton(args[1], pid: pid_t(args[2])!, title: args[3], message: args.count > 4 ? args[4] : nil)
case "frontmost":
  print(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
case "instance-name", "name-value":
  guard let field = find(appWindows(pid_t(args[2])!), matching: {
    attribute($0, kAXRoleAttribute) as? String == kAXTextFieldRole
      && attribute($0, kAXIdentifierAttribute) as? String == "android-instance-name"
  }) else {
    if isObservation() { unavailable() }
    fail("No Android instance name field")
  }
  if args[1] == "name-value" {
    guard let value = attribute(field, kAXValueAttribute, required: true) as? String else { unavailable() }
    print(value)
    exit(0)
  }
  guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, args[3] as CFString) == .success
  else { fail("Could not change the Android instance name") }
case "macro-fields", "focus-count":
  requireHostedRunner()
  let pid = pid_t(args[2])!
  func field(_ id: String) -> AXUIElement? {
    find(appWindows(pid)) {
      attribute($0, kAXRoleAttribute) as? String == kAXTextFieldRole
        && attribute($0, kAXIdentifierAttribute) as? String == id
    }
  }
  guard let count = field("macro-count"),
    attribute(count, kAXEnabledAttribute, required: true) as? Bool == true
  else {
    if isObservation() { unavailable() }
    fail("No enabled repeat count")
  }
  if args[1] == "focus-count" {
    let result = AXUIElementSetAttributeValue(count, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    guard result == .success || result == .cannotComplete else { fail("Cannot focus repeat count") }
    exit(0)
  }
  guard let label = field("control-label"),
    let name = attribute(label, kAXValueAttribute, required: true) as? String,
    let value = attribute(count, kAXValueAttribute, required: true) as? String,
    let focused = attribute(count, kAXFocusedAttribute, required: true) as? Bool
  else { unavailable() }
  let selected = focused && attribute(count, kAXSelectedTextAttribute) as? String == value
  let state: [String: Any] = ["name": name, "count": value, "focused": focused, "selected": selected]
  print(String(decoding: try JSONSerialization.data(withJSONObject: state), as: UTF8.self))
case "storage128":
  requireHostedRunner()
  guard args.count == 3, let pid = pid_t(args[2]), pid > 0,
    let manager = NSRunningApplication(processIdentifier: pid), !manager.isTerminated,
    manager.bundleIdentifier == "org.local.emulatte", manager.isActive
  else { fail("Expected the active Emulatte manager for storage128") }
  let suggested = Int64(64_000_000_000).formatted(.byteCount(style: .file)) + " (Suggested)"
  let target = Int64(128_000_000_000).formatted(.byteCount(style: .file))
  var controls: [AXUIElement] = []
  var storageHelp = false
  func visit(_ element: AXUIElement) {
    let role = attribute(element, kAXRoleAttribute) as? String
    if role == kAXSheetRole { fail("Unexpected sheet over Android Runtime") }
    if role == kAXStaticTextRole,
      attribute(element, kAXIdentifierAttribute) as? String == "runtime-footer-growth"
    { storageHelp = true }
    if role == kAXPopUpButtonRole || role == kAXMenuButtonRole {
      if buttonText(element).contains(suggested) || attribute(element, kAXValueAttribute) as? String == suggested {
        controls.append(element)
      }
      return
    }
    children(element).forEach(visit)
  }
  // A partial scan could hide a second picker. Never retry either press.
  let window = appWindow(pid)
  let (_, errors) = scan { visit(window) }
  if let error = errors.first { fail(error) }
  guard storageHelp, controls.count == 1, let control = controls.first, menuEnabled(control),
    manager.isActive, !hasMenuWindow(pid)
  else { fail("Expected one enabled Android storage picker at \(suggested)") }
  requestMenu(control)
  let menus: [AXUIElement] = menuRead("Android storage menu") {
    let found = children(control).filter { menuText($0, kAXRoleAttribute) == kAXMenuRole }
    return found.isEmpty ? nil : found
  }
  guard menus.count == 1 else { fail("Expected one Android storage menu") }
  let items = menuEntries(menus[0]).filter {
    $0.title == target || menuText($0.item, kAXDescriptionAttribute) == target
  }
  guard items.count == 1, let item = items.first?.item,
    menuText(item, kAXRoleAttribute) == kAXMenuItemRole, menuEnabled(item), manager.isActive
  else { fail("Expected one enabled Android storage item for \(target)") }
  pressOnce(item, command: args[1], pid: pid, title: target)
  waitForMenuToClose(pid)
case "instance", "instance-state", "macro-speed", "macro-speed-state":
  let pid = pid_t(args[2])!
  let speed = args[1].hasPrefix("macro-speed")
  if speed { requireHostedRunner() }
  let identifier = speed ? "macro-speed" : "android-instance"
  let label = speed ? "Speed" : "Android instance"
  func picker(_ element: AXUIElement, named: Bool = false) -> AXUIElement? {
    let role = attribute(element, kAXRoleAttribute) as? String
    let button = role == kAXPopUpButtonRole || role == kAXMenuButtonRole
    let candidate = button || role == kAXGroupRole || !isObservation()
    let matched = named || (candidate && (
      attribute(element, kAXIdentifierAttribute) as? String == identifier
        || title(element) == label
        || attribute(element, kAXDescriptionAttribute) as? String == label))
    if matched && button { return element }
    for child in children(element) {
      if let found = picker(child, named: matched) { return found }
    }
    return nil
  }
  func findPicker() -> AXUIElement? {
    appWindows(pid).lazy.compactMap { picker($0) }.first
  }
  let control: AXUIElement
  if isObservation() {
    guard let found = locate(findPicker) else {
      if args[1].hasSuffix("-state") { unavailable() }
      print("missing")
      exit(0)
    }
    control = found
  } else {
    control = menuRead("\(label) picker", findPicker)
  }
  let enabled = menuEnabled(control)
  if args[1].hasSuffix("-state") {
    guard let value = attribute(control, kAXValueAttribute, required: true) as? String else { unavailable() }
    let state: [String: Any] = ["enabled": enabled, "value": value]
    print(String(decoding: try JSONSerialization.data(withJSONObject: state), as: UTF8.self))
    exit(0)
  }
  if args.count == 3 {
    print(enabled ? "enabled" : "disabled")
    exit(0)
  }
  guard enabled else { fail("\(label) picker is disabled") }
  let menu = openMenu(control)
  let item: AXUIElement = menuRead("\(label) \(args[3])") {
    children(menu).first {
      title($0).hasSuffix(args[3])
        || (attribute($0, kAXDescriptionAttribute) as? String)?.hasSuffix(args[3]) == true
    }
  }
  guard menuEnabled(item), press(item) == .success else {
    fail("Could not pick \(label) \(args[3])")
  }
  waitForMenuToClose(pid)
case "dismiss-alert":
  dismissAlert(pid_t(args[2])!, message: args[3], dismiss: args[4])
case "colour":
  // The middle of a captured window. Black means that it has no picture.
  guard let image = NSImage(contentsOfFile: args[2]), let data = image.tiffRepresentation,
    let bitmap = NSBitmapImageRep(data: data),
    let colour = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 3)?
      .usingColorSpace(.sRGB)
  else { fail("Cannot read \(args[2])") }
  let parts = [colour.redComponent, colour.greenComponent, colour.blueComponent]
  print(String(decoding: try JSONEncoder().encode(parts.map { Int($0 * 255) }), as: UTF8.self))
case "texts", "window-texts":
  func texts(_ element: AXUIElement) -> [String] {
    let own = attribute(element, kAXRoleAttribute) as? String == kAXStaticTextRole
      ? [attribute(element, kAXValueAttribute) as? String ?? ""] : []
    return own + children(element).flatMap(texts)
  }
  let pid = pid_t(args[2])!
  let windows = args[1] == "window-texts" ? [appWindow(pid, title: args[3])] : appWindows(pid)
  try printList { windows.flatMap(texts) }
case "bar":
  // The titles in one menu of an app's menu bar. Empty until the app has built it.
  guard AXIsProcessTrusted() else { fail("Window smoke test requires Accessibility") }
  let app = AXUIElementCreateApplication(pid_t(args[2])!)
  guard let bar = attribute(app, kAXMenuBarAttribute) else { print("[]"); exit(0) }
  let menus = children(bar as! AXUIElement)
  let menu = locate {
    menus.first { item in
      if args[3] == "application" {
        // The name of this menu depends on the launcher's bundle.
        guard let list = children(item).first else { return false }
        return children(list).contains { title($0).hasPrefix("Quit ") }
      }
      return title(item) == args[3]
    }
  }
  guard let menu, let list = children(menu).first else { print("[]"); exit(0) }
  try printList { children(list).map(title) }
case "quit":
  guard NSRunningApplication(processIdentifier: pid_t(args[2])!)?.terminate() == true else {
    fail("Could not request a normal quit for \(args[2])")
  }
default:
  fail("Unknown action \(args[1])")
}
