/// Each category starts a new row, even when the preceding row has room.
package struct AppGridNavigation {
  package enum Direction { case left, right, up, down }
  private let rows: [[String]]

  package init(sections: [[String]], columns: Int) {
    rows = sections.flatMap { section in
      stride(from: 0, to: section.count, by: columns).map {
        Array(section[$0...].prefix(columns))
      }
    }
  }

  package func neighbor(of id: String, toward direction: Direction) -> String? {
    guard let row = rows.firstIndex(where: { $0.contains(id) }),
      let column = rows[row].firstIndex(of: id)
    else { return nil }
    switch direction {
    case .left: return column > 0 ? rows[row][column - 1] : nil
    case .right: return column + 1 < rows[row].count ? rows[row][column + 1] : nil
    case .up, .down:
      let next = row + (direction == .up ? -1 : 1)
      guard rows.indices.contains(next) else { return nil }
      return rows[next][min(column, rows[next].count - 1)]
    }
  }
}
