#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import Testing

@testable import PlayerWindows

@Suite("Android display orientation")
struct DisplayRotationTests {
  private let portrait = CGSize(width: 400, height: 720)
  private let landscape = CGSize(width: 720, height: 400)

  private func mode(_ pixels: CGSize) -> DisplayMode {
    DisplayMode(points: pixels, scale: 1, rate: 60)
  }

  @Test func manualTurnWaitsForTheSettledModeAndItsPicture() {
    var resize = DisplayResize()
    #expect(!resize.canRotate(mode(portrait), drawn: portrait))
    _ = resize.request(mode(portrait))
    #expect(resize.canRotate(mode(portrait), drawn: portrait))
    resize.live = true
    #expect(!resize.canRotate(mode(portrait), drawn: portrait))
    resize.live = false
    let token = resize.beginStep()
    #expect(!resize.canRotate(mode(portrait), drawn: portrait))
    #expect(resize.settle(token) == true)
    #expect(!resize.canRotate(mode(landscape), drawn: landscape))
    _ = resize.request(mode(landscape))
    #expect(!resize.canRotate(mode(landscape), drawn: portrait))
    #expect(resize.canRotate(mode(landscape), drawn: landscape))
    for phase in [DisplayResize.Phase.entering, .fullScreen, .exiting] {
      resize.phase = phase
      #expect(!resize.canRotate(mode(landscape), drawn: landscape))
    }
  }

  @Test func twoTurnsRestoreTheCentreEvenWithAnOddDifference() throws {
    let visible = CGRect(x: -1600, y: 20, width: 1600, height: 900)
    let frame = CGRect(x: -948, y: 125, width: 401, height: 490)
    let turned = try #require(
      WindowGeometry.turnedFrame(frame, in: visible, titleHeight: 28, lockedAspect: nil))
    #expect(turned.size == CGSize(width: 462, height: 429))
    #expect(abs(turned.midX - frame.midX) <= 0.5 && abs(turned.midY - frame.midY) <= 0.5)
    #expect(
      WindowGeometry.turnedFrame(turned, in: visible, titleHeight: 28, lockedAspect: nil) == frame)
  }

  @Test func turnHonoursFrameLimitsAndKeepsTheWindowOnItsScreen() throws {
    let visible = CGRect(x: -1000, y: 20, width: 1000, height: 900)
    let frame = CGRect(x: -400, y: 20, width: 400, height: 750)
    let minimum = CGSize(width: 400, height: 480)
    let maximum = CGSize(width: 540, height: 800)
    let larger = try #require(
      WindowGeometry.turnedFrame(
        frame, in: visible, titleHeight: 30, lockedAspect: portrait, minimum: minimum))
    #expect(larger.size == CGSize(width: 810, height: 480))
    #expect(larger.maxX == visible.maxX && visible.contains(larger))
    let smaller = try #require(
      WindowGeometry.turnedFrame(
        frame, in: visible, titleHeight: 30, lockedAspect: nil, maximum: maximum))
    #expect(smaller.size == CGSize(width: 540, height: 330))
    #expect(visible.contains(smaller))
    let constrained = WindowGeometry.turnedFrame(
      frame, in: visible, titleHeight: 30, lockedAspect: nil, minimum: minimum, maximum: maximum)
    #expect(constrained?.size == CGSize(width: 540, height: 480))
    #expect(
      WindowGeometry.turnedFrame(
        frame, in: visible, titleHeight: 30, lockedAspect: portrait, minimum: minimum,
        maximum: maximum) == nil)
  }

  @Test func squareContentHasNoOtherOrientation() {
    let frame = CGRect(x: 40, y: 70, width: 400, height: 428)
    #expect(WindowGeometry.turnedFrame(frame, in: frame, titleHeight: 28, lockedAspect: nil) == nil)
    var resize = DisplayResize()
    let square = CGSize(width: 400, height: 400)
    _ = resize.request(mode(square))
    #expect(!resize.canRotate(mode(square), drawn: square))
  }

  @Test func aTurnNeedsBothDimensionsToMatchAtReportAndAtUse() {
    for changed in [CGSize(width: 401, height: 720), CGSize(width: 400, height: 721)] {
      var rotation = DisplayRotation()
      let resize = DisplayResize()
      rotation.observe(degrees: 90, pixels: portrait, requested: mode(changed))
      #expect(rotation.takeTurn(mode: mode(portrait), resize: resize) == false)

      rotation.observe(degrees: 90, pixels: portrait, requested: mode(portrait))
      #expect(rotation.takeTurn(mode: mode(changed), resize: resize) == false)
      // Returning to the original size cannot revive the discarded turn.
      #expect(rotation.takeTurn(mode: mode(portrait), resize: resize) == false)
    }
  }

  @Test func appFlipsBothWaysWithoutFollowingRepeatedQuarterTurns() {
    var rotation = DisplayRotation()
    let resize = DisplayResize()
    for (from, to, degrees) in [(portrait, landscape, 90), (landscape, portrait, 270)] {
      rotation.observe(degrees: degrees, pixels: from, requested: mode(from))
      #expect(rotation.takeTurn(mode: mode(from), resize: resize) == true)
      // The old mode can still appear in a density change or a delayed snapshot.
      rotation.observe(degrees: 0, pixels: from, requested: mode(to))
      for repeated in [degrees, 90, 270] {
        rotation.observe(degrees: repeated, pixels: to, requested: mode(to))
        #expect(rotation.takeTurn(mode: mode(to), resize: resize) == false)
      }
      rotation.observe(degrees: 0, pixels: to, requested: mode(to))
      #expect(rotation.takeTurn(mode: mode(to), resize: resize) == false)
    }
  }

  @Test func dragSupersedesOldModeAndResizeDuringTurnDoesNotRearmIt() {
    var rotation = DisplayRotation()
    var resize = DisplayResize()
    resize.live = true
    rotation.observe(degrees: 90, pixels: portrait, requested: mode(portrait))
    #expect(rotation.takeTurn(mode: mode(portrait), resize: resize) == false)
    let dragged = CGSize(width: 470, height: 790)
    resize.live = false
    #expect(rotation.takeTurn(mode: mode(dragged), resize: resize) == false)
    rotation.observe(degrees: 90, pixels: portrait, requested: mode(dragged))
    #expect(rotation.takeTurn(mode: mode(dragged), resize: resize) == false)
    rotation.observe(degrees: 90, pixels: dragged, requested: mode(dragged))
    #expect(rotation.takeTurn(mode: mode(dragged), resize: resize) == true)
    let wider = CGSize(width: 950, height: 470)
    rotation.observe(degrees: 90, pixels: wider, requested: mode(wider))
    #expect(rotation.takeTurn(mode: mode(wider), resize: resize) == false)
    rotation.observe(degrees: 0, pixels: wider, requested: mode(wider))
    rotation.observe(degrees: 270, pixels: wider, requested: mode(wider))
    #expect(rotation.takeTurn(mode: mode(wider), resize: resize) == true)
  }

  @Test func anUnusableFrameDoesNotConsumeTheTurn() {
    var rotation = DisplayRotation()
    let resize = DisplayResize()
    rotation.observe(degrees: 90, pixels: portrait, requested: mode(portrait))
    #expect(
      rotation.takeTurn(mode: mode(portrait), resize: resize, canFitWindow: { false }) == false)
    #expect(rotation.takeTurn(mode: mode(portrait), resize: resize) == true)
    rotation.observe(degrees: 0, pixels: landscape, requested: mode(landscape))
    rotation.observe(degrees: 270, pixels: landscape, requested: mode(landscape))
    #expect(
      rotation.takeTurn(mode: mode(landscape), resize: resize, canFitWindow: { false }) == false)
    rotation.observe(degrees: 270, pixels: portrait, requested: mode(portrait))
    #expect(rotation.takeTurn(mode: mode(portrait), resize: resize) == true)
  }

  @Test func halfTurnsKeepTheAxesAndCancelDeferredTurns() {
    var rotation = DisplayRotation()
    rotation.observe(degrees: 270, pixels: portrait, requested: mode(portrait))
    rotation.observe(degrees: 180, pixels: portrait, requested: mode(portrait))
    #expect(rotation.takeTurn(mode: mode(portrait), resize: DisplayResize()) == false)
    let square = CGSize(width: 400, height: 400)
    rotation.observe(degrees: 90, pixels: square, requested: mode(square))
    #expect(rotation.takeTurn(mode: mode(square), resize: DisplayResize()) == false)
  }

  @Test func fullScreenTurnsInsideTileAndRestoresWindowedGeometry() {
    var rotation = DisplayRotation()
    var resize = DisplayResize()
    resize.phase = .entering
    rotation.observe(degrees: 270, pixels: landscape, requested: mode(landscape))
    #expect(rotation.takeTurn(mode: mode(landscape), resize: resize) == false)
    resize.phase = .fullScreen
    #expect(
      rotation.takeTurn(mode: mode(landscape), resize: resize, canFitWindow: { false }) == true)
    let tile = CGRect(x: 50, y: 20, width: 1200, height: 800)
    let fitted = WindowGeometry.orientedContent(tile, landscape: rotation.fullScreenLandscape)
    #expect(fitted == CGRect(x: 384, y: 20, width: 533, height: 800))
    #expect(!resize.canSaveFrame)
    rotation.observe(degrees: 0, pixels: fitted.size, requested: mode(fitted.size))
    rotation.observe(degrees: 90, pixels: fitted.size, requested: mode(fitted.size))
    #expect(rotation.takeTurn(mode: mode(fitted.size), resize: resize) == true)
    #expect(WindowGeometry.orientedContent(tile, landscape: rotation.fullScreenLandscape) == tile)
    resize.phase = .exiting
    #expect(rotation.takeTurn(mode: mode(landscape), resize: resize) == false)
    rotation.exitFullScreen()
    #expect(rotation.fullScreenLandscape == nil)
  }

  @Test func aTurnNeedsUsableContentScreenAndAspect() {
    let frame = CGRect(x: -950, y: 120, width: 400, height: 750)
    let screen = CGRect(x: -1500, y: 0, width: 1500, height: 1000)
    for invalid in [
      CGRect(x: 0, y: 0, width: 1000, height: 30),
      CGRect(x: 0, y: 0, width: -1, height: 400),
      CGRect(x: CGFloat.nan, y: 0, width: 400, height: 750),
      CGRect(x: 0, y: 0, width: 400, height: CGFloat.infinity),
    ] {
      #expect(
        WindowGeometry.turnedFrame(invalid, in: screen, titleHeight: 30, lockedAspect: nil) == nil)
      #expect(
        WindowGeometry.turnedFrame(frame, in: invalid, titleHeight: 30, lockedAspect: portrait)
          == nil)
    }
    for title: CGFloat in [-1, .nan, .infinity] {
      #expect(
        WindowGeometry.turnedFrame(frame, in: screen, titleHeight: title, lockedAspect: nil) == nil)
    }
    for aspect in [
      CGSize.zero, CGSize(width: -1, height: -1),
      CGSize(width: CGFloat.infinity, height: 1), CGSize(width: 1, height: CGFloat.nan),
    ] {
      #expect(
        WindowGeometry.turnedFrame(frame, in: screen, titleHeight: 30, lockedAspect: aspect) == nil)
    }
  }

  @Test func aTurnRejectsOverflowAndContentThatRoundsAway() {
    let screen = CGRect(x: 0, y: 0, width: 1000, height: 830)
    for size in [
      CGSize(width: CGFloat.greatestFiniteMagnitude, height: 400),
      CGSize(width: 2400, height: 31), CGSize(width: 1, height: 2430),
    ] {
      let frame = CGRect(origin: .zero, size: size)
      #expect(
        WindowGeometry.turnedFrame(frame, in: screen, titleHeight: 30, lockedAspect: nil) == nil)
    }
  }

  @Test func swapPreservesContentAreaAndFitsLockedAspectOnSmallScreens() throws {
    let screen = CGRect(x: -1500, y: 0, width: 1500, height: 1000)
    let original = CGRect(x: -950, y: 120, width: 400, height: 750)
    let turned = WindowGeometry.turnedFrame(original, in: screen, titleHeight: 30, lockedAspect: nil)
    #expect(turned == CGRect(x: -1110, y: 280, width: 720, height: 430))
    let small = CGRect(x: -540, y: 20, width: 540, height: 800)
    let fitted = try #require(
      WindowGeometry.turnedFrame(original, in: small, titleHeight: 30, lockedAspect: portrait))
    #expect(small.contains(fitted))
    #expect(fitted.size == CGSize(width: 540, height: 330))
  }

  @Test func anExactFitKeepsTheFractionalContentSize() {
    for (size, screen) in [
      (CGSize(width: 400.5, height: 720), CGSize(width: 720, height: 720)),
      (CGSize(width: 400, height: 720.5), CGSize(width: 800, height: 400)),
    ] {
      let frame = CGRect(origin: .zero, size: size)
      let bounds = CGRect(origin: .zero, size: screen)
      let turned = WindowGeometry.turnedFrame(frame, in: bounds, titleHeight: 0, lockedAspect: nil)
      #expect(turned?.size == CGSize(width: size.height, height: size.width))
    }
  }
}

@Suite("Interface size and touch coordinates")
struct InterfaceSizeTests {
  @Test func onePointPerDpByDefaultAndConsistentChoicesAcrossScreens() {
    for (choice, dpi) in [(InterfaceSize.smaller, 140), (.standard, 160), (.larger, 180)] {
      #expect(choice.density(scale: 1) == dpi)
      #expect(choice.density(scale: 2) == dpi * 2)
    }
    #expect(InterfaceSize.standard.density(scale: 1.5) == 240)
  }

  @Test(arguments: ["71", "641", "-100", "", "320.5", "320 dpi", "999999999999999999999"])
  func rejectsInvalidDensity(_ text: String) {
    #expect(InterfaceSize(dpi: text) == nil)
  }

  @Test(arguments: [72, 320, 640])
  func customDensityStaysFixedAndHasItsOwnMenuChoice(_ dpi: Int) throws {
    let size = try #require(InterfaceSize(dpi: " \(dpi) "))
    #expect(size.density(scale: 1) == dpi)
    #expect(size.density(scale: 2) == dpi)
    #expect(size.isCustom)
    #expect(size.customTitle == "Custom… (\(dpi) dpi)")
    #expect(!InterfaceSize.presets.contains(size))
  }

  @Test func menuChecksOnlyTheSavedChoiceAtTheReportedDensity() throws {
    let custom = try #require(InterfaceSize(dpi: "320"))
    for choice in [custom, .standard] {
      #expect(choice.confirmed(reportedDPI: nil, scale: 2) == nil)
      #expect(choice.confirmed(reportedDPI: 280, scale: 2) == nil)
      #expect(choice.confirmed(reportedDPI: 320, scale: 2) == choice)
    }
    #expect(custom.confirmed(reportedDPI: 320, scale: 1) == custom)
    #expect(InterfaceSize.standard.confirmed(reportedDPI: 320, scale: 1) == nil)
    #expect(InterfaceSize.standard.confirmed(reportedDPI: 160, scale: 1) == .standard)
  }

  @Test(arguments: [false, true])
  func aPanelCanReturnWithTheSameIDBeforeTheOldReply(_ failed: Bool) {
    var change = DisplayDensity()
    #expect(change.request(287, reported: 320) == true)
    change.observe(nil)
    change.observe(320)
    #expect(change.finish(wanted: 287, failed: failed) == true)
    #expect(change.request(287, reported: 320) == true)
  }

  @Test func resizeCanResetAnAlreadyConfirmedDensityBeforeTheReply() {
    var change = DisplayDensity()
    #expect(change.request(287, reported: 320) == true)
    change.observe(287)
    change.observe(320)
    #expect(change.finish(wanted: 287, failed: false) == true)
    #expect(change.request(287, reported: 320) == true)
  }

  @Test(arguments: [false, true])
  func aCurrentReplyDoesNotRepeatTheWrite(_ failed: Bool) {
    var change = DisplayDensity()
    #expect(change.request(287, reported: 320) == true)
    change.observe(320)
    #expect(change.finish(wanted: 287, failed: failed) == false)
    // A later resize can retry a refusal. An accepted write still awaits the watch.
    #expect(change.request(287, reported: 320) == failed)
  }

  @Test func returningToTheFirstScreenSupersedesThePendingScale() {
    var change = DisplayDensity()
    #expect(change.request(160, reported: 320) == true)
    #expect(change.finish(wanted: 320, failed: false) == true)
    #expect(change.request(320, reported: 320) == true)
    change.observe(320)
    #expect(change.request(320, reported: 320) == false)
  }

  @Test func savedPresetsKeepTheirNamesAndClearTheCustomCheckmark() throws {
    for (name, size) in zip(["Smaller", "Default", "Larger"], InterfaceSize.presets) {
      let saved = try JSONEncoder().encode(name)
      #expect(try JSONDecoder().decode(InterfaceSize.self, from: saved) == size)
      #expect(try JSONEncoder().encode(size) == saved)
      #expect(!size.isCustom)
      #expect(size.customTitle == "Custom…")
    }
  }

  @Test(arguments: [#""71""#, #""641""#, #""unknown""#, "1234"])
  func invalidSizeKeepsTheRestOfThePlacement(_ value: String) throws {
    let data = """
      {"frame":[[10,30],[420,780]],"screen":{"id":"main","visible":[[0,0],[1200,900]]},
       "lockedAspect":[420,752],"alwaysOnTop":true,"interfaceSize":\(value)}
      """
    let saved = try JSONDecoder().decode(WindowPlacement.self, from: Data(data.utf8))
    let expected = WindowPlacement(
      frame: CGRect(x: 10, y: 30, width: 420, height: 780),
      screen: WindowScreen(id: "main", visible: CGRect(x: 0, y: 0, width: 1200, height: 900)),
      lockedAspect: CGSize(width: 420, height: 752), alwaysOnTop: true)
    #expect(saved == expected)
  }

  @Test func placementAcceptsOldPreferencesAndSavesSizeWithFrame() throws {
    let frame = CGRect(x: 10, y: 30, width: 420, height: 780)
    let screen = WindowScreen(id: "main", visible: frame)
    var placement = WindowPlacement(frame: frame, screen: screen, lockedAspect: nil)
    let legacy = try JSONEncoder().encode(placement)
    #expect(!String(decoding: legacy, as: UTF8.self).contains("interfaceSize"))
    let decoded = try JSONDecoder().decode(WindowPlacement.self, from: legacy)
    #expect((decoded.interfaceSize ?? .standard) == .standard)
    placement.interfaceSize = .larger
    let data = try JSONEncoder().encode(placement)
    #expect(try JSONDecoder().decode(WindowPlacement.self, from: data) == placement)
  }

  @Test func oldAndNewFramesUseTheirOwnLetterboxInsets() throws {
    // Both FrameDisplayView and InputView aspect-fit the last presented layout.
    // In the new window the portrait frame stays centered until landscape arrives.
    let before = CGRect(x: 0, y: 0, width: 400, height: 830)
    let after = try #require(
      WindowGeometry.turnedFrame(
        before, in: CGRect(x: 0, y: 0, width: 1200, height: 1000),
        titleHeight: 30, lockedAspect: nil))
    let bounds = CGRect(x: 0, y: 0, width: after.width, height: after.height - 30)
    func panelPixel(_ point: CGPoint, source: CGSize) -> CGPoint? {
      guard source != .zero else { return nil }
      let video = WindowGeometry.fit(source, in: bounds, titleHeight: 0)
      guard video.contains(point) else { return nil }
      return CGPoint(
        x: (point.x - video.minX) / video.width * source.width,
        y: (video.maxY - point.y) / video.height * source.height)
    }
    let old = CGSize(width: 800, height: 1600)
    let new = CGSize(width: 1600, height: 800)
    let point = CGPoint(x: 350, y: 300)
    let edge = CGPoint(x: 100, y: 300)
    #expect(panelPixel(point, source: old) == CGPoint(x: 200, y: 400))
    #expect(panelPixel(edge, source: old) == nil)
    #expect(panelPixel(point, source: .zero) == nil)
    #expect(panelPixel(point, source: new) == CGPoint(x: 700, y: 200))
    #expect(panelPixel(edge, source: new) == CGPoint(x: 200, y: 200))
  }

  @Test func touchTracksTheDisplayedPanelThroughTurnAndScaleChange() {
    let tile = CGRect(x: 20, y: 40, width: 1000, height: 800)
    for landscape in [false, true] {
      let view = WindowGeometry.orientedContent(tile, landscape: landscape)
      for scale: CGFloat in [1, 2] {
        let mode = DisplayMode(points: view.size, scale: scale, rate: 60)
        let pixels = CGSize(width: mode.width, height: mode.height)
        // InputView uses the last presented panel, with a top-left origin.
        // A point one quarter across and three quarters down must reach the
        // same pixel fraction before and after the density write.
        let point = CGPoint(x: view.minX + view.width / 4, y: view.minY + view.height / 4)
        let x = (point.x - view.minX) / view.width
        let y = (view.maxY - point.y) / view.height
        #expect(x * pixels.width == view.width * scale / 4)
        #expect(y * pixels.height == view.height * scale * 3 / 4)
        for size in InterfaceSize.presets {
          let dpi = CGFloat(size.density(scale: scale))
          let widthDp = pixels.width * 160 / dpi
          #expect(abs(x * widthDp - view.width / 4 * 160 / CGFloat(size.density(scale: 1))) < 0.001)
        }
      }
    }
  }
}
