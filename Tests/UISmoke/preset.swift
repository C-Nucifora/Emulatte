import AppKit
import ApplicationServices

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(1)
}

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

func open(_ item: AXUIElement) -> AXUIElement {
  // Opening the submenu makes AppKit validate its items for the current window.
  AXUIElementSetMessagingTimeout(item, 0.5)
  let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
  guard result == .success || result == .cannotComplete else {
    fail("Opening the menu failed with \(result.rawValue)")
  }
  guard let children = attribute(item, kAXChildrenAttribute) as? [AXUIElement],
    let menu = children.first(where: { attribute($0, kAXRoleAttribute) as? String == kAXMenuRole })
  else { fail("No submenu for \(String(describing: attribute(item, kAXTitleAttribute)))") }
  return menu
}

let environment = ProcessInfo.processInfo.environment
let args = CommandLine.arguments
guard environment["GITHUB_ACTIONS"] == "true", environment["RUNNER_ENVIRONMENT"] == "github-hosted",
  args.count == 2 || args.count == 3, let pid = pid_t(args[1]),
  NSRunningApplication(processIdentifier: pid)?.isActive == true,
  let bar = attribute(AXUIElementCreateApplication(pid), kAXMenuBarAttribute)
else { fail("Expected an active launcher on the hosted Mac") }
let view = open(child(bar as! AXUIElement, named: "View"))
let size = child(view, named: "Size")
guard attribute(size, kAXEnabledAttribute) as? Bool == true else { fail("Size is disabled") }
let menu = open(size)
if args.count == 3 {
  let preset = child(menu, named: args[2])
  guard AXUIElementPerformAction(preset, kAXPressAction as CFString) == .success
  else { fail("Could not choose \(args[2])") }
} else {
  var states: [String: String] = [:]
  for item in attribute(menu, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
    guard let title = attribute(item, kAXTitleAttribute) as? String,
      let enabled = attribute(item, kAXEnabledAttribute) as? Bool else { continue }
    let mark = attribute(item, "AXMenuItemMarkChar") as? String ?? ""
    states[title] = (enabled ? "enabled" : "disabled") + (mark.isEmpty ? " off" : " on")
  }
  AXUIElementPerformAction(menu, kAXCancelAction as CFString)
  AXUIElementPerformAction(view, kAXCancelAction as CFString)
  print(String(decoding: try JSONSerialization.data(withJSONObject: states), as: UTF8.self))
}
