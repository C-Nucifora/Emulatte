import CryptoKit
import Foundation
import Testing

@testable import ImageStore

@Suite("Signed manifest fields")
struct ManifestConformanceTests {
  private typealias Object = [String: Any]

  /// The signed format describes lengths and digests. Reading it needs no image files.
  private struct Package {
    let fixture: Fixture
    let patch: Object = ["system": "2026-12-01", "vendor": "2026-11-05", "boot": "2026-12-05"]
    let android: Object
    let chunk: Object
    let file: Object
    let header: Object

    init() throws {
      let digest = String(repeating: "a", count: 64)
      fixture = try Fixture()
      android = [
        "avbKeySha256": digest, "fingerprint": "a/b/c:17/T/1:user/release-keys",
        "rollbackIndex": 1, "securityPatch": patch,
      ]
      chunk = ["size": 1, "compressedSize": 1, "compressedSha256": digest]
      file = ["name": "boot.img", "size": 1, "sha256": digest, "chunks": [chunk]]
      let files: [Object] = Manifest.names.map { name in
        ["name": name, "size": 1, "sha256": digest, "chunks": [["size": 1, "zero": true] as Object]]
      }
      let listing = Manifest.names.map { "\($0)\0\(digest)\n" }.joined()
      header = [
        "kind": "emulatte-android-image", "format": 1, "version": "1",
        "architecture": "arm64", "compression": "xz", "minimumAppVersion": "1.2",
        "sequence": 1, "minimumReplaceableSequence": 1, "chunkSize": 1,
        "android": android, "files": files, "identity": SHA256.hash(data: Data(listing.utf8)).hex,
      ]
    }

    func read(_ bytes: Data) throws -> Manifest {
      try Manifest(
        bytes: bytes, signature: fixture.signature(bytes),
        keys: [fixture.key.publicKey], appVersion: "1.2")
    }

    func read(_ object: Object) throws -> Manifest {
      try read(JSONSerialization.data(withJSONObject: object))
    }

    func replacingFirstFile(_ first: Object) throws -> Object {
      var updated = header
      var files = try #require(updated["files"] as? [Object])
      files[0] = first
      updated["files"] = files
      return updated
    }
  }

  @Test(arguments: ["[", #"{"a":"#])
  func deepJSON(_ opening: String) throws {
    let data = Data(String(repeating: opening, count: 513).utf8)
    let package = try Package()
    #expect(throws: ImageStoreError.badManifest) { try package.read(data) }
    #expect(throws: ImageStoreError.badSignature) {
      try Manifest(bytes: data, signature: Data(), keys: [], appVersion: nil)
    }
  }

  @Test func requiredMembers() throws {
    let package = try Package()
    let release = try package.read(package.header)
    #expect(release.release.sequence == 1 && release.images.count == 9)
    let data = try package.read(package.replacingFirstFile(package.file))
    guard case .data(let chunk) = data.images[0].extents.first else {
      Issue.record("Expected a compressed chunk in the first file.")
      return
    }
    #expect(chunk.size == 1 && chunk.compressedSize == 1)

    func check(_ object: Object, inManifest: (Object) throws -> Object) throws {
      for name in object.keys.sorted() {
        var partial = object
        partial.removeValue(forKey: name)
        let missing = try inManifest(partial)
        #expect(throws: ImageStoreError.badManifest, "missing \(name)") { try package.read(missing) }
        partial[name] = NSNull()
        let null = try inManifest(partial)
        #expect(throws: ImageStoreError.badManifest, "null \(name)") { try package.read(null) }
      }
    }
    try check(package.header) { $0 }
    try check(package.android) { android in
      var header = package.header
      header["android"] = android
      return header
    }
    try check(package.patch) { patch in
      var header = package.header
      var android = package.android
      android["securityPatch"] = patch
      header["android"] = android
      return header
    }
    try check(package.file, inManifest: package.replacingFirstFile)
    try check(package.chunk) { chunk in
      var file = package.file
      file["chunks"] = [chunk]
      return try package.replacingFirstFile(file)
    }
  }

  @Test func acceptedHeaderBounds() throws {
    let package = try Package()
    for key in ["sequence", "chunkSize", "minimumReplaceableSequence"] {
      let maximum = key == "chunkSize" ? 256 << 20 : 1 << 53
      for number in [0, 1, 2, maximum - 1, maximum, maximum + 1] {
        var header = package.header
        if key == "minimumReplaceableSequence" { header["sequence"] = maximum }
        header[key] = number
        if (1...maximum).contains(number) {
          let result = try package.read(header)
          #expect(result.images.map(\.name) == Manifest.names)
        } else {
          #expect(throws: ImageStoreError.badManifest, "\(key) = \(number)") {
            try package.read(header)
          }
        }
      }
    }
    for count in [0, 1, 2, 63, 64, 65] {
      var header = package.header
      let version = String(repeating: "📖", count: count)
      header["version"] = version
      if (1...64).contains(count) {
        #expect(try package.read(header).release.version == version)
      } else {
        #expect(throws: ImageStoreError.badManifest) { try package.read(header) }
      }
    }
  }

  @Test func fileAndChunkCounts() throws {
    let package = try Package()
    let files = try #require(package.header["files"] as? [Object])
    for count in [8, 9, 10] {
      var header = package.header
      header["files"] = Array((files + [package.file]).prefix(count))
      if count == 9 {
        #expect(try package.read(header).images.count == count)
      } else {
        #expect(throws: ImageStoreError.badManifest) { try package.read(header) }
      }
    }
    for count in [1, 2, 3] {
      var file = package.file
      file["size"] = 2
      file["chunks"] = Array(repeating: package.chunk, count: count)
      let header = try package.replacingFirstFile(file)
      if count == 2 {
        #expect(try package.read(header).images[0].extents.count == count)
      } else {
        #expect(throws: ImageStoreError.badManifest) { try package.read(header) }
      }
    }
  }

  @Test func lastChunkAndCompressedSize() throws {
    let package = try Package()
    // One full 64-byte hole followed by a one-byte tail.
    for size in [0, 1, 2, 4096, 4097, 4098] {
      var tail = package.chunk
      tail["compressedSize"] = size
      var file = package.file
      file["size"] = 65
      file["chunks"] = [["size": 64, "zero": true] as Object, tail]
      var header = try package.replacingFirstFile(file)
      header["chunkSize"] = 64
      if (1...4097).contains(size) {
        let image = try package.read(header).images[0]
        guard case .hole(64) = image.extents.first, case .data(let last) = image.extents.last else {
          Issue.record("Expected a hole followed by one data chunk.")
          return
        }
        #expect(last.size == 1 && last.compressedSize == size)
      } else {
        #expect(throws: ImageStoreError.badManifest) { try package.read(header) }
      }
    }
  }

  @Test func androidBuildBounds() throws {
    let package = try Package()
    let maximum = 1 << 53
    for index in [0, 1, 2, maximum - 1, maximum, maximum + 1] {
      var android = package.android
      android["rollbackIndex"] = index
      var header = package.header
      header["android"] = android
      if (1...maximum).contains(index) {
        #expect(try package.read(header).release.android.rollbackIndex == index)
      } else {
        #expect(throws: ImageStoreError.badManifest) { try package.read(header) }
      }
    }
    for count in [254, 255, 256] {
      var android = package.android
      let prefix = "a/b/c:17/T/1:user/"
      let fingerprint = prefix + String(repeating: "x", count: count - prefix.utf8.count)
      android["fingerprint"] = fingerprint
      var header = package.header
      header["android"] = android
      if count <= 255 {
        #expect(try package.read(header).release.android.fingerprint == fingerprint)
      } else {
        #expect(throws: ImageStoreError.badManifest) { try package.read(header) }
      }
    }
  }

  @Test func incompleteSignedJSON() throws {
    let package = try Package()
    for prefix in ["{", #"{"files":["#, #"{"files":[{"chunks":["#, #"{"files":[{"chunks":[{"size":"#] {
      #expect(throws: ImageStoreError.badManifest, "\(prefix)") {
        try package.read(Data(prefix.utf8))
      }
    }
  }
}
