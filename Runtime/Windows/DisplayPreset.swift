import Foundation

/// Android SDK device profiles, in display pixels. The Dev Phone 1 is the
/// ADP1 profile in devices.xml. The other profiles are in nexus.xml.
package struct DisplayPreset: Hashable, Sendable {
  package let name: String
  package let width: Int
  package let height: Int

  package static let all = [
    DisplayPreset(name: "Android Dev Phone 1", width: 320, height: 480),
    DisplayPreset(name: "Nexus One", width: 480, height: 800),
    DisplayPreset(name: "Galaxy Nexus", width: 720, height: 1280),
    DisplayPreset(name: "Nexus 5", width: 1080, height: 1920),
    DisplayPreset(name: "Pixel 8", width: 1080, height: 2400),
    DisplayPreset(name: "Nexus 7 (2012)", width: 800, height: 1280),
    DisplayPreset(name: "Pixel Tablet", width: 1600, height: 2560),
  ]

  package var title: String { "\(name) – \(width) × \(height) px" }

  package func oriented(landscape: Bool) -> Self {
    guard landscape != (width > height) else { return self }
    return Self(name: name, width: height, height: width)
  }

  package func matches(_ content: CGSize, scale: CGFloat) -> Bool {
    (content.width * scale).rounded() == CGFloat(width)
      && (content.height * scale).rounded() == CGFloat(height)
  }

  /// An enabled choice must give Android the advertised pixels. AppKit's
  /// limits include the title bar, while the aspect lock covers only content.
  package func frame(
    from frame: CGRect, in visible: CGRect, scale: CGFloat, titleHeight: CGFloat,
    lockedAspect: CGSize?, minimum: CGSize = .zero, maximum: CGSize? = nil
  ) -> CGRect? {
    guard scale.isFinite, scale > 0, titleHeight >= 0 else { return nil }
    let pixels = CGSize(width: width, height: height)
    if let aspect = lockedAspect {
      guard aspect.width > 0, aspect.height > 0,
        aspect.width * pixels.height == aspect.height * pixels.width
      else { return nil }
    }
    let result = WindowGeometry.actualSize(
      pixels, scale: scale, frame: frame, visible: visible, titleHeight: titleHeight)
    guard visible.contains(result), result.width >= minimum.width, result.height >= minimum.height
    else { return nil }
    if let maximum, result.width > maximum.width || result.height > maximum.height { return nil }
    return result
  }
}
