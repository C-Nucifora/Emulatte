import AppLaunchers
import Testing

@Suite("Application grid navigation")
struct AppGridNavigationTests {
  @Test(arguments: [("K", "\u{212A}"), ("Café", "Cafe\u{301}")])
  func movesBetweenActivitiesWithEquivalentSpellings(first: String, second: String) {
    let left = LauncherComponent(package: "org.notes", activity: first)
    let right = LauncherComponent(package: "org.notes", activity: second)
    let grid = AppGridNavigation(sections: [[left, right]], columns: 2)
    #expect(grid.neighbor(of: left, toward: .right) == right)
    #expect(grid.neighbor(of: right, toward: .left) == left)
    #expect(grid.neighbor(of: right, toward: .right) == nil)
    #expect(grid.neighbor(of: left, toward: .left) == nil)
  }

  @Test func movesAcrossColumnsAndShortRowsWithoutWrapping() {
    let grid = AppGridNavigation(sections: [["a", "b", "c", "d"], ["e", "f"]], columns: 3)
    #expect(grid.neighbor(of: "b", toward: .left) == "a")
    #expect(grid.neighbor(of: "b", toward: .right) == "c")
    #expect(grid.neighbor(of: "c", toward: .right) == nil)
    #expect(grid.neighbor(of: "c", toward: .down) == "d")
    #expect(grid.neighbor(of: "d", toward: .down) == "e")
    #expect(grid.neighbor(of: "f", toward: .up) == "d")
    #expect(grid.neighbor(of: "f", toward: .down) == nil)
    #expect(grid.neighbor(of: "removed", toward: .left) == nil)
  }

  @Test func respectsNewColumnsAndCategoriesAfterFiltering() {
    let grid = AppGridNavigation(sections: [["a"], [], ["d", "e", "f"]], columns: 2)
    #expect(grid.neighbor(of: "a", toward: .down) == "d")
    #expect(grid.neighbor(of: "e", toward: .up) == "a")
    #expect(grid.neighbor(of: "e", toward: .down) == "f")
    #expect(grid.neighbor(of: "d", toward: .left) == nil)
  }
}
