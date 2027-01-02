#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import Testing

@testable import PlayerWindows

@Suite("Display geometry")
struct WindowGeometryTests {
  private let visible = CGRect(x: -1200, y: 20, width: 1200, height: 830)

  @Test func zoomFitsPortraitAndLandscapeBelowTitleBar() {
    let portrait = WindowGeometry.fit(
      CGSize(width: 900, height: 1600), in: visible, titleHeight: 30)
    #expect(portrait == CGRect(x: -825, y: 20, width: 450, height: 830))
    let landscape = WindowGeometry.fit(
      CGSize(width: 2400, height: 1200), in: visible, titleHeight: 30)
    #expect(landscape == CGRect(x: -1200, y: 120, width: 1200, height: 630))
  }

  @Test func fitLeavesTheVisibleFrameAloneWithoutUsableContent() {
    for pixels in [
      CGSize(width: 0, height: 800), CGSize(width: 400, height: 0),
      CGSize(width: 1, height: 2000), CGSize(width: 4800, height: 1),
      CGSize(width: CGFloat.infinity, height: 800),
    ] {
      #expect(WindowGeometry.fit(pixels, in: visible, titleHeight: 30) == visible)
    }
    let bar = CGRect(x: 0, y: 0, width: 500, height: 30)
    #expect(WindowGeometry.fit(visible.size, in: bar, titleHeight: 30) == bar)
  }

  @Test func zoomRespectsFractionalScreenEdges() {
    let aspect = CGSize(width: 9, height: 16)
    let scaled = CGRect(x: -400.5, y: 20, width: 400.5, height: 900)
    let above = CGRect(x: -100, y: 900.5, width: 1200, height: 828)
    for screen in [scaled, above] {
      let result = WindowGeometry.fit(aspect, in: screen, titleHeight: 28)
      #expect(screen.contains(result))
      #expect(result.width == screen.width || result.height == screen.height)
    }
  }

  @Test func cascadeUsesBothAxesAndWrapsOnlyBeyondTheScreen() {
    let frame = CGRect(x: -428, y: 48, width: 400, height: 700)
    for neighbour in [frame.offsetBy(dx: 14, dy: 0), frame.offsetBy(dx: 0, dy: -14)] {
      #expect(WindowGeometry.cascaded(frame, among: [neighbour], in: visible) == frame)
    }
    let next = WindowGeometry.cascaded(frame, among: [frame], in: visible)
    #expect(next.maxX == visible.maxX)
    #expect(next.minY == visible.minY)
  }

  @Test func cascadeUsesTheGapBetweenOccupiedEdges() {
    let first = CGRect(x: -1200, y: 20, width: 1172, height: 830)
    let second = first.offsetBy(dx: 28, dy: 0)
    let third = WindowGeometry.cascaded(first, among: [first, second], in: visible)
    #expect(third == first.offsetBy(dx: 14, dy: 0))
  }

  @Test func newWindowsCascadeFromTheOnesAlreadyOpen() {
    let first = CGRect(x: -900, y: 120, width: 400, height: 700)
    var open = [first]
    for _ in 1..<15 {
      let next = WindowGeometry.cascaded(first, among: open, in: visible)
      #expect(visible.contains(next))
      #expect(next.size == first.size)
      #expect(!open.contains { $0.origin == next.origin })
      open.append(next)
    }
    #expect(open[1].origin == CGPoint(x: -872, y: 92))
    // A window with a place of its own stays there.
    let moved = CGRect(x: -500, y: 60, width: 400, height: 700)
    #expect(WindowGeometry.cascaded(moved, among: [first], in: visible) == moved)
    // The size does not matter, only a title bar in the same spot.
    let taller = CGRect(x: -895, y: 20, width: 500, height: 802)
    #expect(WindowGeometry.cascaded(first, among: [taller], in: visible) != first)
  }

  @Test func actualSizeUsesBackingPixelsAndKeepsTitleBarReachable() {
    let pixels = CGSize(width: 802, height: 1800)
    let frame = CGRect(x: -750, y: 550, width: 300, height: 300)
    let actual = WindowGeometry.actualSize(
      pixels, scale: 2, frame: frame, visible: visible, titleHeight: 30)
    #expect(actual.size == CGSize(width: 401, height: 930))
    #expect(actual.maxY == visible.maxY)
    #expect(
      WindowGeometry.actualSize(
        pixels, scale: 1, frame: frame, visible: visible, titleHeight: 30
      ).size == CGSize(width: 802, height: 1830))
  }

  @Test func fullScreenAndSplitViewExcludeCameraOnlyOnce() {
    let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let safe = CGRect(x: 0, y: 0, width: 1512, height: 945)
    let tile = CGRect(x: 760, y: 0, width: 752, height: 945)
    #expect(WindowGeometry.fullScreenContent(screen, safeFrame: safe) == safe)
    #expect(WindowGeometry.fullScreenContent(safe, safeFrame: safe) == safe)
    #expect(WindowGeometry.fullScreenContent(tile, safeFrame: safe) == tile)
    #expect(WindowGeometry.fullScreenContent(screen, safeFrame: screen) == screen)
  }
}

@Suite("Window preferences")
struct WindowPlacementTests {
  private let main = WindowScreen(
    id: "main", visible: CGRect(x: 0, y: 40, width: 1000, height: 830))
  private let external = WindowScreen(
    id: "external", visible: CGRect(x: -1600, y: 0, width: 1600, height: 1200))

  @Test func preferencesKeepPositionAndLockAcrossDisplayRearrangement() throws {
    let frame = CGRect(x: -1450, y: 400, width: 420, height: 730)
    let aspect = CGSize(width: 420, height: 700)
    let saved = WindowPlacement(frame: frame, screen: external, lockedAspect: aspect)
    let data = try JSONEncoder().encode(saved)
    let loaded = try JSONDecoder().decode(WindowPlacement.self, from: data)
    #expect(loaded.lockedAspect == aspect)
    #expect(loaded.restoredFrame(screens: [main, external], main: main, titleHeight: 30) == frame)
    let moved = WindowScreen(
      id: "external", visible: CGRect(x: 1000, y: 20, width: 1600, height: 900))
    let result = loaded.restoredFrame(screens: [main, moved], main: main, titleHeight: 30)
    #expect(result == CGRect(x: 1150, y: 120, width: 420, height: 730))
  }

  @Test func twoTabletsStaySeparateWhenTheDisplayReturnsAtHalfResolution() throws {
    let above = WindowScreen(
      id: "above", visible: CGRect(x: -2400, y: 900, width: 2560, height: 1696))
    let scaled = WindowScreen(
      id: above.id, visible: CGRect(x: -1120, y: 900, width: 1280, height: 848))
    let left = CGRect(x: -2400, y: 1768, width: 1280, height: 828)
    let first = WindowPlacement(frame: left, screen: above, lockedAspect: nil, alwaysOnTop: true)
    let second = WindowPlacement(
      frame: left.offsetBy(dx: left.width, dy: 0), screen: above, lockedAspect: nil)
    let screens = [main, scaled]
    let front = try #require(first.restoredFrame(screens: screens, main: main, titleHeight: 28))
    let back = try #require(second.restoredFrame(screens: screens, main: main, titleHeight: 28))
    #expect(front == CGRect(x: -1120, y: 920, width: 1280, height: 828))
    let placed = WindowGeometry.cascaded(
      back, among: [(front, first.alwaysOnTop)], in: scaled.visible, titleHeight: 28,
      alwaysOnTop: second.alwaysOnTop)
    #expect(placed == CGRect(x: -1120, y: 900, width: 1280, height: 828))
  }

  @Test func unpluggingADisplayKeepsThePhoneOutFromUnderAFloatingWindow() throws {
    let desktop = WindowScreen(
      id: "desktop", visible: CGRect(x: 76, y: 0, width: 1364, height: 864))
    let large = WindowPlacement(
      frame: CGRect(x: -1500, y: 120, width: 540, height: 988), screen: external,
      lockedAspect: CGSize(width: 9, height: 16), alwaysOnTop: true)
    let small = WindowPlacement(
      frame: CGRect(x: -800, y: 200, width: 360, height: 668), screen: external, lockedAspect: nil)
    let front = try #require(large.restoredFrame(screens: [desktop], main: desktop, titleHeight: 28))
    let back = try #require(small.restoredFrame(screens: [desktop], main: desktop, titleHeight: 28))
    #expect(front.contains(back))
    let orders = [(back, front, small.alwaysOnTop), (front, back, large.alwaysOnTop)]
    for (frame, other, floating) in orders {
      let placed = WindowGeometry.cascaded(
        frame, among: [(other, !floating)], in: desktop.visible, titleHeight: 28, alwaysOnTop: floating)
      #expect(desktop.visible.contains(placed))
      #expect(placed.size == frame.size)
      #expect(placed.intersection(other).isEmpty)
      let sameLevel = WindowGeometry.cascaded(
        frame, among: [(other, floating)], in: desktop.visible, titleHeight: 28, alwaysOnTop: floating)
      #expect(sameLevel == frame)
    }
  }

  @Test func twoFloatingWindowsLeaveRoomToDragThePhone() {
    let visible = CGRect(x: -1400, y: -870, width: 1364, height: 864)
    let phone = CGRect(x: -898, y: -772, width: 360, height: 668)
    let left = CGRect(x: -1078, y: -870, width: 360, height: 864)
    let right = left.offsetBy(dx: left.width, dy: 0)
    let placed = WindowGeometry.cascaded(
      phone, among: [(right, true), (left, true)], in: visible, titleHeight: 28, alwaysOnTop: false)
    #expect(visible.contains(placed))
    #expect(placed.size == phone.size)
    let width = WindowPlacement.reachableTitleWidth
    #expect(placed.maxX - right.maxX >= width || left.minX - placed.minX >= width)
  }

  @Test func disconnectedScreenCentersAndFitsOnMain() {
    let saved = WindowPlacement(
      frame: CGRect(x: -1500, y: 0, width: 1400, height: 1150), screen: external, lockedAspect: nil)
    #expect(saved.restoredFrame(screens: [main], main: main, titleHeight: 30) == main.visible)
    let small = WindowPlacement(
      frame: CGRect(x: -1600, y: 300, width: 300, height: 430), screen: external, lockedAspect: nil)
    let result = small.restoredFrame(screens: [main], main: main, titleHeight: 30)
    #expect(result == CGRect(x: 350, y: 240, width: 300, height: 430))
  }

  @Test(arguments: [true, false])
  func aScaledDisplayKeepsTheWholePortraitFrameVisible(_ connected: Bool) throws {
    let frame = CGRect(x: -1500, y: 120, width: 540, height: 988)
    let saved = WindowPlacement(
      frame: frame, screen: external, lockedAspect: CGSize(width: 9, height: 16))
    for (visible, expected) in [
      (CGRect(x: 0, y: 40, width: 1000, height: 828.5), CGSize(width: 450, height: 828.5)),
      (CGRect(x: -400.5, y: 20, width: 400.5, height: 900), CGSize(width: 400.5, height: 740)),
    ] {
      let target = WindowScreen(id: connected ? external.id : main.id, visible: visible)
      let result = try #require(saved.restoredFrame(
        screens: [target], main: target, titleHeight: 28))
      #expect(visible.contains(result))
      #expect(result.size == expected)
      let reopened = WindowPlacement(frame: result, screen: target, lockedAspect: saved.lockedAspect)
      #expect(reopened.restoredFrame(screens: [target], main: target, titleHeight: 28) == result)
    }
  }

  @Test func centeringOnAnotherDisplayKeepsAnExactFitBelowTheMenuBar() throws {
    let above = WindowScreen(
      id: "above", visible: CGRect(x: -100, y: 900.5, width: 1200, height: 828))
    let frame = CGRect(x: -1500, y: 120, width: 360, height: 828)
    let saved = WindowPlacement(frame: frame, screen: external, lockedAspect: nil)
    let result = try #require(saved.restoredFrame(
      screens: [main, above], main: above, titleHeight: 28))
    #expect(result == CGRect(x: 320, y: 900.5, width: 360, height: 828))
  }

  @Test func fittingOnAnotherScreenMustLeaveContentOnBothAxes() {
    for size in [CGSize(width: 2400, height: 31), CGSize(width: 1, height: 2430)] {
      let frame = CGRect(origin: external.visible.origin, size: size)
      let saved = WindowPlacement(frame: frame, screen: external, lockedAspect: nil)
      #expect(saved.restoredFrame(screens: [main], main: main, titleHeight: 30) == nil)
    }
    let frame = CGRect(x: -1500, y: 0, width: 2000, height: 31)
    let saved = WindowPlacement(frame: frame, screen: external, lockedAspect: nil)
    let restored = saved.restoredFrame(screens: [main], main: main, titleHeight: 30)
    #expect(restored?.size == CGSize(width: 1000, height: 31))
  }

  @Test func unreachableFrameIsMovedBackAndInvalidSizeIgnored() {
    let saved = WindowPlacement(
      frame: CGRect(x: 990, y: -800, width: 350, height: 330), screen: main, lockedAspect: nil)
    let result = saved.restoredFrame(screens: [main], main: main, titleHeight: 30)
    #expect(result == CGRect(x: 650, y: 40, width: 350, height: 330))
    let invalid = WindowPlacement(frame: .zero, screen: main, lockedAspect: nil)
    #expect(invalid.restoredFrame(screens: [main], main: main, titleHeight: 30) == nil)
  }

  @Test func restoredWindowsNeedUsableContentAndAspect() {
    let frame = CGRect(x: 50, y: 60, width: 400, height: 730)
    for size in [CGSize(width: 0, height: 730), CGSize(width: 400, height: 30)] {
      let empty = CGRect(origin: frame.origin, size: size)
      let invalid = WindowPlacement(frame: empty, screen: main, lockedAspect: nil)
      #expect(invalid.restoredFrame(screens: [main], main: main, titleHeight: 30) == nil)
      let screen = WindowScreen(id: "main", visible: empty)
      let saved = WindowPlacement(frame: frame, screen: main, lockedAspect: nil)
      #expect(saved.restoredFrame(screens: [screen], main: screen, titleHeight: 30) == nil)
    }
    for aspect in [CGSize(width: 0, height: 700), CGSize(width: 400, height: 0)] {
      let saved = WindowPlacement(frame: frame, screen: main, lockedAspect: aspect)
      #expect(saved.restoredFrame(screens: [main], main: main, titleHeight: 30) == nil)
    }
  }

  @Test func theEntireHeightOfTheTitleBarMustStayReachable() {
    for (top, restoredX, restoredY) in [(870, -40, 540), (871, 0, 540), (70, -40, -260), (69, 0, 40)] {
      let frame = CGRect(x: -40, y: top - 330, width: 350, height: 330)
      let saved = WindowPlacement(frame: frame, screen: main, lockedAspect: nil)
      let result = saved.restoredFrame(screens: [main], main: main, titleHeight: 30)
      #expect(result == CGRect(x: restoredX, y: restoredY, width: 350, height: 330))
    }
  }

  @Test func movingTheScreenMovesEvenAStillReachableWindow() {
    let frame = CGRect(x: 50, y: 100, width: 400, height: 500)
    let saved = WindowPlacement(frame: frame, screen: main, lockedAspect: nil)
    let moved = WindowScreen(id: main.id, visible: main.visible.offsetBy(dx: 20, dy: 30))
    let restored = saved.restoredFrame(screens: [moved], main: moved, titleHeight: 30)
    #expect(restored == frame.offsetBy(dx: 20, dy: 30))
  }

  @Test func aMissingScreenRequiresFittingOnlyWhenAnAxisOverflows() {
    // Keep the saved size even if rounding the locked aspect again would change it.
    for (size, aspect) in [
      (CGSize(width: 1000, height: 592), CGSize(width: 16, height: 9)),
      (CGSize(width: 451, height: 830), CGSize(width: 9, height: 16)),
    ] {
      let frame = CGRect(origin: .zero, size: size)
      let saved = WindowPlacement(frame: frame, screen: external, lockedAspect: aspect)
      #expect(saved.restoredFrame(screens: [main], main: main, titleHeight: 30)?.size == size)
    }
    let wide = CGRect(x: 0, y: 0, width: 1200, height: 630)
    let saved = WindowPlacement(frame: wide, screen: external, lockedAspect: nil)
    let result = saved.restoredFrame(screens: [main], main: main, titleHeight: 30)
    #expect(result?.size == CGSize(width: 1000, height: 530))
  }

  @Test func sliverOfTitleBarOnEitherSideIsMovedBack() {
    for (x, restored) in [(995, 650), (901, 650), (900, 900), (-250, -250), (-251, 0)] {
      let frame = CGRect(x: x, y: 100, width: 350, height: 330)
      let saved = WindowPlacement(frame: frame, screen: main, lockedAspect: nil)
      #expect(
        saved.restoredFrame(screens: [main], main: main, titleHeight: 30)
          == CGRect(x: restored, y: 100, width: 350, height: 330))
    }
    // A window narrower than the strip only has to be on the screen in full.
    let narrow = WindowPlacement(
      frame: CGRect(x: 940, y: 100, width: 60, height: 330), screen: main, lockedAspect: nil)
    #expect(narrow.restoredFrame(screens: [main], main: main, titleHeight: 30)?.minX == 940)
  }

  @Test func keepsAnIntentionalOverhangWhenTitleBarIsReachable() {
    let frame = CGRect(x: 20, y: -22, width: 315, height: 184)
    let saved = WindowPlacement(frame: frame, screen: main, lockedAspect: nil)
    #expect(saved.restoredFrame(screens: [main], main: main, titleHeight: 30) == frame)
  }
}

@Suite("Guest display changes")
struct DisplayResizeTests {
  let points = CGSize(width: 412, height: 734)

  @Test func dragSendsOnlyFinalSizeAndBackingChangeResizesAgain() {
    var state = DisplayResize()
    let start = DisplayMode(points: points, scale: 1, rate: 60)
    let end = DisplayMode(points: CGSize(width: 512, height: 780), scale: 1, rate: 60)
    #expect(state.request(start) == start)
    state.live = true
    #expect(!state.canSaveFrame)
    #expect(state.request(DisplayMode(points: points, scale: 2, rate: 60)) == nil)
    #expect(state.request(end) == nil)
    state.live = false
    #expect(state.request(end) == end)
    #expect(state.request(end) == nil)
    let retina = DisplayMode(points: CGSize(width: 512, height: 780), scale: 2, rate: 60)
    #expect(state.request(retina) == retina)
    #expect(retina.width == 1024 && retina.height == 1560)
  }

  @Test func fullScreenSuppressesIntermediateSizesAndPreservesWindowedPreferences() {
    var state = DisplayResize()
    let before = DisplayMode(points: points, scale: 2, rate: 120)
    let full = DisplayMode(points: CGSize(width: 1512, height: 945), scale: 2, rate: 120)
    #expect(state.request(before) == before)
    state.phase = .entering
    #expect(state.request(full) == nil)
    #expect(!state.canSaveFrame)
    state.phase = .fullScreen
    #expect(state.request(full) == full)
    #expect(!state.canSaveFrame)
    #expect(full.width == 3024 && full.height == 1890)
    state.phase = .exiting
    #expect(state.request(before) == nil)
    #expect(!state.canSaveFrame)
    state.phase = .windowed
    #expect(state.canSaveFrame)
    #expect(state.request(before) == before)
  }

  @Test func animatedFramesSendOnlyTheSettledSize() {
    var state = DisplayResize()
    let start = DisplayMode(points: points, scale: 2, rate: 60)
    #expect(state.request(start) == start)

    var sent: [DisplayMode] = []
    var steps: [Int] = []
    var size = points
    for _ in 1...20 {
      size.width += 10
      size.height += 15
      steps.append(state.beginStep())
      if let mode = state.request(DisplayMode(points: size, scale: 2, rate: 60)) { sent.append(mode) }
    }
    let end = DisplayMode(points: size, scale: 2, rate: 60)
    for step in steps.dropLast() { #expect(state.settle(step) == false) }
    #expect(state.settle(steps[19]) == true)
    if let mode = state.request(end) { sent.append(mode) }
    #expect(sent == [end])
    #expect(state.settle(steps[19]) == false)
  }

  @Test func dragsAndSpaceTransitionsDoNotWaitForAnEarlierStep() {
    let end = DisplayMode(points: CGSize(width: 512, height: 780), scale: 2, rate: 60)
    var dragged = DisplayResize()
    let beforeDrag = dragged.beginStep()
    dragged.live = true
    dragged.live = false
    #expect(dragged.request(end) == end)
    #expect(dragged.settle(beforeDrag) == false)

    var full = DisplayResize()
    full.phase = .entering
    let during = full.beginStep()
    full.phase = .fullScreen
    #expect(full.request(end) == end)
    #expect(full.settle(during) == false)

    var turned = DisplayResize()
    _ = turned.beginStep()
    turned.stopSettling()
    #expect(turned.request(end) == end)
  }

  @Test func refreshOnlyChangesAndProtocolBounds() {
    var state = DisplayResize()
    let low = DisplayMode(points: CGSize(width: 12, height: 9000), scale: 1, rate: 1)
    let high = DisplayMode(points: CGSize(width: 12, height: 9000), scale: 1, rate: 300)
    let wide = DisplayMode(points: CGSize(width: 9000, height: 12), scale: 1, rate: 60)
    #expect(wide.width == 8192 && wide.height == 64)
    #expect(low.width == 64 && low.height == 8192)
    #expect(low.rate == 24 && high.rate == 240)
    #expect(state.request(low) == low)
    #expect(state.request(high) == high)
  }

  @Test func scaledDimensionsFitTheProtocolBeforeIntegerConversion() {
    let enormous = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat(Int.max))
    let mode = DisplayMode(points: enormous, scale: 2, rate: 60)
    #expect(mode.width == 8192 && mode.height == 8192)
    let missing = DisplayMode(points: points, scale: .nan, rate: 60)
    #expect(missing.width == 64 && missing.height == 64)
  }
}
