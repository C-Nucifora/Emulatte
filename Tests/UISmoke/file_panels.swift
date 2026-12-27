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
  _ item: AXUIElement, _ role: String, inList: Bool = false, where matches: (AXUIElement) -> Bool
) -> AXUIElement? {
  guard let current = value(item, kAXRoleAttribute) as? String else { stop("Missing panel role") }
  if current == role, matches(item) { return item }
  // Only inspect file rows in our own one-file folder. A row with the
  // suggested name must never stand in for the editable Save As field.
  if !inList && [kAXTableRole, kAXOutlineRole, kAXBrowserRole, kAXListRole].contains(current) {
    return nil
  }
  for child in value(item, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
    if let found = find(child, role, inList: inList, where: matches) { return found }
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

// An icon is a group inside a list. In other views a file has its own row.
// AppKit can advertise a writable selection and refuse to set it.
struct FileRow {
  let item: AXUIElement
  let label: AXUIElement
  let container: AXUIElement

  var selected: Bool {
    for attribute in [kAXSelectedChildrenAttribute, kAXSelectedRowsAttribute] {
      if let items = value(container, attribute) as? [AXUIElement], !items.isEmpty {
        return items.count == 1 && CFEqual(items[0], item)
      }
    }
    return value(item, kAXSelectedAttribute) as? Bool == true
  }

  // A single click, only on the visible label of the expected file.
  func select() {
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard let position = value(label, kAXPositionAttribute),
      let bounds = value(label, kAXSizeAttribute),
      AXValueGetValue(position as! AXValue, .cgPoint, &origin),
      AXValueGetValue(bounds as! AXValue, .cgSize, &size),
      size.width > 0, size.height > 0
    else { stop("Missing file label bounds") }
    let point = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
    var hit: AXUIElement?
    let status = AXUIElementCopyElementAtPosition(
      AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit)
    guard status == .success, let hit, let role = value(hit, kAXRoleAttribute) as? String,
      find(item, role, inList: true, where: { CFEqual($0, hit) }) != nil
    else { stop("Pointer outside the expected file row") }
    guard CGPreflightPostEventAccess(), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
      let source = CGEventSource(stateID: .hidSystemState)
    else { stop("Cannot click the test file") }
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
      guard let event = CGEvent(
        mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
      else { stop("Cannot create the file click") }
      event.setIntegerValueField(.mouseEventClickState, value: 1)
      event.post(tap: .cghidEventTap)
    }
  }
}

func fileRow(_ panel: AXUIElement) -> FileRow {
  for role in [kAXStaticTextRole, kAXTextFieldRole, kAXCellRole, kAXRowRole] {
    guard let label = find(panel, role, inList: true, where: {
      labelled($0, path.lastPathComponent)
        || labelled($0, path.deletingPathExtension().lastPathComponent)
    }) else { continue }
    var item = label
    while !CFEqual(item, panel) {
      guard let next = value(item, kAXParentAttribute), !CFEqual(item, next) else { break }
      let parent = next as! AXUIElement
      if let role = value(parent, kAXRoleAttribute) as? String,
        [kAXListRole, kAXOutlineRole, kAXTableRole].contains(role)
      {
        return FileRow(item: item, label: label, container: parent)
      }
      item = parent
    }
  }
  stop("Waiting for \(path.lastPathComponent) in the open panel")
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

// Every panel has its own newly created, randomly named folder. The location
// pop-up must show that name, even in a compact save panel.
guard [kAXPopUpButtonRole, kAXMenuButtonRole].contains(where: { role in
  find(panel, role) { labelled($0, folder.lastPathComponent) } != nil
})
else { stop("Waiting for the test folder in the location menu") }
if prompt == "Send" {
  let row = fileRow(panel)
  if !row.selected {
    if reading { report("folder", panel) }
    guard args[1] == "select", args.count == 5 else { stop("No file selected") }
    row.select()
    exit(0)
  }
  if args[1] == "select" { exit(0) }
}
guard button(panel, prompt) != nil else { stop("Waiting for \(prompt)") }
report("ready", panel, allowing: [prompt, "Cancel"])
