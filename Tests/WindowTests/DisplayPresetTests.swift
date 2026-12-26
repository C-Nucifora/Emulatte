#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import Testing

@testable import PlayerWindows

@Suite("Window size presets")
struct DisplayPresetTests {
  private let phone = DisplayPreset(name: "Galaxy Nexus", width: 720, height: 1280)
  private let visible = CGRect(x: -1200, y: 30, width: 1200, height: 800)
  private let frame = CGRect(x: -300, y: 620, width: 300, height: 190)

  @Test(arguments: DisplayPreset.all)
  func bothOrientationsUseTheSamePixels(_ preset: DisplayPreset) {
    let landscape = preset.oriented(landscape: true)
    #expect(landscape.width == preset.height && landscape.height == preset.width)
    #expect(landscape.oriented(landscape: true) == landscape)
    #expect(landscape.oriented(landscape: false) == preset)
    #expect(preset.oriented(landscape: false) == preset)
    #expect(!landscape.matches(CGSize(width: preset.width, height: preset.height), scale: 1))
  }

  @Test func retinaFrameFitsAndUsesTheContentForTheMode() throws {
    let target = try #require(phone.frame(
      from: frame, in: visible, scale: 2, titleHeight: 28, lockedAspect: nil))
    #expect(target == CGRect(x: -360, y: 162, width: 360, height: 668))
    let content = CGSize(width: target.width, height: target.height - 28)
    #expect(phone.matches(content, scale: 2))
    #expect(!phone.matches(target.size, scale: 2))
    let mode = DisplayMode(points: content, scale: 2, rate: 60)
    #expect(mode.width == phone.width && mode.height == phone.height)
    let wide = try #require(phone.oriented(landscape: true).frame(
      from: frame, in: visible, scale: 2, titleHeight: 28, lockedAspect: nil))
    #expect(wide.size == CGSize(width: 640, height: 388))
    #expect(visible.contains(wide))
  }

  @Test func theWholeFrameMustFitWithoutScaling() {
    func fits(_ w: CGFloat, _ h: CGFloat) -> Bool {
      phone.frame(from: frame, in: CGRect(x: 0, y: 0, width: w, height: h), scale: 1,
                  titleHeight: 28, lockedAspect: nil) != nil
    }
    #expect(fits(720, 1308))
    #expect(!fits(720, 1307))
    #expect(!fits(719, 1308))
  }

  @Test func aPresetCannotChangeTheLockedAspect() {
    func fits(_ lock: CGSize) -> Bool {
      phone.frame(from: frame, in: visible, scale: 2, titleHeight: 28, lockedAspect: lock) != nil
    }
    #expect(fits(CGSize(width: 270, height: 480)))
    #expect(!fits(CGSize(width: 270, height: 481)))
    #expect(!fits(CGSize(width: 480, height: 270)))
    #expect(!fits(.zero))
  }

  @Test func windowLimitsIncludeTheTitleBar() {
    let size = CGSize(width: 360, height: 668)
    func fits(minimum: CGSize = .zero, maximum: CGSize? = nil) -> Bool {
      phone.frame(from: frame, in: visible, scale: 2, titleHeight: 28,
                  lockedAspect: nil, minimum: minimum, maximum: maximum) != nil
    }
    #expect(fits(minimum: size, maximum: size))
    #expect(!fits(minimum: CGSize(width: 361, height: 0)))
    #expect(!fits(minimum: CGSize(width: 0, height: 669)))
    #expect(!fits(maximum: CGSize(width: 359, height: 668)))
    #expect(!fits(maximum: CGSize(width: 360, height: 667)))
  }
}
