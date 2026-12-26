import AppKit

/// Keep the guest hierarchy for hit testing and ordinary traversal. AXRows
/// and AXColumns give two views of the same items, including spanning cells.
@MainActor
final class TableLayout {
  struct Cell {
    let element: AndroidElement
    let rows: NSRange
    let columns: NSRange
  }

  weak var owner: AndroidElement?
  private(set) var cells: [Cell] = []
  private(set) var rows: [TableAxis] = []
  private(set) var columns: [TableAxis] = []

  func update(_ table: ElementState) {
    owner = table.proxy
    let previousCells = cells
    cells = []
    var pending = Array(table.children.reversed())
    while let item = pending.popLast() {
      let row = item.accessibilityRowIndexRange()
      var column = item.accessibilityColumnIndexRange()
      if row.length > 0 {
        if table.node?.role == .list && item.state.node?.column == nil {
          column = NSRange(location: 0, length: 1)
        }
        cells.append(Cell(element: item, rows: row, columns: column))
      }
      if item.state.node?.role != .grid && item.state.node?.role != .list {
        pending.append(contentsOf: item.state.children.reversed())
      }
    }

    // Counts and spans can be much larger than the visible snapshot. Only
    // allocate elements for indices at which an item actually starts.
    rows = axes(rows, role: .row, previousCells: previousCells, dimension: \.rows)
    columns = axes(columns, role: .column, previousCells: previousCells, dimension: \.columns)
  }

  private struct Membership: Hashable {
    let cell: ObjectIdentifier
    let positions: Range<Int>
  }

  private func axes(
    _ old: [TableAxis], role: NSAccessibility.Role, previousCells: [Cell],
    dimension: KeyPath<Cell, NSRange>
  ) -> [TableAxis] {
    func members(_ items: [Cell]) -> Set<Membership> {
      Set(items.compactMap { item in
        let range = item[keyPath: dimension]
        guard range.length > 0 else { return nil }
        return Membership(cell: ObjectIdentifier(item.element), positions: range.location..<range.upperBound)
      })
    }

    // VoiceOver may retain an axis across snapshots. Invalidate it before
    // another cell can take the same position, including inside a span.
    let current = members(cells)
    let changes = current.symmetricDifference(members(previousCells))
    guard !changes.isEmpty else { return old }
    let changed = RangeSet(changes.map(\.positions))
    var previous = Dictionary(uniqueKeysWithValues: old.map { ($0.position, $0) })
    let indices = Set(current.map(\.positions.lowerBound))
    let result = indices.sorted().map { index in
      if !changed.contains(index), let axis = previous.removeValue(forKey: index) { return axis }
      return TableAxis(table: self, role: role, position: index)
    }
    for removed in previous.values { removed.table = nil }
    return result
  }

  func cell(column: Int, row: Int) -> AndroidElement? {
    cells.first { $0.rows.contains(row) && $0.columns.contains(column) }?.element
  }
}

final class TableAxis: NSAccessibilityElement {
  fileprivate weak var table: TableLayout?
  fileprivate let position: Int
  private let role: NSAccessibility.Role

  init(table: TableLayout, role: NSAccessibility.Role, position: Int) {
    self.table = table
    self.role = role
    self.position = position
    super.init()
  }

  override func isAccessibilityElement() -> Bool { table != nil }
  override func accessibilityIndex() -> Int { position }
  override func accessibilityRole() -> NSAccessibility.Role? { role }

  private var owner: AndroidElement? {
    guard Thread.isMainThread, let table else { return nil }
    return MainActor.assumeIsolated { CallbackResult(value: table.owner) }.value
  }

  override func accessibilityParent() -> Any? { owner }
  override func accessibilityWindow() -> Any? { owner?.accessibilityWindow() }
  override func accessibilityTopLevelUIElement() -> Any? { accessibilityWindow() }

  private var items: [AndroidElement] {
    guard Thread.isMainThread, let table else { return [] }
    let isRow = role == .row
    let index = position
    return MainActor.assumeIsolated {
      let matches = table.cells.filter { (isRow ? $0.rows : $0.columns).contains(index) }
      let ordered = matches.sorted {
        isRow ? $0.columns.location < $1.columns.location : $0.rows.location < $1.rows.location
      }
      return CallbackResult(value: ordered.map(\.element))
    }.value
  }

  override func accessibilityChildren() -> [Any]? { items }

  override func accessibilityFrame() -> NSRect {
    var bounds = NSRect.null
    for item in items {
      let frame = item.accessibilityFrame()
      if !frame.isEmpty { bounds = bounds.union(frame) }
    }
    return bounds.isNull ? .zero : bounds
  }
}
