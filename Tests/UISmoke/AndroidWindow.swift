import AppKit
import ApplicationServices

/// Read the probe just like any other app. A missing snapshot is a transient
/// observation. Never retry an AX call or apply another snapshot here.
func readAndroidWindow(_ pid: pid_t, sequence: String) throws {
  let window = appWindow(pid, title: "Android snapshot \(sequence)")
  if sequence == "0" {
    print("ready")
    return
  }

  func node(_ id: Int) -> AXUIElement {
    guard let item = find([window], matching: {
      attribute($0, kAXIdentifierAttribute) as? String == "android-\(id)"
    }) else { unavailable(["Missing Android node \(id)"]) }
    return item
  }

  func string(_ item: AXUIElement, _ key: String) -> String {
    guard let value = attribute(item, key, required: true) as? String else {
      unavailable(["Expected string for \(key)"])
    }
    return value
  }

  func number(_ item: AXUIElement, _ key: String) -> Int {
    guard let value = attribute(item, key, required: true) as? Int else {
      unavailable(["Expected integer for \(key)"])
    }
    return value
  }

  func related(_ item: AXUIElement, _ key: String) -> AXUIElement {
    guard let value = attribute(item, key, required: true), CFGetTypeID(value) == AXUIElementGetTypeID()
    else { unavailable(["Expected element for \(key)"]) }
    return value as! AXUIElement
  }

  func rectangle(_ item: AXUIElement) -> CGRect {
    guard let rect = frame(item) else { unavailable(["Missing frame for \(describeElement(item))"]) }
    return rect
  }

  func coordinates(_ rect: CGRect) -> [CGFloat] {
    [rect.minX, rect.minY, rect.width, rect.height]
  }

  func range(_ item: AXUIElement, _ key: String, at index: Int? = nil) -> CFRange {
    let value = attribute(item, key, required: true, parameter: index.map { NSNumber(value: $0) })
    var result = CFRange(location: 0, length: 0)
    guard let value, CFGetTypeID(value) == AXValueGetTypeID(),
      AXValueGetValue(value as! AXValue, .cfRange, &result)
    else { unavailable(["Expected range for \(key)"]) }
    return result
  }

  func headers(_ item: AXUIElement, _ key: String) -> [String] {
    guard let value = attribute(item, key) else { return [] }
    guard let elements = value as? [AXUIElement] else { unavailable(["Expected elements for \(key)"]) }
    return elements.map { string($0, kAXIdentifierAttribute) }
  }

  let root = node(1)
  let picture = rectangle(related(root, kAXParentAttribute))
  let grid = node(2)

  func axes(_ key: String) -> [[String: Any]] {
    guard let items = attribute(grid, key, required: true) as? [AXUIElement] else {
      unavailable(["Expected table elements for \(key)"])
    }
    return items.map { item in
      [
        "role": string(item, kAXRoleAttribute), "index": number(item, kAXIndexAttribute),
        "children": children(item).map { string($0, kAXIdentifierAttribute) },
        "frame": coordinates(rectangle(item)),
      ]
    }
  }

  func headerIDs(_ item: AXUIElement) -> [[String]] {
    [headers(item, kAXRowHeaderUIElementsAttribute), headers(item, kAXColumnHeaderUIElementsAttribute)]
  }

  func cell(column: Int, row: Int) -> [String: Any] {
    guard let value = attribute(
      grid, kAXCellForColumnAndRowParameterizedAttribute, required: true, parameter: [column, row] as NSArray),
      CFGetTypeID(value) == AXUIElementGetTypeID()
    else { unavailable(["Expected cell at column \(column), row \(row)"]) }
    let item = value as! AXUIElement
    let rows = range(item, kAXRowIndexRangeAttribute)
    let columns = range(item, kAXColumnIndexRangeAttribute)
    return [
      "id": string(item, kAXIdentifierAttribute), "role": string(item, kAXRoleAttribute),
      "label": string(item, kAXDescriptionAttribute), "description": string(item, kAXRoleDescriptionAttribute),
      "row": [rows.location, rows.length], "column": [columns.location, columns.length],
      "headers": headerIDs(item),
    ]
  }

  let text = node(7)
  func parameter(_ range: CFRange) -> AXValue {
    var copy = range
    guard let value = AXValueCreate(.cfRange, &copy) else { fail("Cannot encode AX range") }
    return value
  }

  func slice(_ range: CFRange) -> String {
    guard let value = attribute(
      text, kAXStringForRangeParameterizedAttribute, required: true, parameter: parameter(range)) as? String
    else { unavailable(["Expected string for range \(range)"]) }
    return value
  }

  func piece(_ range: CFRange) -> [String: Any] {
    ["range": [range.location, range.length], "text": slice(range)]
  }

  // A known range tests slicing. Finding the next word is up to VoiceOver.
  let word = CFRange(location: 15, length: 5)
  // Flip this check when the guest supplies complete character geometry.
  let bounds = attribute(text, kAXBoundsForRangeParameterizedAttribute, parameter: parameter(word))
  let links = children(text)
  guard links.count == 1, let link = links.first,
    let enabled = attribute(link, kAXEnabledAttribute, required: true) as? Bool
  else { unavailable(["Expected one inline link, found \(links.count)"]) }
  let count = number(text, kAXNumberOfCharactersAttribute)
  guard let attributed = attribute(
    text, kAXAttributedStringForRangeParameterizedAttribute, required: true,
    parameter: parameter(CFRange(location: 0, length: count))) as? NSAttributedString
  else { unavailable(["Expected attributed Android text"]) }
  var linkRanges: [[Int]] = []
  attributed.enumerateAttribute(
    NSAttributedString.Key("AXLink"), in: NSRange(location: 0, length: attributed.length)
  ) { value, range, _ in
    guard let value else { return }
    guard CFEqual(value as AnyObject, link) else { fail("AXLink does not refer to the inline link") }
    linkRanges.append([range.location, range.length])
  }

  let field = node(8)
  let app = AXUIElementCreateApplication(pid)
  let focused = related(app, kAXFocusedUIElementAttribute)
  // Hit the centre of the spanning cell using only the picture and guest coordinates.
  var hit: AXUIElement?
  let status = AXUIElementCopyElementAtPosition(
    app, Float(picture.midX), Float(picture.minY + picture.height * 90 / 320), &hit)
  guard status == .success, let hit else { unavailable(["Hit test failed with \(status.rawValue)"]) }

  let result: [String: Any] = [
    "picture": coordinates(picture),
    "frames": (1...8).map { coordinates(rectangle(node($0))) },
    "focused": string(focused, kAXIdentifierAttribute), "hit": string(hit, kAXIdentifierAttribute),
    "rows": axes(kAXRowsAttribute), "columns": axes(kAXColumnsAttribute),
    "rowCount": number(grid, kAXRowCountAttribute), "columnCount": number(grid, kAXColumnCountAttribute),
    "table": string(grid, kAXRoleAttribute), "headers": headerIDs(grid),
    "rowTitle": string(node(3), kAXTitleAttribute), "columnTitle": string(node(4), kAXDescriptionAttribute),
    "cells": [1, 2, 3].map { cell(column: $0, row: 2) },
    "attributedText": attributed.string, "linkRanges": linkRanges, "characterCount": count,
    "linkFrame": coordinates(rectangle(link)),
    "text": string(text, kAXValueAttribute), "word": slice(word), "noRangeBounds": bounds == nil,
    "characters": [5, 7, 9].map { piece(range(text, kAXRangeForIndexParameterizedAttribute, at: $0)) },
    "lines": [0, 1, 2].map { piece(range(text, kAXRangeForLineParameterizedAttribute, at: $0)) },
    "lineNumbers": [9, 10, 21].map { index -> Int in
      guard let number = attribute(
        text, kAXLineForIndexParameterizedAttribute, required: true, parameter: NSNumber(value: index)) as? Int
      else { unavailable(["Expected line number for \(index)"]) }
      return number
    },
    "link": ["role": string(link, kAXRoleAttribute), "title": string(link, kAXTitleAttribute),
             "enabled": enabled] as [String: Any],
    "field": ["role": string(field, kAXRoleAttribute), "label": string(field, kAXDescriptionAttribute),
              "value": string(field, kAXValueAttribute), "help": string(field, kAXHelpAttribute),
              "description": string(field, kAXRoleDescriptionAttribute)],
  ]
  print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
}
