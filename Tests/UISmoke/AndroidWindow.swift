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

  let grid = node(2)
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

  let word = CFRange(location: 15, length: 5)
  // Flip this check when the guest supplies complete character geometry.
  let bounds = attribute(text, kAXBoundsForRangeParameterizedAttribute, parameter: parameter(word))
  let links = children(text)
  guard links.count == 1, let link = links.first,
    let enabled = attribute(link, kAXEnabledAttribute, required: true) as? Bool
  else { unavailable(["Expected one inline link, found \(links.count)"]) }
  let field = node(8)
  let result: [String: Any] = [
    "table": string(grid, kAXRoleAttribute), "headers": headerIDs(grid),
    "rowTitle": string(node(3), kAXTitleAttribute), "columnTitle": string(node(4), kAXDescriptionAttribute),
    "cells": [1, 2, 3].map { cell(column: $0, row: 2) },
    "text": string(text, kAXValueAttribute), "word": slice(word), "boundsUnsupported": bounds == nil,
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
