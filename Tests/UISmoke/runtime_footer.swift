import AppKit
import ApplicationServices

// A scroll is a separate invocation. An incomplete read can be retried safely.
let args = CommandLine.arguments
let storage = args.count > 2 && args[2] == "storage"
let capacity = storage && args.count == 4 ? Int64(args[3])!.formatted(.byteCount(style: .file)) : nil
let choiceGB = storage && args.count == 5 && args[3] == "choice" ? Int64(args[4])! : 64
let reading = args.count == 2 || storage
var errors: [String] = []

func unavailable() -> Never {
  for error in errors { print(error) }
  exit(reading ? 75 : 1)
}

func attribute(_ element: AXUIElement, _ key: String, required: Bool = false) -> CFTypeRef? {
  var value: CFTypeRef?
  let status = AXUIElementCopyAttributeValue(element, key as CFString, &value)
  switch status {
  case .success: return value
  case .attributeUnsupported, .noValue:
    if !required && key != kAXRoleAttribute { return nil }
    fallthrough
  default:
    // Read the context directly so a failed role or title cannot recurse.
    func label(_ key: String) -> String {
      var field: CFTypeRef?
      guard AXUIElementCopyAttributeValue(element, key as CFString, &field) == .success,
        let text = field as? String else { return "<unavailable>" }
      return String(reflecting: text)
    }
    errors.append("Unavailable \(key), AX error \(status.rawValue) "
      + "role=\(label(kAXRoleAttribute)) title=\(label(kAXTitleAttribute))")
    return nil
  }
}

// AX positions use the top left of the screen as their origin, in points.
func frame(_ element: AXUIElement) -> [CGFloat]? {
  var point = CGPoint.zero
  var size = CGSize.zero
  guard let position = attribute(element, kAXPositionAttribute, required: true),
    let bounds = attribute(element, kAXSizeAttribute, required: true),
    AXValueGetValue(position as! AXValue, .cgPoint, &point),
    AXValueGetValue(bounds as! AXValue, .cgSize, &size), size.width > 0, size.height > 0
  else { return nil }
  return [point.x, point.y, point.x + size.width, point.y + size.height]
}

let app = AXUIElementCreateApplication(pid_t(args[1])!)
guard let windows = attribute(app, kAXWindowsAttribute, required: true) as? [AXUIElement],
  windows.count == 1, let window = frame(windows[0])
else { unavailable() }
var layout = ["window": window]
var bar: AXUIElement?

func visit(_ element: AXUIElement) {
  let role = attribute(element, kAXRoleAttribute) as? String
  if storage {
    func labels() -> [String] {
      [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap {
        attribute(element, $0) as? String
      }
    }
    if role == kAXPopUpButtonRole || role == kAXMenuButtonRole {
      // Count every menu, even a disabled one or one without a readable label.
      guard let rect = frame(element) else { unavailable() }
      layout["menu-\(layout.count)"] = rect
      let total = (choiceGB * 1_000_000_000).formatted(.byteCount(style: .file))
      if labels().contains(choiceGB == 64 ? "\(total) (Suggested)" : total),
        attribute(element, kAXEnabledAttribute, required: true) as? Bool == true
      {
        layout["picker"] = rect
      }
    } else if let capacity, role == kAXStaticTextRole || role == kAXGroupRole {
      // LabeledContent can expose its label and value together or separately.
      let text = labels()
      if text.contains(where: { $0.contains("Saved with this instance") }) {
        layout["images"] = frame(element)
      }
      if text.contains(where: { $0.contains(capacity) }) {
        layout["capacity"] = frame(element)
      }
      if text.contains(where: {
        $0 == "Unavailable" || ($0.contains("Storage for apps and data") && $0.contains("Unavailable"))
      }) {
        layout["unreadable"] = frame(element)
      }
    }
  }
  // Only the footer Text views have identifiers we need. A scroll needs none.
  if reading, role == kAXStaticTextRole,
    let id = attribute(element, kAXIdentifierAttribute) as? String,
    id.hasPrefix("runtime-footer-")
  {
    guard let rect = frame(element) else { unavailable() }
    layout[String(id.dropFirst("runtime-footer-".count))] = rect
  }
  // The sidebar is also a scroll area. Only the detail pane spans the midpoint.
  if role == kAXScrollAreaRole, let pane = frame(element) {
    let middle = (window[0] + window[2]) / 2
    if pane[0] < middle, pane[2] > middle,
      let scroll = attribute(element, kAXVerticalScrollBarAttribute, required: true)
    {
      bar = (scroll as! AXUIElement)
      layout["pane"] = pane
    }
  }
  for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { visit(child) }
}

visit(windows[0])
guard let scrollBar = bar else { unavailable() }
if reading {
  guard let position = attribute(scrollBar, kAXValueAttribute, required: true) as? NSNumber
  else { unavailable() }
  layout["scroll"] = [CGFloat(position.doubleValue)]
  // The Mac group includes CPU and memory advice only when present.
  // Withhold its required first paragraph until we can prove what's absent.
  if !errors.isEmpty { layout.removeValue(forKey: "mac") }
  let json = String(decoding: try JSONEncoder().encode(layout), as: UTF8.self)
  if !errors.isEmpty {
    errors.append("Partial \(json)")
    unavailable()
  }
  print(json)
} else {
  let position = NSNumber(value: Double(args[2])!)
  guard AXUIElementSetAttributeValue(scrollBar, kAXValueAttribute as CFString, position) == .success
  else { fatalError("Could not scroll Android Runtime") }
}
