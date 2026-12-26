#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import Testing

@testable import PlayerWindows

@Suite("Window size presets")
struct DisplayPresetTests {
  private let phone = DisplayPreset.windowSizes(landscape: false)[0]
  private let visible = CGRect(x: -1200, y: 30, width: 1200, height: 800)
  private let frame = CGRect(x: -300, y: 620, width: 300, height: 190)

  @Test func onlyPhonesAndTheFoldableFollowTheWindow() {
    #expect(DisplayPreset.windowSizes(landscape: false).map(\.title) == [
      "Small Phone (360 × 640)", "Phone (360 × 800)", "Large Phone (411 × 891)",
      "Foldable (673 × 841)", "Small Tablet (960 × 600)", "Tablet (1280 × 800)",
    ])
    #expect(DisplayPreset.windowSizes(landscape: true).map(\.title) == [
      "Small Phone (640 × 360)", "Phone (800 × 360)", "Large Phone (891 × 411)",
      "Foldable (841 × 673)", "Small Tablet (960 × 600)", "Tablet (1280 × 800)",
    ])
  }

  @Test func systemSizesStayInGuestPixels() {
    #expect(DisplayPreset.systemSizes.map(\.title) == [
      "Phone (720 × 1280)", "Tall Phone (1080 × 2400)", "Tablet (1280 × 800)",
      "Large Tablet (2560 × 1600)",
    ])
  }

  @Test(arguments: [CGFloat(1), CGFloat(2)])
  func onlyTheDisplayModeScalesWithTheScreen(_ scale: CGFloat) throws {
    let target = try #require(phone.frame(
      from: frame, in: visible, titleHeight: 28, lockedAspect: nil))
    #expect(target == CGRect(x: -360, y: 162, width: 360, height: 668))
    let content = CGSize(width: target.width, height: target.height - 28)
    #expect(content == phone.size)
    let mode = DisplayMode(points: content, scale: scale, rate: 60)
    #expect(mode.width == 360 * Int(scale) && mode.height == 640 * Int(scale))
    let density = InterfaceSize.standard.density(scale: scale)
    #expect(mode.width * 160 / density == 360 && mode.height * 160 / density == 640)
    let wide = try #require(DisplayPreset.windowSizes(landscape: true)[0].frame(
      from: frame, in: visible, titleHeight: 28, lockedAspect: nil))
    #expect(wide.size == CGSize(width: 640, height: 388))
    #expect(visible.contains(wide))
  }

  @Test func theWholeFrameMustFitWithoutScaling() {
    func fits(_ w: CGFloat, _ h: CGFloat) -> Bool {
      phone.frame(from: frame, in: CGRect(x: 0, y: 0, width: w, height: h),
                  titleHeight: 28, lockedAspect: nil) != nil
    }
    #expect(fits(360, 668))
    #expect(!fits(360, 667))
    #expect(!fits(359, 668))
  }

  @Test func aPresetCannotChangeTheLockedAspect() {
    func fits(_ lock: CGSize) -> Bool {
      phone.frame(from: frame, in: visible, titleHeight: 28, lockedAspect: lock) != nil
    }
    #expect(fits(CGSize(width: 270, height: 480)))
    #expect(!fits(CGSize(width: 270, height: 481)))
    #expect(!fits(CGSize(width: 480, height: 270)))
    #expect(!fits(.zero))
  }

  @Test func windowLimitsIncludeTheTitleBar() {
    let size = CGSize(width: 360, height: 668)
    func fits(minimum: CGSize = .zero, maximum: CGSize? = nil) -> Bool {
      phone.frame(from: frame, in: visible, titleHeight: 28,
                  lockedAspect: nil, minimum: minimum, maximum: maximum) != nil
    }
    #expect(fits(minimum: size, maximum: size))
    #expect(!fits(minimum: CGSize(width: 361, height: 0)))
    #expect(!fits(minimum: CGSize(width: 0, height: 669)))
    #expect(!fits(maximum: CGSize(width: 359, height: 668)))
    #expect(!fits(maximum: CGSize(width: 360, height: 667)))
  }
}
