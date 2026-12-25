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

  private var known: URL {
    URL(filePath: ProcessInfo.processInfo.environment["FLAKE_FOLDER"]!).appending(path: "known.mp4")
  }

  @Test func writesKnownMovie() async throws {
    say(" known \(try await write(known)) raw \(try await raw(known))")
  }

  private func read(_ label: String, _ readers: Int) async {
    let results = await withTaskGroup(of: String.self) { group in
      for _ in 0..<readers {
        group.addTask {
          do { return "ok \(try await Movie.probe(known))" } catch { return "\(error)" }
        }
      }
      return await group.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
    }
    for (key, value) in results { say(" \(label) readers \(readers): \(value)x \(key)") }
  }

  @Test func readsKnownMovie() async throws {
    let label = ProcessInfo.processInfo.environment["FLAKE_LABEL"] ?? ""
    for _ in 0..<5 { await read(label, 16) }
  }

  @Test func readsWhileEncodersAreHeld() async throws {
    let folder = try TestFolder()
    var held: [WindowRecorder] = []
    for index in 0..<64 {
      do {
        let recorder = try makeRecorder(folder.file("\(index).mp4"))
        try Pixels(width: 320, height: 240, .red).withFrame { try recorder.append($0, at: 0) }
        try await Task.sleep(for: .milliseconds(50))
        guard recorder.isRecording else {
          do { _ = try await recorder.stop(at: 1) } catch { say(" stopped at \(index): \(error)") }
          break
        }
        held.append(recorder)
      } catch {
        say(" refused at \(index): \(error)")
        break
      }
      if [4, 8, 16, 24].contains(held.count) { await read("held \(held.count)", 4) }
    }
    say(" held \(held.count)")
    for readers in [1, 4, 8] { await read("held all", readers) }
    for recorder in held { _ = try? await recorder.stop(at: 1) }
  }
}
