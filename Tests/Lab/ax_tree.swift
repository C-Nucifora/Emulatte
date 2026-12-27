import ApplicationServices
import Foundation

// Prints the links and tables of an accessibility window, as another app sees them.
// Usage: ax_tree PID TITLE

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(1)
}

func read(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
  var value: CFTypeRef?
  let status = AXUIElementCopyAttributeValue(element, key as CFString, &value)
  if status == .apiDisabled { fail("Allow this terminal under Privacy & Security > Accessibility") }
  return status == .success ? value : nil
}

func elements(_ element: AXUIElement, _ key: String) -> [AXUIElement] {
  read(element, key) as? [AXUIElement] ?? []
}

func string(_ element: AXUIElement, _ key: String) -> String {
  read(element, key) as? String ?? ""
}

func text(_ element: AXUIElement) -> String {
  [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
    .map { string(element, $0) }.first { !$0.isEmpty } ?? ""
}

let args = CommandLine.arguments
guard args.count == 3, let pid = pid_t(args[1]) else { fail("Usage: ax_tree PID TITLE") }
let app = AXUIElementCreateApplication(pid)
var found: AXUIElement?
for _ in 0..<300 {
  found = elements(app, kAXWindowsAttribute).first { string($0, kAXTitleAttribute) == args[2] }
  if found != nil { break }
  usleep(200_000)
}
guard let window = found else { fail("The window did not show the snapshot") }

var pending = [window]
var count = 0
while let element = pending.popLast() {
  count += 1
  let inside = elements(element, kAXChildrenAttribute)
  switch string(element, kAXRoleAttribute) {
  case "AXTable":
    let rows = elements(element, kAXRowsAttribute)
    let last = rows.last.map { elements($0, kAXChildrenAttribute).map(text) } ?? []
    print("table: \(rows.count) rows, the last one has \(last)")
  case "AXLink":
    let length = read(element, kAXParentAttribute).map { string($0 as! AXUIElement, kAXValueAttribute) }
    print("link: \"\(text(element))\" in a text of \(length?.utf16.count ?? 0) characters")
  default: break
  }
  pending.append(contentsOf: inside.reversed())
}
print("elements: \(count)")
