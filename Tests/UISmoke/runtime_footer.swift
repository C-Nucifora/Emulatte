import AppKit
import ApplicationServices

// A scroll is a separate invocation. An incomplete read can be retried safely.
let args = CommandLine.arguments
let reading = args.count == 2
func unavailable() -> Never { exit(reading ? 75 : 1) }

func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
  var value: CFTypeRef?
  switch AXUIElementCopyAttributeValue(element, key as CFString, &value) {
  case .success: return value
  case .attributeUnsupported, .noValue: return nil
  default: unavailable()
  }
}

// AX positions use the top left of the screen as their origin, in points.
func frame(_ element: AXUIElement) -> [CGFloat] {
  var point = CGPoint.zero
  var size = CGSize.zero
  guard let position = attribute(element, kAXPositionAttribute),
    let bounds = attribute(element, kAXSizeAttribute),
    AXValueGetValue(position as! AXValue, .cgPoint, &point),
    AXValueGetValue(bounds as! AXValue, .cgSize, &size), size.width > 0, size.height > 0
  else { unavailable() }
  return [point.x, point.y, point.x + size.width, point.y + size.height]
}

let app = AXUIElementCreateApplication(pid_t(args[1])!)
guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement], windows.count == 1
else { unavailable() }
let window = frame(windows[0])
var layout = ["window": window]
var bar: AXUIElement?

func visit(_ element: AXUIElement) {
  if let id = attribute(element, kAXIdentifierAttribute) as? String,
    id.hasPrefix("runtime-footer-")
  {
    layout[String(id.dropFirst("runtime-footer-".count))] = frame(element)
  }
  // The sidebar is also a scroll area. Only the detail pane spans the midpoint.
  if attribute(element, kAXRoleAttribute) as? String == kAXScrollAreaRole,
    let scroll = attribute(element, kAXVerticalScrollBarAttribute)
  {
    let pane = frame(element)
    let middle = (window[0] + window[2]) / 2
    if pane[0] < middle, pane[2] > middle {
      bar = (scroll as! AXUIElement)
      layout["pane"] = pane
    }
  }
  for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { visit(child) }
}

visit(windows[0])
guard let scrollBar = bar else { unavailable() }
if reading {
  guard let position = attribute(scrollBar, kAXValueAttribute) as? NSNumber else { unavailable() }
  layout["scroll"] = [CGFloat(position.doubleValue)]
  print(String(decoding: try JSONEncoder().encode(layout), as: UTF8.self))
} else {
  let position = NSNumber(value: Double(args[2])!)
  guard AXUIElementSetAttributeValue(scrollBar, kAXValueAttribute as CFString, position) == .success
  else { fatalError("Could not scroll Android Runtime") }
}
