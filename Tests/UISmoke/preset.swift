import AppKit
import ApplicationServices

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(1)
}

// AX exposes the nested items even when the menus are closed. Press just
// the named preset so opening a second menu cannot dismiss the first.
func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
  var value: CFTypeRef?
  AXUIElementCopyAttributeValue(element, key as CFString, &value)
  return value
}

func child(_ element: AXUIElement, named name: String) -> AXUIElement {
  let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
  guard let match = children.first(where: { attribute($0, kAXTitleAttribute) as? String == name })
  else {
    let titles = children.compactMap { attribute($0, kAXTitleAttribute) as? String }
    fail("Missing \(name) in \(titles)")
  }
  return match
}

func submenu(_ item: AXUIElement) -> AXUIElement {
  guard let children = attribute(item, kAXChildrenAttribute) as? [AXUIElement],
    let menu = children.first(where: { attribute($0, kAXRoleAttribute) as? String == kAXMenuRole })
  else { fail("No submenu for \(String(describing: attribute(item, kAXTitleAttribute)))") }
  return menu
}

let environment = ProcessInfo.processInfo.environment
let args = CommandLine.arguments
guard environment["GITHUB_ACTIONS"] == "true", environment["RUNNER_ENVIRONMENT"] == "github-hosted",
  args.count == 3, let pid = pid_t(args[1]),
  NSRunningApplication(processIdentifier: pid)?.isActive == true,
  let bar = attribute(AXUIElementCreateApplication(pid), kAXMenuBarAttribute)
else { fail("Expected an active launcher on the hosted Mac") }
let window = child(bar as! AXUIElement, named: "Window")
let size = child(submenu(window), named: "Size")
let preset = child(submenu(size), named: args[2])
guard AXUIElementPerformAction(preset, kAXPressAction as CFString) == .success
else { fail("Could not choose \(args[2])") }
