import AVFoundation
import Foundation
import Testing

@testable import WindowCapture

@Suite(
  "Flake probe", .serialized,
  .enabled(if: ProcessInfo.processInfo.environment["FLAKE_FOLDER"] != nil))
struct FlakeProbe {
  private func say(_ text: String) {
    FileHandle.standardError.write(Data("PROBE\(text)\n".utf8))
  }

  private func write(_ url: URL) async throws -> Int {
    let recorder = try makeRecorder(url)
    try await recorder.appendAndSettle(Pixels(width: 320, height: 240, .red), at: 0)
    try Pixels(width: 320, height: 240, .green).withFrame { try recorder.append($0, at: 50_000) }
    return try await recorder.stop(at: 100_000).frameCount
  }

  private func raw(_ url: URL) async throws -> (Int, Int) {
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    _ = reader.startReading()
    var count = 0
    var bytes = 0
    while let sample = output.copyNextSampleBuffer() {
      count += CMSampleBufferGetNumSamples(sample)
      bytes += CMSampleBufferGetTotalSampleSize(sample)
    }
    return (reader.status == .completed ? count : -count, bytes)
  }

  @Test func writesTheSameSamplesEveryTime() async throws {
    let folder = try TestFolder()
    var tally: [String: Int] = [:]
    for index in 0..<100 {
      let url = folder.file("\(index).mp4")
      do {
        let written = try await write(url)
        let (count, _) = try await raw(url)
        tally["written \(written) raw \(count)", default: 0] += 1
      } catch { tally["\(error)", default: 0] += 1 }
    }
    for (key, value) in tally { say(" serial \(value)x \(key)") }
  }

  @Test func readsOneFileManyTimesAtOnce() async throws {
    let folder = try TestFolder()
    let url = folder.file()
    _ = try await write(url)
    say(" raw \(try await raw(url))")
    for readers in [1, 4, 8, 12, 16, 24, 32] {
      let results = await withTaskGroup(of: String.self) { group in
        for _ in 0..<readers {
          group.addTask {
            do { return "ok \(try await Movie.probe(url))" } catch { return "\(error)" }
          }
        }
        return await group.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
      }
      for (key, value) in results { say(" readers \(readers): \(value)x \(key)") }
    }
  }

  @Test func readsWhileOthersRecord() async throws {
    let folder = try TestFolder()
    let url = folder.file()
    _ = try await write(url)
    for load in [2, 4, 8, 16] {
      let results = await withTaskGroup(of: String.self) { group in
        for index in 0..<load {
          group.addTask {
            do {
              for turn in 0..<5 { _ = try await write(folder.file("\(load)-\(index)-\(turn).mp4")) }
              return "recorded"
            } catch { return "recording: \(error)" }
          }
          group.addTask {
            do {
              for _ in 0..<5 { _ = try await Movie.probe(url) }
              return "read"
            } catch { return "reading: \(error)" }
          }
        }
        return await group.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
      }
      for (key, value) in results { say(" mixed \(load): \(value)x \(key)") }
    }
  }
}
