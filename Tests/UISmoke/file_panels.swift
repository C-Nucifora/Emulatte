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

// AppKit can leave keyboard focus in another column. Look for the file
// throughout the focused panel, without a screen click.
struct Upload {
  let list: AXUIElement
  let role: String
  var row: AXUIElement?
  var icon: AXUIElement?
}

enum Selection {
  case rows(AXUIElement, AXUIElement)
  case children(AXUIElement, AXUIElement)
  case selected(AXUIElement)
  case pick(AXUIElement)
  case focus(AXUIElement)
  case selectAll(AXUIElement, AXUIElement)
}

func upload(
  _ item: AXUIElement, in list: Upload? = nil, parentRole: String = "",
  matches: inout [Upload]
) -> Selection? {
  let role = value(item, kAXRoleAttribute) as? String ?? ""
  var parent = list
  if [kAXListRole, kAXOutlineRole, kAXTableRole, kAXBrowserRole].contains(role) {
    parent = Upload(list: item, role: role)
  } else if role == kAXRowRole {
    parent?.row = item
  } else if parentRole == kAXListRole, role == kAXGroupRole {
    parent?.icon = item
  } else if let list, [kAXTextFieldRole, kAXStaticTextRole, kAXCellRole].contains(role),
    labelled(item, path.lastPathComponent)
      || labelled(item, path.deletingPathExtension().lastPathComponent)
  {
    if let row = list.row {
      if writable(list.list, kAXSelectedRowsAttribute) { return .rows(list.list, row) }
      if writable(row, kAXSelectedAttribute) { return .selected(row) }
    }
    // A column can still expose the filename while list view is opening.
    matches.append(list)
    return nil
  }
  for child in value(item, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
    if let match = upload(child, in: parent, parentRole: role, matches: &matches) { return match }
  }
  return nil
}

// Only select a unique file group directly under a list. Never pick the
// editable filename, the list itself or an action that can open the file.
func iconSelection(_ matches: [Upload], reason: inout String) -> Selection? {
  guard let first = matches.first, let icon = first.icon, matches.allSatisfy({
    guard $0.row == nil, let candidate = $0.icon else { return false }
    return CFEqual(icon, candidate) && CFEqual(first.list, $0.list)
  }) else { return nil }
  if writable(icon, kAXSelectedAttribute) { return .selected(icon) }
  var names: CFArray?
  let status = AXUIElementCopyActionNames(icon, &names)
  guard status == .success || status == .notImplemented || status == .actionUnsupported else {
    stop("Cannot check file actions, AX error \(status.rawValue)")
  }
  let actions = names as? [String] ?? []
  if actions.contains(kAXPickAction) { return .pick(icon) }
  let list = first.list
  if writable(list, kAXSelectedChildrenAttribute) { return .children(list, icon) }

  // Command-2 can leave the browser in column view. Select All is safe
  // only in the column that contains our one file and has keyboard focus.
  reason = "no writable selection or AXPick"
  guard args[1] == "focus" || ["list", "focused", "only file"].contains(args.last) else { return nil }
  guard let children = value(list, kAXChildrenAttribute) as? [AXUIElement],
    children.count == 1, CFEqual(children[0], icon)
  else {
    reason = "file group is not the only child of its list"
    return nil
  }
  guard let focused = value(app, kAXFocusedUIElementAttribute), CFEqual(focused, list) else {
    reason = "the one-file list does not have keyboard focus"
    return writable(list, kAXFocusedAttribute) ? .focus(list) : nil
  }
  guard let bar = value(app, kAXMenuBarAttribute),
    CFGetTypeID(bar) == AXUIElementGetTypeID(),
    let edit = find(bar as! AXUIElement, kAXMenuBarItemRole, where: { labelled($0, "Edit") }),
    let command = find(edit, kAXMenuItemRole, where: { labelled($0, "Select All") }),
    value(command, kAXEnabledAttribute) as? Bool == true
  else {
    reason = "Select All unavailable for the focused one-file list"
    return nil
  }
  return .selectAll(list, command)
}

func writable(_ item: AXUIElement, _ key: String) -> Bool {
  var result = DarwinBoolean(false)
  let status = AXUIElementIsAttributeSettable(item, key as CFString, &result)
  if status == .attributeUnsupported { return false }
  guard status == .success else { stop("Cannot check \(key), AX error \(status.rawValue)") }
  return result.boolValue
}

func selectUpload(_ panel: AXUIElement, selection: String?) -> Never {
  if args.last == "selected" {
    let count = selection.flatMap { $0.hasPrefix("count ") ? $0 : nil } ?? "no match"
    stop("Waiting for selection, \(count)")
  }
  var file = stat()
  guard ["picture.png", "note.txt"].contains(path.lastPathComponent),
    (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == [path.lastPathComponent],
    lstat(path.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG
  else { stop("Expected a single test file") }
  var matches: [Upload] = []
  let row = upload(panel, matches: &matches)
  var reason = "no unique file group"
  guard let target = row ?? iconSelection(matches, reason: &reason) else {
    guard let first = matches.first else { stop("Waiting for \(path.lastPathComponent) in the open panel") }
    if reading, args.count == 5, [kAXListRole, kAXBrowserRole].contains(first.role) {
      FileHandle.standardError.write(Data(("Switching upload view, \(reason)\n").utf8))
      print("columns")
      exit(0)
    }
    stop("Waiting for a selectable file in \(first.role), \(reason)")
  }
  if reading {
    switch target {
    case .focus: print("focus")
    case .selectAll: print("only file")
    default: print(row == nil ? "icon" : "row")
    }
    exit(0)
  }
  if args[1] == "focus" {
    // The view may have switched between the read and this invocation.
    guard case .focus(let list) = target else { exit(0) }
    let result = AXUIElementSetAttributeValue(list, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    guard result == .success || result == .cannotComplete else {
      stop("Cannot focus the file list, AX error \(result.rawValue)")
    }
    exit(0)
  }
  guard args[1] == "select" else { stop("No file selected") }
  let result: AXError
  switch target {
  case .rows(let list, let row):
    result = AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute as CFString, [row] as CFArray)
  case .children(let list, let icon):
    result = AXUIElementSetAttributeValue(list, kAXSelectedChildrenAttribute as CFString, [icon] as CFArray)
  case .selected(let item):
    result = AXUIElementSetAttributeValue(item, kAXSelectedAttribute as CFString, kCFBooleanTrue)
  case .pick(let icon):
    result = AXUIElementPerformAction(icon, kAXPickAction as CFString)
  case .focus:
    stop("The file list lost focus before selection")
  case .selectAll(let list, let command):
    guard args.last == "only file", NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
      let window = value(app, kAXFocusedWindowAttribute), CFEqual(window, panel),
      let focused = value(app, kAXFocusedUIElementAttribute), CFEqual(focused, list)
    else { stop("Lost the one-file list before Select All") }
    result = AXUIElementPerformAction(command, kAXPressAction as CFString)
  }
  // Even a successful action must be confirmed by the open panel delegate.
  guard result == .success || result == .cannotComplete else {
    stop("Cannot select upload, AX error \(result.rawValue)")
  }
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
if prompt == "Send" && !selected { selectUpload(panel, selection: selection) }
if selected && ["focus", "select"].contains(args[1]) { exit(0) }
guard button(panel, prompt) != nil else { stop("Waiting for \(prompt)") }
report("ready", panel, allowing: [prompt, "Cancel"])
