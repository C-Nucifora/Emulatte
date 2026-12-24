import Darwin
import Foundation
import ImageStore
import Synchronization

/// ImageRelease omits sizes. Keep the last successful response for each file
/// during one release check. Read them only after the store accepts the pair.
final class ImageSourcePreview: ImageTransport {
  private struct Record: Encodable {
    var manifest = Data()
    var signature = Data()
  }

  private let transport: any ImageTransport
  private let record = Mutex(Record())

  init(_ transport: any ImageTransport) { self.transport = transport }

  func get(
    _ request: URLRequest, response: (HTTPURLResponse) throws -> Int,
    body: (Data) throws -> Void
  ) async throws {
    var data = Data()
    try await transport.get(request, response: response) { bytes in
      try body(bytes)
      data.append(bytes)
    }
    record.withLock { pair in
      if request.url?.lastPathComponent == "manifest.json" {
        pair.manifest = data
      } else {
        pair.signature = data
      }
    }
  }

  private struct Package: Decodable {
    struct File: Decodable {
      struct Chunk: Decodable {
        let size: Int
        let zero: Bool?
        let compressedSize: Int?
        let compressedSha256: String?
      }
      let chunks: [Chunk]
    }
    let files: [File]
  }

  /// Estimate a clean install on this volume. The store checks again before
  /// downloading and credits any chunks and images it can reuse.
  func sizes(on support: URL) throws -> (download: Int, space: Int) {
    let pair = record.withLock { $0 }
    guard let package = try? JSONDecoder().decode(Package.self, from: pair.manifest) else {
      throw ImageStoreError.badManifest
    }
    try PlayerPaths.privateDirectory(support)
    var volume = statfs()
    guard statfs(support.path, &volume) == 0, volume.f_bsize > 0 else {
      throw ImageStoreError.storage
    }
    let block = Int(volume.f_bsize)
    func allocated(_ count: Int) -> Int { (count + block - 1) / block * block }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    var space = try allocated(encoder.encode(pair).count)
    var download = 0
    var seen = Set<String>()
    for file in package.files {
      var offset = 0
      var end = 0
      for chunk in file.chunks {
        try Task.checkCancellation()
        defer { offset += chunk.size }
        if chunk.zero == true { continue }
        guard let hash = chunk.compressedSha256, let size = chunk.compressedSize else {
          throw ImageStoreError.badManifest
        }
        if seen.insert(hash).inserted {
          download += size
          space += allocated(size)
        }
        // Repeated data takes space at each offset. Adjacent writes can share a block.
        let start = max(end, offset / block * block)
        end = allocated(offset + chunk.size)
        space += end - start
      }
    }
    return (download, space)
  }
}
