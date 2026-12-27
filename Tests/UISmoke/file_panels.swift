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
  let row: AXUIElement?
  let role: String
}

func upload(_ item: AXUIElement, in list: Upload? = nil, fallback: inout Upload?)
  -> (row: AXUIElement, list: AXUIElement?)?
{
  let role = value(item, kAXRoleAttribute) as? String ?? ""
  var parent = list
  if [kAXListRole, kAXOutlineRole, kAXTableRole, kAXBrowserRole].contains(role) {
    parent = Upload(list: item, row: nil, role: role)
  } else if let list, role == kAXRowRole {
    parent = Upload(list: list.list, row: item, role: list.role)
  } else if let list, [kAXTextFieldRole, kAXStaticTextRole, kAXCellRole].contains(role),
    labelled(item, path.lastPathComponent)
      || labelled(item, path.deletingPathExtension().lastPathComponent)
  {
    if let row = list.row {
      if writable(list.list, kAXSelectedRowsAttribute) { return (row, list.list) }
      if writable(row, kAXSelectedAttribute) { return (row, nil) }
    }
    // A column can still expose the filename while the list is opening.
    // Keep looking for a writable row before asking for another view.
    fallback = fallback ?? list
    return nil
  }
  for child in value(item, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
    if let match = upload(child, in: parent, fallback: &fallback) { return match }
  }
  return nil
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
  var fallback: Upload?
  guard let target = upload(panel, fallback: &fallback) else {
    guard let fallback else { stop("Waiting for \(path.lastPathComponent) in the open panel") }
    if reading, args.count == 5, [kAXListRole, kAXBrowserRole].contains(fallback.role) {
      print("columns")
      exit(0)
    }
    let reason = fallback.row == nil ? "no row" : "read-only row"
    stop("Waiting for a writable upload row in \(fallback.role), \(reason)")
  }
  if reading {
    print("row")
    exit(0)
  }
  guard args[1] == "select" else { stop("No file selected") }
  let result: AXError
  if let list = target.list {
    result = AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute as CFString, [target.row] as CFArray)
  } else {
    result = AXUIElementSetAttributeValue(target.row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
  }
  // Even a successful setter must be confirmed by the open panel delegate.
  guard result == .success || result == .cannotComplete else {
    stop("Cannot select upload row, AX error \(result.rawValue)")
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
if selected && args[1] == "select" { exit(0) }
guard button(panel, prompt) != nil else { stop("Waiting for \(prompt)") }
report("ready", panel, allowing: [prompt, "Cancel"])
