import AppKit
import PlayerCore

/// Keep the guest hierarchy for hit testing and ordinary traversal. AXRows
/// and AXColumns give two views of the same items, including spanning cells.
@MainActor
final class TableLayout {
  struct Cell {
    let element: AndroidElement
    let rows: NSRange
    let columns: NSRange
  }

  /// Finds the cells of one row or column. Reading every row of a long table would otherwise
  /// look at every cell each time.
  private struct Lookup {
    private var single: [Int: [Int]] = [:]
    private var spanning: [Int] = []

    init(_ ranges: [NSRange]) {
      for (cell, range) in ranges.enumerated() where range.length > 0 {
        if range.length == 1 {
          single[range.location, default: []].append(cell)
        } else {
          spanning.append(cell)
        }
      }
    }

    /// Offsets into the ranges, in their order.
    func cells(at position: Int, in ranges: (Int) -> NSRange) -> [Int] {
      let wide = spanning.filter { ranges($0).contains(position) }
      let own = single[position] ?? []
      return wide.isEmpty ? own : (own + wide).sorted()
    }
  }

  weak var owner: AndroidElement?
  private(set) var cells: [Cell] = []
  private var rowLookup: Lookup?
  private var columnLookup: Lookup?
  private var headers: [AndroidElement] = []
  private var headersByID: [Int: AndroidElement] = [:]

  func headers(on axis: GuestAccessibilityNode.Header) -> [AndroidElement]? {
    let matches = headers.filter { $0.state.node?.header == axis }
    return matches.isEmpty ? nil : matches
  }

  func header(for cell: GuestAccessibilityNode, on axis: GuestAccessibilityNode.Header) -> AndroidElement? {
    let id = axis == .row ? cell.rowHeader : cell.columnHeader
    guard cell.header == nil, let id, id != cell.id, let title = headersByID[id],
      title.state.node?.header == axis else { return nil }
    return title
  }

  // Most tables are never queried. Don't expand a spanning cell into up to
  // 12,000 AppKit objects until a client asks for the corresponding axis.
  private(set) var cachedRows: [TableAxis]?
  private(set) var cachedColumns: [TableAxis]?

  var rows: [TableAxis]? {
    if cachedRows == nil {
      cachedRows = axes([], role: .row, previousCells: [], dimension: \.rows)
    }
    return cachedRows
  }

  var columns: [TableAxis]? {
    if cachedColumns == nil {
      cachedColumns = axes([], role: .column, previousCells: [], dimension: \.columns)
    }
    return cachedColumns
  }

  private(set) var rowCount = 0
  private(set) var columnCount = 0

  func update(_ table: ElementState) {
    owner = table.proxy
    let previousCells = cells
    cells = []
    rowLookup = nil
    columnLookup = nil
    headers = []
    headersByID = [:]
    var pending = Array(table.children.reversed())
    while let item = pending.popLast() {
      if item.state.node?.header != nil {
        headers.append(item)
        headersByID[item.state.id] = item
      }
      let row = item.accessibilityRowIndexRange()
      let column = item.accessibilityColumnIndexRange()
      if row.length > 0 || column.length > 0 {
        cells.append(Cell(element: item, rows: row, columns: column))
      }
      if item.state.node?.role != .grid && item.state.node?.role != .list {
        pending.append(contentsOf: item.state.children.reversed())
      }
    }

    // The guest can omit totals or send only a sparse part of the table.
    // Keep larger totals and cover every position we can actually address.
    rowCount = extent(table.node?.rows, dimension: \.rows)
    columnCount = extent(table.node?.columns, dimension: \.columns)
    // Refresh axes that VoiceOver may already hold, preserving unchanged objects.
    if let rows = cachedRows {
      cachedRows = axes(rows, role: .row, previousCells: previousCells, dimension: \.rows)
    }
    if let columns = cachedColumns {
      cachedColumns = axes(columns, role: .column, previousCells: previousCells, dimension: \.columns)
    }
  }

  private func extent(_ total: Int?, dimension: KeyPath<Cell, NSRange>) -> Int {
    cells.reduce(max(0, total ?? 0)) { count, cell in
      let range = cell[keyPath: dimension]
      return range.length > 0 ? max(count, range.upperBound) : count
    }
  }

  private struct Membership: Hashable {
    let cell: ObjectIdentifier
    let positions: Range<Int>
  }

  private func axes(
    _ old: [TableAxis], role: NSAccessibility.Role, previousCells: [Cell],
    dimension: KeyPath<Cell, NSRange>
  ) -> [TableAxis]? {
    func members(_ items: [Cell]) -> Set<Membership> {
      Set(items.compactMap { item in
        let range = item[keyPath: dimension]
        guard range.length > 0 else { return nil }
        return Membership(
          cell: ObjectIdentifier(item.element), positions: range.location..<range.upperBound)
      })
    }

    // VoiceOver may retain an axis across snapshots. Invalidate it before
    // another cell can take the same position, including inside a span.
    let current = members(cells)
    let changes = current.symmetricDifference(members(previousCells))
    guard !changes.isEmpty else { return old }
    // A single span can cover far more positions than a snapshot has nodes.
    // Keep large spans searchable without allocating an object per index.
    let occupied = RangeSet(current.map(\.positions))
    let count = occupied.ranges.reduce(0) { $0 + $1.count }
    guard count <= GuestAccessibilitySnapshot.nodeLimit else {
      for axis in old { axis.table = nil }
      return nil
    }

    let changed = RangeSet(changes.map(\.positions))
    var previous = Dictionary(uniqueKeysWithValues: old.map { ($0.position, $0) })
    let result = occupied.ranges.joined().map { index in
      if !changed.contains(index), let axis = previous.removeValue(forKey: index) { return axis }
      return TableAxis(table: self, role: role, position: index)
    }
    for removed in previous.values { removed.table = nil }
    return result
  }

  func row(_ position: Int) -> [Cell] {
    let lookup = rowLookup ?? Lookup(cells.map(\.rows))
    rowLookup = lookup
    return lookup.cells(at: position) { cells[$0].rows }.map { cells[$0] }
  }

  func column(_ position: Int) -> [Cell] {
    let lookup = columnLookup ?? Lookup(cells.map(\.columns))
    columnLookup = lookup
    return lookup.cells(at: position) { cells[$0].columns }.map { cells[$0] }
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
      let matches = isRow ? table.row(index) : table.column(index)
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
