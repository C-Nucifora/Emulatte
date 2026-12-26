import AVFoundation
import AppKit
import CoreVideo
import IOSurface
import Testing
import TestSupport

@testable import WindowCapture

@Suite("Recording")
struct RecorderTests {
  private let folder: TestFolder

  init() throws {
    folder = try TestFolder()
  }

  private var url: URL { folder.file() }

  private func solid(_ color: Color, _ width: Int = 320, _ height: Int = 240) -> Pixels {
    Pixels(width: width, height: height, color)
  }

  @Test func keepsIrregularFrameTimesAndHoldsTheLastPictureUntilStop() async throws {
    let recorder = try makeRecorder(url)
    try await recorder.appendAndSettle(solid(.red), at: 100)
    try await recorder.appendAndSettle(solid(.green), at: 100.1)
    try await recorder.appendAndSettle(solid(.blue), at: 101.5)
    let summary = try await recorder.stopAndWait(at: 103)

    #expect(!recorder.isRecording)
    #expect(summary.url == url)
    #expect(summary.frameCount == 4)
    #expect(summary.droppedFrames == 0)
    #expect(abs(summary.duration - 3) < 0.001)

    let movie = try await Movie.read(url)
    #expect(movie.width == 320)
    #expect(movie.height == 240)
    #expect(movie.codec == kCMVideoCodecType_H264)
    #expect(abs(movie.duration - 3) < 0.05)
    movie.expectTimes([0, 0.1, 1.5, 3 - 1.0 / 60])
    movie.expectColors([.red, .green, .blue, .blue])
  }

  @Test func keepsColorsInTheirPlaces() async throws {
    let recorder = try makeRecorder(url)
    try await recorder.appendAndSettle(.quarters(width: 320, height: 240), at: 0)
    _ = try await recorder.stopAndWait(at: 0.5)

    let frame = try #require(try await Movie.read(url).frames.first)
    for (x, y, expected) in [
      (80, 60, Color.red), (240, 60, .green), (240, 180, .blue), (80, 180, .white),
    ] {
      let actual = frame.color(x, y)
      #expect(actual.isClose(to: expected), "\(actual) at \(x), \(y)")
    }
  }

  @Test func fitsRotatedAndResizedFramesIntoTheStartingSize() async throws {
    let recorder = try makeRecorder(url)
    try await recorder.appendAndSettle(solid(.red), at: 0)
    // Portrait: scaled to 180 by 240 with bars at the sides.
    try await recorder.appendAndSettle(solid(.green, 480, 640), at: 1)
    // Wider: scaled to 320 by 160 with bars above and below.
    try await recorder.appendAndSettle(solid(.blue, 640, 320), at: 2)
    // Smaller with the same shape: scaled up to fill the movie.
    try await recorder.appendAndSettle(solid(.white, 160, 120), at: 3)
    _ = try await recorder.stopAndWait(at: 4)

    let movie = try await Movie.read(url)
    #expect(movie.width == 320)
    #expect(movie.height == 240)
    #expect(movie.frames.count == 5)
    guard movie.frames.count == 5 else { return }
    let portrait = movie.frames[1]
    #expect(portrait.color(160, 120).isClose(to: .green))
    #expect(portrait.color(80, 120).isClose(to: .green))
    #expect(portrait.color(40, 120).isClose(to: .black))
    #expect(portrait.color(280, 120).isClose(to: .black))
    let wide = movie.frames[2]
    #expect(wide.color(8, 120).isClose(to: .blue))
    #expect(wide.color(160, 16).isClose(to: .black))
    #expect(wide.color(160, 224).isClose(to: .black))
    let small = movie.frames[3]
    for (x, y) in [(8, 8), (312, 8), (8, 232), (312, 232)] {
      #expect(small.color(x, y).isClose(to: .white))
    }
  }

  @Test func placesFramesWithoutResamplingAnOddSize() {
    func place(_ width: Int, _ height: Int, _ movieWidth: Int, _ movieHeight: Int) -> [Int] {
      let result = FrameBuffers.placement(width, height, in: movieWidth, movieHeight)
      return [result.x, result.y, result.width, result.height]
    }
    #expect(place(321, 241, 322, 242) == [0, 0, 321, 241])
    #expect(place(240, 320, 320, 240) == [70, 0, 180, 240])
    #expect(place(640, 480, 320, 240) == [0, 0, 320, 240])
    #expect(place(16_000, 2, 320, 240) == [0, 119, 320, 1])
  }

  @Test func roundsAnOddMovieSizeUp() async throws {
    let recorder = try makeRecorder(url, width: 321, height: 241)
    #expect(recorder.width == 322)
    #expect(recorder.height == 242)
    try await recorder.appendAndSettle(solid(.red, 321, 241), at: 0)
    _ = try await recorder.stopAndWait(at: 1)
    let movie = try await Movie.read(url)
    #expect(movie.width == 322)
    #expect(movie.height == 242)
  }

  @Test func leavesPausedTimeOutAndShowsTheCurrentPictureOnResume() async throws {
    let recorder = try makeRecorder(url)
    try await recorder.appendAndSettle(solid(.red), at: 0)
    recorder.pause(at: 1)
    #expect(recorder.isPaused)
    try solid(.blue).withFrame { try recorder.append($0, at: 4) }
    try solid(.green).withFrame { try recorder.append($0, at: 5) }
    #expect(recorder.frameCount == 1)
    recorder.resume(at: 10)
    #expect(!recorder.isPaused)
    try await recorder.waitForFrames(2)
    let summary = try await recorder.stopAndWait(at: 11)

    #expect(summary.droppedFrames == 0)
    #expect(abs(summary.duration - 2) < 0.001)
    let movie = try await Movie.read(url)
    #expect(abs(movie.duration - 2) < 0.05)
    movie.expectTimes([0, 1, 2 - 1.0 / 60])
    movie.expectColors([.red, .green, .green])
  }

  @Test func endsAtThePauseWhenStoppedWhilePaused() async throws {
    let recorder = try makeRecorder(url)
    try await recorder.appendAndSettle(solid(.red), at: 0)
    recorder.pause(at: 2)
    try solid(.green).withFrame { try recorder.append($0, at: 3) }
    let summary = try await recorder.stopAndWait(at: 60)

    #expect(abs(summary.duration - 2) < 0.001)
    let movie = try await Movie.read(url)
    #expect(abs(movie.duration - 2) < 0.05)
    movie.expectColors([.red, .red])
  }

  @Test func startsTheMovieAtResumeWhenPausedFromTheStart() async throws {
    let recorder = try makeRecorder(url)
    recorder.pause(at: 0)
    try solid(.green).withFrame { try recorder.append($0, at: 1) }
    recorder.resume(at: 5)
    try await recorder.waitForFrames(1)
    let summary = try await recorder.stopAndWait(at: 6)

    #expect(abs(summary.duration - 1) < 0.001)
    try await Movie.read(url).expectColors([.green, .green])
  }

  @Test func dropsReplacedFramesUnderBackPressureAndCountsThem() async throws {
    let gate = Flag(true)
    defer { gate.value = true }
    let recorder = try makeRecorder(url, inputGate: { gate.value })
    try await recorder.appendAndSettle(solid(.red), at: 0)
    gate.value = false
    for (index, color) in [Color.white, .black, .white, .blue].enumerated() {
      try solid(color).withFrame { try recorder.append($0, at: Double(index + 1)) }
    }
    #expect(recorder.droppedFrames == 3)
    #expect(recorder.frameCount == 1)
    gate.value = true
    // No further frame arrives. The waiting one still gets written.
    try await recorder.waitForFrames(2)
    let summary = try await recorder.stopAndWait(at: 5)

    #expect(summary.droppedFrames == 3)
    #expect(summary.frameCount == 3)
    let movie = try await Movie.read(url)
    movie.expectTimes([0, 4, 5 - 1.0 / 60])
    movie.expectColors([.red, .blue, .blue])
  }

  @Test func stopWritesTheFrameThatIsStillWaiting() async throws {
    let gate = Flag(false)
    defer { gate.value = true }
    let recorder = try makeRecorder(url, inputGate: { gate.value })
    try solid(.red).withFrame { try recorder.append($0, at: 0) }
    try solid(.green).withFrame { try recorder.append($0, at: 1) }
    gate.value = true
    let summary = try await recorder.stopAndWait(at: 2)

    #expect(summary.droppedFrames == 1)
    let movie = try await Movie.read(url)
    // The first sample stays at the start even when a later picture replaces it.
    movie.expectTimes([0, 2 - 1.0 / 60])
    movie.expectColors([.green, .green])
  }

  /// The test can give up on a blocked caller, but cannot interrupt its
  /// thread. Release any encoder gate on the way out, even on timeout.
  @discardableResult
  private func onOwnThread(_ body: @escaping @Sendable () -> Void) async throws -> Duration {
    try await bounded {
      await withCheckedContinuation { done in // test-wait-ok Bounded, and another thread does the blocking.
        Thread.detachNewThread {
          let start = ContinuousClock.now
          body()
          done.resume(returning: start.duration(to: .now))
        }
      }
    }
  }

  /// For a stuck encoder. The observer blocks the posting thread, so this posts
  /// from a thread that the test can give up on.
  @discardableResult
  @MainActor private func quit(_ notifications: NotificationCenter) async throws -> Duration {
    let name = NSApplication.willTerminateNotification
    return try await onOwnThread { notifications.post(name: name, object: nil) }
  }

  @Test func stoppingHoldsUpNoOtherCallerWhileTheEncoderIsBusy() async throws {
    let gate = Flag(true)
    defer { gate.value = true }
    let recorder = try makeRecorder(url, inputGate: { gate.value })
    try await recorder.appendAndSettle(solid(.red), at: 0)
    gate.value = false
    try solid(.green).withFrame { try recorder.append($0, at: 1) }
    let stopping = Task { try await recorder.stop(at: 2) }
    // The render queue still delivers frames and the menu asks for the state.
    let late = solid(.blue)
    try await onOwnThread {
      while recorder.isRecording {
        if gate.value { return }  // The test gave up.
        Thread.sleep(forTimeInterval: 0.005) // test-wait-ok Polls on its own thread until the gate opens.
      }
      try? late.withFrame { try recorder.append($0, at: 3) }
    }
    gate.value = true
    let summary = try await bounded { try await stopping.value }
    #expect(summary.frameCount == 3)
    try await Movie.read(url).expectColors([.red, .green, .green])
  }

  @Test func releasingARecorderDoesNotWaitForTheEncoder() async throws {
    final class Owner: @unchecked Sendable {
      var recorder: WindowRecorder?
      init(_ recorder: WindowRecorder) { self.recorder = recorder }
    }
    let gate = Flag(true)
    defer { gate.value = true }
    let owner = Owner(try makeRecorder(url, now: { 3 }, inputGate: { gate.value }))
    try await owner.recorder?.appendAndSettle(solid(.red), at: 0)
    gate.value = false
    try solid(.green).withFrame { try owner.recorder?.append($0, at: 1) }
    let ending = try #require(owner.recorder?.ending)
    try await onOwnThread { owner.recorder = nil }
    gate.value = true
    let summary = try await bounded { try await ending.value() }
    #expect(summary.frameCount == 3)
    try await Movie.read(url).expectColors([.red, .green, .green])
  }

  @Test func keepsAStillStretchOfManyHours() async throws {
    try await recordStillStretch(makeRecorder(url), codec: kCMVideoCodecType_H264)
  }

  /// The only test that takes hardware encoder sessions, one for each codec. A
  /// Mac without a free one has to say so when the recording starts.
  @Test(arguments: [RecordingOptions.Codec.h264, .hevc])
  func recordsOnTheHardwareEncoder(codec: RecordingOptions.Codec) async throws {
    let recorder: WindowRecorder
    do {
      recorder = try makeRecorder(url, options: RecordingOptions(codec: codec))
    } catch CaptureError.hardwareEncoderUnavailable {
      print("CaptureTests: no free hardware \(codec) encoder")
      #expect(!FileManager.default.fileExists(atPath: url.path))
      return
    }
    try await recordStillStretch(
      recorder, codec: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC)
  }

  private func recordStillStretch(_ recorder: WindowRecorder, codec: FourCharCode) async throws {
    try await recorder.appendAndSettle(solid(.red), at: 0)
    try solid(.green).withFrame { try recorder.append($0, at: 50_000) }
    let summary = try await recorder.stopAndWait(at: 100_000)
    #expect(abs(summary.duration - 100_000) < 0.001)
    let movie = try await Movie.read(url)
    #expect(movie.codec == codec)
    #expect(abs(movie.duration - 100_000) < 0.05)
    let times = movie.frames.map(\.time)
    #expect(times.count == summary.frameCount)
    #expect(zip(times, times.dropFirst()).allSatisfy { $1 > $0 && $1 - $0 < 3_600.01 })
    #expect(times.contains { abs($0 - 50_000) < 0.002 })
    let last = try #require(times.last)
    #expect(abs(last - (100_000 - 1.0 / 60)) < 0.002)
    for frame in movie.frames {
      let color = frame.color(frame.width / 2, frame.height / 2)
      #expect(color.isClose(to: frame.time < 49_999 ? .red : .green), "\(color) at \(frame.time)")
    }
  }

  @Test func copiesBorrowedMemoryBeforeReturning() async throws {
    let recorder = try makeRecorder(url)
    let surface = try solid(.red).surface()
    try recorder.append(CaptureFrame(surface: surface), at: 0)
    // The producer refills the surface as soon as the call returns.
    #expect(surface.lock(options: [], seed: nil) == 0)
    memset(surface.baseAddress, 0, surface.bytesPerRow * surface.height)
    surface.unlock(options: [], seed: nil)
    try await recorder.waitForFrames(1)
    _ = try await recorder.stopAndWait(at: 1)

    try await Movie.read(url).expectColors([.red, .red])
  }

  @Test func takesHandedOverPixelBuffersOfAnySize() async throws {
    let recorder = try makeRecorder(url)
    try recorder.append(CaptureFrame(pixelBuffer: solid(.green).pixelBuffer()), at: 0)
    try await recorder.waitForFrames(1)
    try recorder.append(CaptureFrame(pixelBuffer: solid(.blue, 640, 480).pixelBuffer()), at: 1)
    try await recorder.waitForFrames(2)
    _ = try await recorder.stopAndWait(at: 2)

    try await Movie.read(url).expectColors([.green, .blue, .blue])
  }

  @Test func passesAHandedOverBufferOfTheMovieSizeThrough() throws {
    let buffers = try FrameBuffers(width: 320, height: 240)
    let owned = try solid(.red).pixelBuffer()
    #expect(try buffers.buffer(for: CaptureFrame(pixelBuffer: owned)) === owned)
    #expect(try buffers.buffer(for: CaptureFrame(surface: solid(.red).surface())) !== owned)
  }

  @Test func recordsHEVC() async throws {
    let recorder = try makeRecorder(url, options: TestEncoder.options(.hevc))
    try await recorder.appendAndSettle(solid(.green), at: 0)
    _ = try await recorder.stopAndWait(at: 1)

    let movie = try await Movie.read(url)
    #expect(movie.codec == kCMVideoCodecType_HEVC)
    #expect(abs(movie.duration - 1) < 0.05)
    movie.expectColors([.green, .green])
  }

  @Test func givesASingleFrameOneFrameOfLength() async throws {
    let recorder = try makeRecorder(url)
    try await recorder.appendAndSettle(solid(.red), at: 7)
    let summary = try await recorder.stopAndWait(at: 7)

    #expect(summary.frameCount == 1)
    #expect(abs(summary.duration - 1.0 / 60) < 0.001)
    #expect(try await Movie.read(url).frames.count == 1)
  }

  @Test func removesTheFileWhenNothingWasRecorded() async throws {
    let recorder = try makeRecorder(url)
    await #expect(throws: CaptureError.noFrames) { _ = try await recorder.stopAndWait(at: 1) }
    await #expect(throws: CaptureError.noFrames) { _ = try await recorder.stopAndWait(at: 2) }
    #expect(!FileManager.default.fileExists(atPath: url.path))
  }

  @Test func ignoresFramesAndReturnsTheSameResultAfterStopping() async throws {
    let recorder = try makeRecorder(url)
    try await recorder.appendAndSettle(solid(.red), at: 0)
    let first = try await recorder.stopAndWait(at: 1)
    try solid(.green).withFrame { try recorder.append($0, at: 2) }
    recorder.pause(at: 2)
    #expect(!recorder.isPaused)
    #expect(try await recorder.stopAndWait(at: 9) == first)
  }

  // AppKit posts the notification on the main thread, and the handler blocks it.
  @Test @MainActor func finishesTheFileWhenTheAppQuits() async throws {
    let notifications = NotificationCenter()
    // No test timer can resume a blocked main thread, so the handler's own limit
    // is the 45 s guard here.
    let recorder = try makeRecorder(
      url, now: { 52 }, notifications: notifications, quitLimit: 45)
    try await recorder.appendAndSettle(solid(.red), at: 50)
    notifications.post(name: NSApplication.willTerminateNotification, object: nil)

    #expect(!recorder.isRecording)
    let movie = try await Movie.read(url)
    #expect(abs(movie.duration - 2) < 0.05)
    #expect(try await recorder.stopAndWait().frameCount == 2)
  }

  /// Whether a copy of the unfinished file already has a picture to show.
  private func hasFragment() async throws -> Bool {
    let copy = folder.file("\(UUID().uuidString).mp4")
    try FileManager.default.copyItem(at: url, to: copy)
    defer { try? FileManager.default.removeItem(at: copy) }
    guard let movie = try? await Movie.read(copy) else { return false }
    return !movie.frames.isEmpty
  }

  @Test @MainActor func quittingGivesUpOnAStuckEncoder() async throws {
    #expect(MovieFile.quitSeconds == 10)
    let gate = Flag(true)
    defer { gate.value = true }
    let notifications = NotificationCenter()
    let recorder = try makeRecorder(
      url, now: { 1_000 }, notifications: notifications, inputGate: { gate.value }, quitLimit: 1)
    // An encoder can hold its first pictures back, and the writer puts fragments
    // on disk in the background. Record until one is there.
    try await recorder.appendAndSettle(solid(.red), at: 0)
    var seconds = 0
    let limit = ContinuousClock.now + .seconds(hangGuard)
    while try await !hasFragment(), seconds < 900, ContinuousClock.now < limit {
      seconds += 1
      try await recorder.appendAndSettle(solid(.green), at: Double(seconds))
    }
    gate.value = false
    try solid(.black).withFrame { try recorder.append($0, at: Double(seconds + 1)) }
    // A stuck encoder cannot finish before the quit deadline.
    let waited = try await quit(notifications)
    #expect(waited > .milliseconds(900), "\(waited)")

    // The process would exit here and leave the file like this.
    let left = folder.file("left.mp4")
    try FileManager.default.copyItem(at: url, to: left)
    let movie = try await Movie.read(left)
    #expect((1...(seconds + 1)).contains(movie.frames.count))
    let first = try #require(movie.frames.first)
    #expect(first.color(160, 120).isClose(to: .red))
  }

  @Test @MainActor func quittingBeforeTheFirstFragmentLeavesNoVideo() async throws {
    let gate = Flag(false)
    defer { gate.value = true }
    let notifications = NotificationCenter()
    let recorder = try makeRecorder(
      url, now: { 6 }, notifications: notifications, inputGate: { gate.value }, quitLimit: 0.2)
    try solid(.red).withFrame { try recorder.append($0, at: 5) }
    try await quit(notifications)

    #expect(FileManager.default.fileExists(atPath: url.path))
    let left = folder.file("left.mp4")
    try FileManager.default.copyItem(at: url, to: left)
    let empty = try await bounded {
      let tracks = try? await AVURLAsset(url: left).loadTracks(withMediaType: .video)
      return tracks?.isEmpty ?? true
    }
    #expect(empty)
  }

  @Test func finishesTheFileWhenTheRecorderIsReleased() async throws {
    var recorder: WindowRecorder? = try makeRecorder(url, now: { 3 })
    try await recorder?.appendAndSettle(solid(.blue), at: 0)
    let ending = try #require(recorder?.ending)
    // The retry and notification closures hold the recorder weakly.
    recorder = nil
    let summary = try await bounded { try await ending.value() }
    #expect(summary.frameCount == 2)

    let movie = try await Movie.read(url)
    #expect(abs(movie.duration - 3) < 0.05)
    movie.expectColors([.blue, .blue])
  }

  @Test func neverTouchesAnExistingFile() throws {
    let original = Data("keep me".utf8)
    try original.write(to: url)
    #expect(throws: CaptureError.self) { _ = try makeRecorder(url) }
    #expect(try Data(contentsOf: url) == original)
  }

  @Test func refusesSizesAndRatesThatMakeNoSense() {
    for (width, height, rate) in [(0, 240, nil), (320, 20000, nil), (320, 240, 0)] {
      var options = TestEncoder.options()
      options.bitRate = rate
      #expect(throws: CaptureError.invalidSize) {
        _ = try makeRecorder(url, width: width, height: height, options: options)
      }
    }
    #expect(!FileManager.default.fileExists(atPath: url.path))
  }

  @Test func appliesARequestedBitRate() async throws {
    var options = TestEncoder.options()
    options.bitRate = 2_000_000
    let recorder = try makeRecorder(url, options: options)
    try await recorder.appendAndSettle(solid(.red), at: 0)
    _ = try await recorder.stopAndWait(at: 1)
    try await Movie.read(url).expectColors([.red, .red])
  }
}
