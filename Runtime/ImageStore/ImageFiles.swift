import Foundation

/// The files the downloader can leave behind, including an interrupted install.
package enum ImageFiles {
  package static let names = [
    "boot.img", "init_boot.img", "super.img", "userdata.img", "vbmeta.img",
    "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img", "vendor_boot.img",
  ]

  package static let record = "installed.json"

  package enum Folder: String, CaseIterable {
    case stage = "Staging"
    case current = "Images"
    case cache = "Chunks"

    package func url(in root: URL) -> URL { root.appending(path: rawValue) }

    package func owns(_ name: String) -> Bool {
      switch self {
      case .stage, .current:
        return name == record || names.contains(name)
      case .cache:
        let chunk = name.hasSuffix(".part") ? String(name.dropLast(5)) : name
        let digest = chunk.dropLast(3)
        return chunk.hasSuffix(".xz") && digest.utf8.count == 64
          && digest.allSatisfy { $0.isASCII && $0.isHexDigit }
      }
    }
  }
}
