import Foundation
#if canImport(CoreGraphics)
  import CoreGraphics
#endif

package struct DisplayPreset: Hashable, Sendable {
  package let name: String
  package let width: Int
  package let height: Int

  package var title: String { "\(name) (\(width) × \(height))" }

  /// Android System has a fixed display in guest pixels.
  package static let systemSizes = [
    DisplayPreset(name: "Phone", width: 720, height: 1280),
    DisplayPreset(name: "Tall Phone", width: 1080, height: 2400),
    DisplayPreset(name: "Tablet", width: 1280, height: 800),
    DisplayPreset(name: "Large Tablet", width: 2560, height: 1600),
  ]

  /// App content uses Mac points. At the default interface size each point
  /// is one Android dp, including on Retina displays.
  package static func windowSizes(landscape: Bool) -> [Self] {
    func oriented(_ name: String, _ width: Int, _ height: Int) -> Self {
      Self(name: name, width: landscape ? height : width, height: landscape ? width : height)
    }
    return [
      oriented("Small Phone", 360, 640),
      oriented("Phone", 360, 800),
      oriented("Large Phone", 411, 891),
      oriented("Foldable", 673, 841),
      Self(name: "Small Tablet", width: 960, height: 600),
      Self(name: "Tablet", width: 1280, height: 800),
    ]
  }

  package var size: CGSize { CGSize(width: width, height: height) }

  /// AppKit's limits include the title bar. The aspect lock covers only content.
  package func frame(
    from frame: CGRect, in visible: CGRect, titleHeight: CGFloat,
    lockedAspect: CGSize?, minimum: CGSize = .zero, maximum: CGSize? = nil
  ) -> CGRect? {
    guard titleHeight >= 0 else { return nil }
    if let aspect = lockedAspect {
      guard aspect.width > 0, aspect.height > 0,
        aspect.width * size.height == aspect.height * size.width
      else { return nil }
    }
    let outer = CGSize(width: size.width, height: size.height + titleHeight)
    guard outer.width >= minimum.width, outer.height >= minimum.height,
      outer.width <= visible.width, outer.height <= visible.height
    else { return nil }
    if let maximum, outer.width > maximum.width || outer.height > maximum.height { return nil }
    return WindowGeometry.position(WindowGeometry.centered(outer, in: frame), in: visible)
  }
}
