#if os(macOS) && DEBUG && SWIFT_PACKAGE
  import CoreGraphics
  import Foundation
  import ImageIO
  import Testing

  @testable import AppLaunchers

  @Suite("Launcher icons")
  struct LauncherIconTests {
    /// What the renderer drew when a person last compared it with Apple's own
    /// icons. To replace one, print `png(image).base64EncodedString()` below.
    static let references = [
      "adaptive": """
      iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAAAXNSR0IArs4c6QAAAERlWElmTU0AKgAAAAgAAYdp\
      AAQAAAABAAAAGgAAAAAAA6ABAAMAAAABAAEAAKACAAQAAAABAAAAIKADAAQAAAABAAAAIAAAAACshmLzAAADf0lE\
      QVRYCeVXS08TURQ+M215ttASShGpMTwSE4wEjC50oXHhhsSVf0F/gGuXrv0B/AwXEFmYsHGjVDTRxEB9tAgtUwl0\
      WgSGzvid23acO3amo0JccEkz93HmfN953TkQnfWhBHBAEBk/NZbfoZdy3g8N3H1yLhKLj1BIjZlKOEKW6SUvYyiq\
      pVrHBtVM3dB3N3eWHm9BoIbfb2RaKVQH7z2djQxemFfCnTOy5r9bWceHb4xS7mHp2aMMNJhOLW4CCsCvRlLjLxRF\
      jTkF/3VuWfBGMXsHJFagy/aE6lIcEpafMDhjsEGsG9OQE1MiwDE/Kbc7QZpz1s0YzTU/nQQUkXDO01OYNzDs0Icl\
      DGS7tPZY1Cx+X8EfQompieJQFQtuxs/jHXvbhSER4FKTAmS/VZ9w5rDLhnsqNJ7QKNWtCwLFaoyye4Ok7UfJAjkm\
      4jVEOTsOJQJ+dc4qO1STriQ3aG7sA80M52iouypUaT+itFIcpcXsZVrVRsiohb1JuO4SmYCDmXuqwLfTyW/0YPol\
      3U6vUzRyVBcBs4t9O3RpoEjpaJnm392g14W0qLO24YCGQARMuJXdPTf2vg4eNhB4R/6CRCx8RLfSa7RR6afcXoK2\
      qn24QKU7x22TWDu0tDwXmyZSazJRoplUHpYf4hppYZulirPZVA75UYIHWsi0gAhEQIW6oZ4yfhxzP8UKJZEXwz06\
      cqC99cwnEIG6IAPD15yNngN2N865SIOMQAQ4BwoosW1ku69eYG4fRKmAsjR9if6iFogA1/XabpIyxTRVjAhItNCO\
      hNOPOilTGKV13AlcNUFGIAIhAGrVKC1kp2g5P0n6MYpHxeeds5yfoRrpRgct5yZo8dOUuJA4b4KMQGXIiiyYtKqd\
      p/m3NylfidPsUJ6SuBG5IrYPemkVtb/weUrIcMj4ag4yZALoZLxe4nvfMEP0CmH4Wo7TROI7pXrLgkAR+bGOEPFV\
      3BbchSEREG2UFwPsi48PnoVqP21W47ASIYC1zJpjzm5vZ7kbQyLAPZwPvn3EN5z90QroavtlF4YzCS1uIG3BU5o0\
      MOxQOwkQd6/cQJ4SNrHuRodsQ0gEsFvj7pUbSFvihCaiKYVuxnCqtEPZ3Nz/+LzQNXp9Se2KXlPUsNS/NWX+9Cna\
      cu3L/UZbbruf9XjdV7z/3/4xcRvoRdIt57WWLPYSOrv7PwF6S053KqgA2QAAAABJRU5ErkJggg==
      """,
      "legacy": """
      iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAAAXNSR0IArs4c6QAAAERlWElmTU0AKgAAAAgAAYdp\
      AAQAAAABAAAAGgAAAAAAA6ABAAMAAAABAAEAAKACAAQAAAABAAAAIKADAAQAAAABAAAAIAAAAACshmLzAAAEk0lE\
      QVRYCeVXS28TSRCu6ZnxA9bBjgNKRA5EPEQEQnFYvFy4RVxygQNw5JYftT+AA/dwgNw4QKIkXpCcwAHJByQWJDsm\
      9nocjx9bXzM12zOxx1qutDTp8lR9X31d/ZgO0a/erCkFgF9ipJ8CCd2jwEIvdugUYxIp3juVSmWlWCzetm17QSmV\
      5XeKn0kYcEqiITdvMBh8qdfre6VS6S/29Q0/Yic2tb29/Xu73d5nghET/dQjWPStVmsfnJwRA0hsFgJ93z8GMOnp\
      9/vaj960J2HAGYiIVDDyg6W5rHY7m82WEmX+pNPzvEoul/uD4b5QOGJwb+3s7KxkMpnSaCRTaXgDc3RyQv7370Sd\
      Dg16Pf3WTqWIzpwh99w5stJp/c6yLAIPejTYGBhylMvlXbzC+4iAQqGAedJNwCKG603+t2/U/fCBuu/fk/fpE/WP\
      jnSsUyhQ9vJlyty6RZnr18m9cIGU4+ikAV1oBzn2+P0pAeQ4zjwvOsGEoGG/T73Pn+no+XNqvX5Nw0ZDbwUR5/Mo\
      O7u7pF69oty9ezT75Am5Fy+OFYEcYQI2IhXgcmWFVIIwciRvcPL2ixfU57IPxCl9MGV2vU4tjsHQZh8/ptTiIlm2\
      LVG6D7ZzuPZMAQhQcQH+169Uf/aM2i9fks/JJ68O0sKGHKNFcNXmnj4ld2EhIoD5I1sx8oPLb0GAPINulzo85/+8\
      eaMXXFJyyYIYLE5gvI8fCRzChz7eIgJMJ4IHx8d0wgtuyKU9VXYzOGYjFpjuu3eaA25JjkGa4REBOinPOR8mGuCz\
      gC6vdtlKJnCaDQyw4AAfFrfwmtiIANMBwAgLjvf8f/vCjEi2gQEWHEktsgh1UmOepGxJBEk+zDg45EFVkMNsEQFw\
      RJK6LqmZmelfEJMxsFFam7HEHMIpvRkemQKpgChWZ89SamkpJDCB02xwAAsO4UMfr0BEAJNyzI+SIVDlcuTevEnW\
      7CxFj5Pk9IhVxaLGgkM40SOHiY4L0ApF5YjP8/TVq5QplwkfnMj+MVkMGzGITd+5Q6krVwgcUlnhNcIjRzG2SbhC\
      ArWk5uZo5tEjZrXJ4rN+7FEcMGLkDifP3L9PuYcPyT5/PswlfGYOOM1FiJuPJ4EhUilS8/OakGtJo7dvSfFXECOV\
      WKxu1NXir2L67l367cEDjSHGSozwIQeg8tsUQL1e7+84AIH4oNh8puf4K5dZXSW/WqVerUaDZlPz2Pk8pS5dIvfG\
      DXJ5ymyumnyO5RADL2zkkOToTQGjRqOxu8hfMDQBhIIYrLikab502NeuUdbz9JkPUoWtls3qC8kINuNl3uMCkAP0\
      yIEWX1durVYbeyU7JegHPvyLRBKDl2LLAODvdDqVpaWlyJUsvgv61Wp1gy+ZLQBlFLDjjyQRBZIoHie/efG1Dg4O\
      Njge1/OwxSsAh9rc3FxdXl7+8/9cTpFIqgASsdHjMnp4eLixvr6+z65wp+k4/BnTIMzZ2tpayefzt/katcBE+h8T\
      TjROdEjBcXoJcJzHlfzSbDb31tbWJv5jkkjGrPBLjPRhsimGLDT0Yk+B/IrufwEVVj3HLMX01wAAAABJRU5ErkJg\
      gg==
      """,
      "white": """
      iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAAAXNSR0IArs4c6QAAAERlWElmTU0AKgAAAAgAAYdp\
      AAQAAAABAAAAGgAAAAAAA6ABAAMAAAABAAEAAKACAAQAAAABAAAAIKADAAQAAAABAAAAIAAAAACshmLzAAAD5ElE\
      QVRYCeWXW0ubQRCGNzEKUesJkeZW0RsR7AlR7wqCF3rX39Af1b/hXYWCgoKgjaCCoF63iOd4AmPSeRbfr/N9jUnt\
      bQc2M7vzzsy7s7shCeF/l1yLBuAXRrpFSOKuP1lo2YlTxnNJWS8sLi5OFgqFd2aX8vl8sV6v53MmCs5qc8VChquZ\
      765Wq/2oVqtbS0tL2zav2viDSKNk+bm5ubcDAwNf2tra3mSL/Mv88fGxfHZ29nl5efm7xUMukSyBnBV/Nzg4+M0Q\
      rxJUA8N2GWgGGpHdpEGVk5OTj0Ziy+BJJ/Ix+vdHobe394slfUXiZoMQFce2dqOixs4OcpLbIIUIfPrwBHLz8/OT\
      dtZvssHMKSbtbWHJh/2c4ONIqWGYpPMpAgZ4rwTaHfpvCqq4CPkY5UA/1UgIpNphxV/bhRGHllrnTuIXyGuP9QRy\
      lqionSi5LhVFsBnd3d3BzjN0dnbG+c3NTbi6ugrX19fJMQgvcspHDSPQuAPmTI5EgdKwLhaLYWJiIkxNTYXh4eHQ\
      19cXN3NxcRGOjo7CxsZG2NnZCbe3t5EYm/EbAOxrMPcdwJlTB3B6scsZxsfHw8LCQhgbGwvt7e2Ju6enJ5RKpTA0\
      NBTvy+bmZuAoKZ7Nl50nOyab361sNKOrqytMT0//UVwsIAQxMBwNMRRTvLThk/YTm+oAAfbVGXPqzNRCdjkyMpLa\
      eQS6D0hwNGA5FooqXrBsB1IEABGU1SRhVyRuJVxOuiVRPs2zOkXAsxP7VgmyCZmTh9Eo1tcAm7oDCiLQD9Z5YpeX\
      l8Q0FTA8y2wughoRShEARKCCpQk8PT0Nh4eH4eHhAVhDwQcGrN8AtnKhvaQI2NOpA2DwjKSx+aJZWVkJ+/v7DUlQ\
      HN/q6mrEKk9WU8MTSN0BHARIfMsgsb29HW/17OxsGB0dDf39/RF6fn4eDg4OwtraWiiXy8lLUh6vfX7WUwSsSE1f\
      MBTXUwTInHtAEb7t/G3nzDl7upQtQCyiXKZ/79DWPQFaw88o8FF8B7RGJ9gxg6RII5zw0sJY/jtCtO4JcO4/RcAx\
      FjalSSgMDtkilQK7CTXcNN2B+/v7zY6OjuiHCMmaEdKuCGiFF2FqGDzpQOp72RztMzMzG/wqyu5ICXxRCr9EjGR5\
      fX19ymKSt5x6huao2kX6bEUq7IhiaG+z9o+jQm5qeNJtfoJ9fHz80274V3sNH6wLpaz/uTmkEJGTjWbnlUrl0+7u\
      Lj/Lk/bjyx4BawjrhUkTIxH/mJgu2qBjMcbsWAztxQjUba1ml+3OjvKHnfnW3t7ei/6Y+HxkVwVp729ma6do2c3w\
      /6nvF/M6XmhM1e0dAAAAAElFTkSuQmCC
      """,
    ]

    @Test(arguments: ["adaptive", "legacy", "white"])
    func rendersLikeTheReference(name: String) throws {
      let image = try LauncherIcon.image(try sample(name), pixels: 32)
      let encoded = try #require(Self.references[name])
      let data = try #require(Data(base64Encoded: encoded))
      let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
      let reference = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
      #expect(reference.width == 32)
      let differences = zip(try pixels(image), try pixels(reference)).map { abs(Int($0) - Int($1)) }
      // Leaves room for another macOS release to smooth edges its own way.
      #expect(differences.max() ?? 255 <= 24)
      #expect(differences.reduce(0, +) <= 2 * differences.count)
    }

    @Test(arguments: [16, 32, 64, 128, 256, 512, 1024])
    func theShapeHasMacMarginsAndCorners(side: Int) throws {
      let image = try LauncherIcon.image(try sample("adaptive"), pixels: side)
      #expect(image.width == side)
      #expect(image.height == side)
      let bytes = try pixels(image)
      func alpha(_ x: Int, _ y: Int) -> Int { Int(bytes[(y * side + x) * 4 + 3]) }
      let margin = (1024 - LauncherIcon.body(pixels: side)) / 2 * CGFloat(side) / 1024
      let first = Int(margin.rounded(.up))
      let last = side - 1 - first
      let middle = side / 2
      for (x, y) in [(first, middle), (last, middle), (middle, first), (middle, last)] {
        #expect(alpha(x, y) == 255)
      }
      // Outside there is at most a faint shadow, and the corners are cut away.
      for (x, y) in [(first - 2, middle), (last + 2, middle), (middle, first - 2)]
      where x >= 0 && y >= 0 {
        #expect(alpha(x, y) < 64)
      }
      #expect(alpha(0, 0) == 0)
      #expect(alpha(first, first) < 64)
      #expect(alpha(last, last) < 64)
      if side >= 128 {
        // The shadow falls downwards.
        #expect(alpha(middle, last + 3) > alpha(middle, first - 3))
      }
    }

    @Test func anAdaptiveIconFillsTheShapeAndALegacyOneSitsOnAPlate() throws {
      let side = 256
      let square = try drawPNG(192) { context, box in
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(box)
      }
      func colour(adaptive: Bool, x: Int) throws -> [UInt8] {
        let image = try LauncherIcon.image(
          AndroidIcon(png: square, adaptive: adaptive), pixels: side)
        let offset = (side / 2 * side + x) * 4
        return Array(try pixels(image)[offset..<offset + 3])
      }
      // Just inside the left edge of the body, then the centre.
      try #expect(colour(adaptive: true, x: 30) == [255, 0, 0])
      let plate = try colour(adaptive: false, x: 30)
      #expect(plate.allSatisfy { $0 > 220 } && Set(plate).count == 1)
      try #expect(colour(adaptive: false, x: side / 2) == [255, 0, 0])
    }

    @Test func aWideIconIsNotStretched() throws {
      let context = try #require(
        CGContext(
          data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
      let wide = try #require(context.makeImage())
      let image = try LauncherIcon.image(
        AndroidIcon(png: try png(wide), adaptive: false), pixels: 256)
      let bytes = try pixels(image)
      func isBlue(_ x: Int, _ y: Int) -> Bool {
        let pixel = bytes[((y * 256 + x) * 4)...]
        return pixel.first! < 60 && pixel.dropFirst(2).first! > 200
      }
      let across = (0..<256).filter { isBlue($0, 128) }.count
      let down = (0..<256).filter { isBlue(128, $0) }.count
      #expect(abs(across - 2 * down) <= 4)
    }

    @Test func theFileHoldsEverySizeAtBothScales() throws {
      let data = try LauncherIcon.icns(try sample("adaptive"))
      let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
      #expect(CGImageSourceGetType(source) as String? == "com.apple.icns")
      let sizes = try (0..<CGImageSourceGetCount(source)).map { index in
        let properties = try #require(
          CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])
        let pixels = try #require(properties[kCGImagePropertyPixelWidth] as? Int)
        let dpi = try #require(properties[kCGImagePropertyDPIWidth] as? Double)
        return "\(pixels)@\(Int(dpi / 72))"
      }
      let expected = [16, 32, 128, 256, 512].flatMap { ["\($0)@1", "\($0 * 2)@2"] }
      #expect(Set(sizes) == Set(expected))
      // The tamper check relies on the same input giving the same bytes.
      try #expect(LauncherIcon.icns(sample("adaptive")) == data)
    }

    @Test func unusableImagesAreRefused() throws {
      let huge = try drawPNG(2049) { _, _ in }
      for data in [Data(), Data("not a picture".utf8), huge] {
        #expect(throws: AppLauncherError.invalidIcon) {
          try LauncherIcon.image(AndroidIcon(png: data, adaptive: true), pixels: 32)
        }
      }
    }

    @Test func theBadgeMarksOnlyNamedLaunchers() async throws {
      let cache = LauncherIconCache(previewPixels: 32)
      let icon = try sample("adaptive")
      let plain = try await cache.render(icon, package: "a", version: 1)
      let badged = try await cache.render(icon, package: "a", version: 1, badge: owner)
      #expect(await cache.renderCount == 2)
      try #expect(pixels(plain.preview) == pixels(badged.preview))
      var app = notes()
      #expect(badged.icns(for: app) == plain.icns)
      app.instanceName = "Work"
      #expect(badged.icns(for: app) != plain.icns)
      #expect(plain.icns(for: app) == plain.icns)
      try #expect(badged.icns(for: app) == LauncherIcon.icns(icon, badge: owner))
    }

    @Test func theCacheFollowsVersionAndContent() async throws {
      let cache = LauncherIconCache(previewPixels: 32)
      let first = try sample("adaptive")
      let second = try sample("legacy")
      _ = try await cache.render(first, package: "a", version: 1)
      _ = try await cache.render(first, package: "a", version: 1)
      #expect(await cache.renderCount == 1)
      _ = try await cache.render(first, package: "a", version: 2)
      #expect(await cache.renderCount == 2)
      let changed = try await cache.render(second, package: "a", version: 2)
      #expect(await cache.renderCount == 3)
      try #expect(changed.icns == LauncherIcon.icns(second))
      _ = try await cache.render(first, package: "b", version: 2)
      await cache.keep(["b"])
      _ = try await cache.render(first, package: "b", version: 2)
      #expect(await cache.renderCount == 4)
      _ = try await cache.render(second, package: "a", version: 2)
      #expect(await cache.renderCount == 5)
    }

    private func sample(_ name: String) throws -> AndroidIcon {
      let data = try drawPNG(name == "adaptive" ? 824 : 192) { context, box in
        let side = box.width
        switch name {
        case "adaptive":
          context.setFillColor(CGColor(srgbRed: 0.1, green: 0.4, blue: 0.7, alpha: 1))
          context.fill(box)
          context.setFillColor(CGColor(srgbRed: 1, green: 0.8, blue: 0.2, alpha: 1))
          context.fillEllipse(in: box.insetBy(dx: side * 0.28, dy: side * 0.28))
        case "legacy":
          context.setFillColor(CGColor(srgbRed: 0.8, green: 0.2, blue: 0.2, alpha: 1))
          context.fillEllipse(in: box.insetBy(dx: side * 0.04, dy: side * 0.04))
        default:
          context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
          context.fillEllipse(in: box.insetBy(dx: side * 0.2, dy: side * 0.2))
        }
      }
      return AndroidIcon(png: data, adaptive: name == "adaptive")
    }
  }
#endif
