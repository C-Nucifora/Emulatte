import AppKit
import ApplicationServices

// A separate invocation for each read and each action. Only reads can be retried.
let args = CommandLine.arguments
let reading = args[1] == "read"
let pid = pid_t(args[2])!
let prompt = args[3]
let path = URL(fileURLWithPath: args[4])
let folder = path.deletingLastPathComponent()
let env = ProcessInfo.processInfo.environment

func stop(_ reason: String) -> Never {
  if reading { print(reason) }
  else { FileHandle.standardError.write(Data((reason + "\n").utf8)) }
  exit(reading ? 75 : 1)
}

guard env["GITHUB_ACTIONS"] == "true", env["RUNNER_ENVIRONMENT"] == "github-hosted",
  let home = env["HOME"], home == env["CFFIXED_USER_HOME"],
  URL(fileURLWithPath: home).lastPathComponent.hasPrefix("ui-smoke-"),
  folder.deletingLastPathComponent().path == home,
  folder.resolvingSymlinksInPath().path
    == URL(fileURLWithPath: home).resolvingSymlinksInPath().appendingPathComponent(folder.lastPathComponent).path,
  folder.lastPathComponent.hasPrefix("transfer-"), path.path == args[4],
  prompt == "Send" || prompt == "Save"
else { exit(1) }

func value(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
  var result: CFTypeRef?
  let error = AXUIElementCopyAttributeValue(item, key as CFString, &result)
  switch error {
  case .success: return result
  case .attributeUnsupported, .noValue: return nil
  default: stop("Unavailable \(key), AX error \(error.rawValue)")
  }
}

func find(
  _ item: AXUIElement, _ role: String, where matches: (AXUIElement) -> Bool
) -> AXUIElement? {
  guard let current = value(item, kAXRoleAttribute) as? String else { stop("Missing panel role") }
  if current == role, matches(item) { return item }
  // A file row must never stand in for the editable Save As field.
  if [kAXTableRole, kAXOutlineRole, kAXBrowserRole, kAXListRole].contains(current) {
    return nil
  }
  for child in value(item, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
    if let found = find(child, role, where: matches) { return found }
  }
  return nil
}

func labelled(_ item: AXUIElement, _ label: String) -> Bool {
  [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].contains {
    value(item, $0) as? String == label
  }
}

func button(_ root: AXUIElement, _ label: String) -> AXUIElement? {
  find(root, kAXButtonRole) { labelled($0, label) && value($0, kAXEnabledAttribute) as? Bool == true }
}

// A different column can have keyboard focus. Find the file and its
// enclosing list in the focused panel, in a single walk.
func fileLabel(_ item: AXUIElement, in list: AXUIElement? = nil) -> (AXUIElement, AXUIElement)? {
  let role = value(item, kAXRoleAttribute) as? String ?? ""
  if let list, [kAXTextFieldRole, kAXStaticTextRole, kAXCellRole].contains(role),
    labelled(item, path.lastPathComponent)
      || labelled(item, path.deletingPathExtension().lastPathComponent)
  {
    return (item, list)
  }
  let isList = [kAXListRole, kAXOutlineRole, kAXTableRole, kAXBrowserRole].contains(role)
  for child in value(item, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
    if let match = fileLabel(child, in: isList ? item : list) { return match }
  }
  return nil
}

func frame(_ item: AXUIElement) -> CGRect {
  var origin = CGPoint.zero
  var size = CGSize.zero
  guard let position = value(item, kAXPositionAttribute),
    let bounds = value(item, kAXSizeAttribute),
    AXValueGetValue(position as! AXValue, .cgPoint, &origin),
    AXValueGetValue(bounds as! AXValue, .cgSize, &size),
    size.width > 0, size.height > 0
  else { stop("Missing file panel bounds") }
  return CGRect(origin: origin, size: size)
}

func windowFrame(_ row: [String: Any]) -> CGRect? {
  guard let box = row["kCGWindowBounds"] as? [String: CGFloat],
    let x = box["X"], let y = box["Y"], let w = box["Width"], let h = box["Height"]
  else { return nil }
  return CGRect(x: x, y: y, width: w, height: h)
}

func filePoint(_ panel: AXUIElement, selection: String?) -> Never {
  guard reading else { stop("No file selected") }
  if args.last == "selected" {
    let count = selection.flatMap { $0.hasPrefix("count ") ? $0 : nil } ?? "no match"
    stop("Waiting for selection, \(count)")
  }
  var file = stat()
  guard ["picture.png", "note.txt"].contains(path.lastPathComponent),
    (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == [path.lastPathComponent],
    lstat(path.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG
  else { stop("Expected a single test file") }
  guard let (label, list) = fileLabel(panel) else {
    stop("Waiting for \(path.lastPathComponent) in the open panel")
  }
  let bounds = frame(label)
  let listFrame = frame(list)
  let panelFrame = frame(panel)
  let group = value(list, kAXRoleAttribute) as? String ?? "unknown"
  if args.last == "list" && ![kAXOutlineRole, kAXTableRole].contains(group) {
    stop("Waiting for list view, file in \(group) \(listFrame)")
  }
  let visible = bounds.intersection(listFrame).intersection(panelFrame)
  guard !visible.isEmpty else {
    let role = value(label, kAXRoleAttribute) as? String ?? "unknown"
    // In column view AppKit can report the unscrolled position of a
    // whole column. Never turn that position into a screen coordinate.
    if group == kAXListRole, !listFrame.intersects(panelFrame), args.count == 5 {
      print("offscreen column")
      exit(0)
    }
    stop("No visible file label. \(role) \(bounds), \(group) \(listFrame), panel \(panelFrame)")
  }
  let point = CGPoint(x: visible.midX.rounded(), y: visible.midY.rounded())
  guard visible.contains(point) else { stop("Clipped file label \(visible)") }
  // A window can cover this point and ignore mouse events. Ask AppKit
  // which window would receive the click, using its bottom-left origin.
  guard let screen = NSScreen.screens.first else { stop("Missing primary screen") }
  let location = NSPoint(x: point.x, y: screen.frame.maxY - point.y)
  let hit = NSWindow.windowNumber(at: location, belowWindowWithWindowNumber: 0)
  guard let number = CGWindowID(exactly: hit), number != kCGNullWindowID,
    let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]],
    let front = windows.first, front["kCGWindowNumber"] as? Int == hit,
    let owner = front["kCGWindowOwnerPID"] as? pid_t,
    let box = windowFrame(front), box.contains(point)
  else { stop("Cannot identify window \(hit) at \(point), panel \(panelFrame)") }
  // The open panel can belong to a view service. Match the window
  // number reported by the live NSOpenPanel in the hosted app.
  let record = URL(fileURLWithPath: home).appendingPathComponent("transfer-window")
  let expected = (try? String(contentsOf: record, encoding: .utf8)).flatMap(Int.init)
  let name = front["kCGWindowName"] as? String ?? ""
  guard let expected, expected > 0 ? expected == hit : owner == pid,
    name.isEmpty || name == title,
    box == panelFrame || (name == title && owner == pid)
  else {
    let app = NSRunningApplication(processIdentifier: owner)?.bundleIdentifier ?? "unknown"
    stop("Hit window \(hit) of PID \(owner) (\(app)) at \(point), bounds \(box), "
      + "expected \(expected ?? -1) for PID \(pid), panel \(panelFrame)")
  }
  print(Int(point.x), Int(point.y))
  exit(0)
}

// Recheck the expected state in the same invocation that presses the button.
// In particular, never choose Replace or the library's background Cancel.
func report(_ state: String, _ root: AXUIElement, allowing labels: [String] = []) -> Never {
  if reading {
    print(state)
    exit(0)
  }
  guard args[1] == "press", args[5] == state, labels.contains(args[6]),
    let target = button(root, args[6])
  else { stop("Unexpected panel state \(state)") }
  let result = AXUIElementPerformAction(target, kAXPressAction as CFString)
  if result == .success { exit(0) }
  print("AXPress \(args[6]) in \(state) returned \(result.rawValue)")
  exit(result == .cannotComplete || result == .attributeUnsupported ? 2 : 1)
}

let app = AXUIElementCreateApplication(pid)
let title = prompt == "Save" ? "Save from Android" : "Send to Android"
guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
  let windows = value(app, kAXWindowsAttribute) as? [AXUIElement],
  let panel = windows.first(where: { value($0, kAXTitleAttribute) as? String == title }),
  let focused = value(app, kAXFocusedWindowAttribute)
else { stop("Waiting for \(title)") }

// AppKit can present a validation error as a sheet or a separate alert.
let sheet = find(panel, kAXSheetRole) { _ in true }
if let dialog = sheet ?? windows.first(where: { !CFEqual($0, panel) && CFEqual($0, focused) }) {
  let message = "Emulatte does not replace files. Choose a name that is not already used."
  if find(dialog, kAXStaticTextRole, where: { labelled($0, message) }) != nil, button(dialog, "OK") != nil {
    report("refused", dialog, allowing: ["OK"])
  }
  if button(dialog, "Replace") != nil, button(dialog, "Cancel") != nil {
    report("replace question", dialog, allowing: ["Cancel"])
  }
}
if sheet != nil { stop("Waiting for the panel sheet to close") }

guard CFEqual(panel, focused) else { stop("Waiting for focus on \(title)") }
if prompt == "Save" {
  guard find(panel, kAXTextFieldRole, where: {
    value($0, kAXValueAttribute) as? String == path.lastPathComponent
      && value($0, kAXSubroleAttribute) as? String != "AXSearchField"
  }) != nil else { stop("Waiting for Save As \(path.lastPathComponent)") }
}

// The location menu identifies our folder before selection. AppKit can
// report the exact selected URL even when the menu is no longer exposed.
let reportURL = URL(fileURLWithPath: home).appendingPathComponent("selected-transfer")
let selection = try? String(contentsOf: reportURL, encoding: .utf8)
let selected = prompt == "Send" && selection == path.path
if !selected {
  guard [kAXPopUpButtonRole, kAXMenuButtonRole].contains(where: { role in
    find(panel, role) { labelled($0, folder.lastPathComponent) } != nil
  }) else {
    let count = selection.flatMap { $0.hasPrefix("count ") ? $0 : nil } ?? "no match"
    let send = button(panel, prompt) != nil
    stop("Waiting for the test folder, selection \(count), \(prompt) enabled \(send)")
  }
}
if prompt == "Send" && !selected { filePoint(panel, selection: selection) }
guard button(panel, prompt) != nil else { stop("Waiting for \(prompt)") }
report("ready", panel, allowing: [prompt, "Cancel"])
