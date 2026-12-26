import EngineClient
import Foundation
import Testing

@testable import PlayerCore

@MainActor
private final class FakeCamera: CameraCaptureSource {
  var access: CameraAccess = .authorized
  var devices = [
    CameraDevice(id: "built-in", name: "Mac"),
    CameraDevice(id: "phone", name: "Continuity Camera"),
  ] {
    didSet { devicesChanged?() }
  }
  var devicesChanged: (@MainActor () -> Void)?
  var starts: [CameraRequest] = []
  var stops = 0
  var prompts = 0
  var answer = CameraAccess.denied
  /// Holds the macOS prompt open until the test answers it.
  var prompt: CheckedContinuation<Void, Never>?
  var holdsPrompt = false
  var failed: (@MainActor @Sendable () -> Void)?

  func requestAccess() async -> Bool {
    prompts += 1
    if holdsPrompt { await withCheckedContinuation { prompt = $0 } }
    access = answer
    return answer == .authorized
  }

  func start(_ request: CameraRequest, failed: @escaping @MainActor @Sendable () -> Void) {
    starts.append(request)
    self.failed = failed
  }

  func stop() { stops += 1 }
}

@Suite("Camera sharing")
@MainActor
struct CameraSharingTests {
  private let source = FakeCamera()
  private let format = EngineCameraFormat(width: 1280, height: 720, fps: 30)!

  // The settings live in the instance's record, so each test has an instance.
  private let store = InstanceStore(
    support: FileManager.default.temporaryDirectory.appending(path: "camera-\(UUID().uuidString)"))
  private let instance = UUID()

  private func withCamera(
    trustsSavedChoice: Bool = true, _ body: (CameraSharing) async throws -> Void
  ) async throws {
    defer { try? FileManager.default.removeItem(at: store.support) }
    let folder = store.directory(instance)
    try PlayerPaths.privateDirectory(folder)
    try InstanceRecord(id: instance, name: "Android").write(in: folder)
    let camera = CameraSharing(
      source: source, store: store, trustsSavedChoice: trustsSavedChoice)
    camera.connect(instance: instance, route: .socket("control.sock"), camera: nil)
    camera.setRunning(true)
    defer { camera.disconnect() }
    try await body(camera)
  }

  private func restart(_ camera: CameraSharing, as facing: EngineCamera? = .front) {
    camera.disconnect()
    camera.connect(instance: instance, route: .socket("control.sock"), camera: facing)
    camera.setRunning(true)
  }

  @Test(arguments: [true, false])
  func aFailedSaveStillStopsCapture(trustsSavedChoice: Bool) async throws {
    try await withCamera(trustsSavedChoice: trustsSavedChoice) { camera in
      camera.setEnabled(true)
      restart(camera)
      camera.streaming(.front, format: format)
      #expect(source.starts.count == 1)
      let file = store.directory(instance).appending(path: InstanceRecord.fileName)
      let saved = try Data(contentsOf: file)
      try Data("{".utf8).write(to: file)
      camera.setEnabled(false)
      #expect(!camera.isOn && !camera.settings.enabled && source.stops == 1)
      #expect(camera.needsDisableSave)
      #expect(camera.saveError?.contains("Camera sharing is off now") == true)
      #expect(camera.saveError?.contains("will turn back on") == trustsSavedChoice)
      #expect(camera.saveError?.contains(InstanceRecord.fileName) == true)
      #expect(try Data(contentsOf: file) == Data("{".utf8))
      camera.setRunning(false)
      camera.setRunning(true)
      camera.streaming(.front, format: format)
      camera.refresh()
      #expect(source.starts.count == 1)
      try saved.write(to: file)
      restart(camera)
      camera.streaming(.front, format: format)
      #expect(camera.isOn == trustsSavedChoice)
      #expect(source.starts.count == (trustsSavedChoice ? 2 : 1))
    }
  }

  @Test func retryingAnUnsavedDisableNeverTurnsTheCameraBackOn() async throws {
    try await withCamera { camera in
      camera.setEnabled(true)
      restart(camera)
      camera.streaming(.front, format: format)
      let file = store.directory(instance).appending(path: InstanceRecord.fileName)
      let saved = try Data(contentsOf: file)
      try FileManager.default.removeItem(at: file)
      camera.setEnabled(false)
      #expect(!camera.isOn && camera.saveError != nil)
      try saved.write(to: file)
      camera.setEnabled(false)
      #expect(!camera.isOn && !camera.needsDisableSave && camera.saveError == nil)
      #expect(!CameraSettings.load(instance, store: store).enabled)
      restart(camera)
      camera.streaming(.front, format: format)
      #expect(source.starts.count == 1)
    }
  }

  @Test func optInAndFacingBelongToOneInstance() async throws {
    try await withCamera { camera in
      #expect(camera.settings.bootCamera(authorized: true) == nil)
      camera.select(deviceID: "phone")
      camera.select(facing: .back)
      camera.setEnabled(true)
      #expect(camera.settings.bootCamera(authorized: false) == nil)
      #expect(camera.settings.bootCamera(authorized: true) == .back)
      camera.streaming(.back, format: format)
      #expect(source.starts.isEmpty)
      restart(camera, as: .back)
      camera.streaming(.back, format: format)
      #expect(source.starts.last?.deviceID == "phone")
      camera.select(facing: .front)
      #expect(source.stops == 1)
      camera.disconnect()
      let other = try store.create(release: nil).id
      camera.connect(instance: other, route: .socket("other"), camera: nil)
      #expect(!camera.settings.enabled)
      #expect(camera.settings.deviceID == "built-in")
    }
  }

  @Test func streamsOnlyOnDemandWhileRunning() async throws {
    try await withCamera { camera in
      camera.setEnabled(true)
      restart(camera)
      camera.streaming(.back, format: format)
      #expect(source.starts.isEmpty)
      camera.streaming(.front, format: format)
      camera.streaming(.front, format: format)
      #expect(source.starts.count == 1)
      camera.setRunning(false)
      camera.streaming(.front, format: format)
      #expect(source.stops == 1)
      #expect(source.starts.count == 1)
      camera.setRunning(true)
      camera.subscriptionLost()
      #expect(source.stops == 2)
      camera.streaming(.front, format: format)
      camera.streaming(.front, format: nil)
      #expect(source.stops == 3)
      camera.streaming(.front, format: format)
      camera.setEnabled(false)
      #expect(source.stops == 4)
      camera.setEnabled(true)
      camera.disconnect()
      #expect(source.stops == 5)
      #expect(source.starts.count == 5)
    }
  }

  @Test func aNewConnectionWaitsForItsOwnStreamAndForAndroid() async throws {
    try await withCamera { camera in
      camera.setEnabled(true)
      restart(camera)
      camera.streaming(.front, format: format)
      camera.disconnect()
      #expect(camera.settings == CameraSettings())
      #expect(camera.devices.isEmpty)
      source.devicesChanged?()
      #expect(camera.devices.isEmpty)

      // A late stream report from the old connection must not carry over.
      camera.streaming(.front, format: format)
      camera.connect(instance: instance, route: .socket("new.sock"), camera: .front)
      camera.setRunning(true)
      #expect(source.starts.count == 1)

      camera.disconnect()
      camera.connect(instance: instance, route: .socket("next.sock"), camera: .front)
      camera.streaming(.front, format: format)
      #expect(source.starts.count == 1)
      camera.setRunning(true)
      #expect(source.starts.map(\.route) == [.socket("control.sock"), .socket("next.sock")])
    }
  }

  @Test func changingCameraSettingsOrResumingRetriesAFailedStream() async throws {
    try await withCamera { camera in
      camera.setEnabled(true)
      restart(camera)
      camera.streaming(.front, format: format)
      source.failed?()
      camera.select(deviceID: "missing")
      #expect(camera.settings.deviceID == "built-in")
      #expect(source.starts.count == 1)
      camera.select(deviceID: "phone")
      #expect(source.starts.count == 2)
      source.failed?()
      camera.select(facing: .back)
      camera.select(facing: .front)
      #expect(source.starts.count == 3)
      source.failed?()
      camera.setEnabled(false)
      camera.setEnabled(true)
      #expect(source.starts.count == 4)
      source.failed?()
      camera.setRunning(false)
      camera.setRunning(true)
      #expect(source.starts.count == 5)
    }
  }

  @Test func enablingNeedsARunningInstance() async throws {
    try await withCamera { camera in
      camera.setRunning(false)
      camera.setEnabled(true)
      #expect(!camera.settings.enabled)
      camera.disconnect()
      camera.setRunning(true)
      camera.setEnabled(true)
      #expect(!camera.settings.enabled)
    }
  }

  @Test func turningSharingOffDiscardsALatePermissionGrant() async throws {
    try await withCamera { camera in
      camera.setEnabled(true)
      source.access = .undetermined
      source.answer = .authorized
      source.holdsPrompt = true
      camera.setEnabled(true)
      while source.prompt == nil { await Task.yield() }
      source.devicesChanged?()
      #expect(camera.settings.enabled)
      camera.setEnabled(false)
      #expect(!camera.requesting)
      source.prompt?.resume()
      while source.access == .undetermined { await Task.yield() }
      #expect(!camera.settings.enabled)
      restart(camera)
      #expect(!camera.settings.enabled)
    }
  }

  @Test func startingCaptureRechecksPermissionAfterBoot() async throws {
    try await withCamera { camera in
      camera.setEnabled(true)
      restart(camera)
      source.access = .undetermined
      camera.streaming(.front, format: format)
      #expect(source.starts.isEmpty)
    }
  }

  @Test func framesExactlyOnTimeAndOneIntervalLateResetTheDeadline() {
    let interval = 1 / Double(format.fps)
    var rate = CameraFrameRate(format: format)
    #expect(rate.accepts(seconds: 0) == true)
    #expect(rate.accepts(seconds: interval) == true)

    var late = CameraFrameRate(format: format)
    #expect(late.accepts(seconds: 0) == true)
    #expect(late.accepts(seconds: 2 * interval) == true)
    #expect(late.accepts(seconds: 2.5 * interval) == false)
  }

  @Test func reconnectsOnlyTheSelectedCameraAndIgnoresOldFailures() async throws {
    try await withCamera { camera in
      camera.setEnabled(true)
      restart(camera)
      camera.streaming(.front, format: format)
      let stale = source.failed
      camera.select(deviceID: "phone")
      stale?()
      let phone = source.devices.removeLast()
      #expect(source.stops == 2)
      #expect(source.starts.map(\.deviceID) == ["built-in", "phone"])
      source.devices.append(phone)
      #expect(source.starts.map(\.deviceID) == ["built-in", "phone", "phone"])
      source.failed?()
      #expect(source.stops == 3)
      #expect(camera.settings.enabled)
    }
  }

  @Test func anEditedSettingCannotTurnTheCameraOnInASignedBuild() async throws {
    try await withCamera(trustsSavedChoice: false) { camera in
      // Any program of this user can edit the instance's record.
      let edited = CameraSettings(enabled: true, deviceID: "built-in", facing: .front)
      try edited.save(instance, store: store)
      restart(camera)
      camera.streaming(.front, format: format)
      #expect(source.starts.isEmpty)
      #expect(!camera.isOn)
      #expect(camera.status.contains("Turn this on"))
      // Android was still started with the camera, so a click is enough.
      #expect(camera.settings.bootCamera(authorized: true) == .front)
      camera.setEnabled(true)
      #expect(source.starts.count == 1)
      #expect(camera.isOn)

      // The click applies only to this instance for this run of the app.
      let other = try store.create(release: nil).id
      try edited.save(other, store: store)
      camera.connect(instance: other, route: .socket("other"), camera: .front)
      camera.setRunning(true)
      camera.streaming(.front, format: format)
      #expect(camera.settings == edited)
      #expect(!camera.isOn)
      #expect(source.starts.count == 1)
      restart(camera)
      camera.streaming(.front, format: format)
      #expect(source.starts.count == 2)
      camera.setEnabled(false)
      camera.disconnect()

      // Editing the file cannot undo an explicit choice to stop sharing.
      try edited.save(instance, store: store)
      restart(camera)
      camera.streaming(.front, format: format)
      #expect(camera.settings == edited)
      #expect(!camera.isOn)
      #expect(source.starts.count == 2)
    }
  }

  @Test func aFailureKeepsTheChoiceAndWaitsForAndroid() async throws {
    try await withCamera { camera in
      camera.setEnabled(true)
      restart(camera)
      camera.streaming(.front, format: format)
      source.failed?()
      #expect(source.stops == 1)
      camera.refresh()
      #expect(source.starts.count == 1)
      #expect(camera.settings.bootCamera(authorized: true) == .front)
      camera.streaming(.front, format: nil)
      camera.streaming(.front, format: format)
      #expect(source.starts.count == 2)
      source.access = .denied
      source.failed?()
      #expect(!camera.settings.enabled)
    }
  }

  @Test func aPauseDoesNotDiscardTheAnswerToThePrompt() async throws {
    try await withCamera { camera in
      source.access = .undetermined
      source.answer = .authorized
      source.holdsPrompt = true
      camera.setEnabled(true)
      while source.prompt == nil { await Task.yield() }
      camera.setRunning(false)
      #expect(camera.requesting)
      #expect(camera.status == "Resume Android to share the camera.")
      source.prompt?.resume()
      while camera.requesting { await Task.yield() }
      #expect(camera.settings.enabled)
      #expect(source.starts.isEmpty)
    }
  }

  @Test func anOldPermissionAnswerCannotEnableAnotherInstance() async throws {
    try await withCamera { camera in
      let other = try store.create(release: nil).id
      source.access = .undetermined
      source.answer = .authorized
      source.holdsPrompt = true
      camera.setEnabled(true)
      while source.prompt == nil { await Task.yield() }
      camera.connect(instance: other, route: .socket("other"), camera: .front)
      camera.setRunning(true)
      #expect(!camera.requesting)
      source.prompt?.resume()
      while source.access != .authorized { await Task.yield() }
      camera.streaming(.front, format: format)
      #expect(!camera.settings.enabled)
      #expect(!CameraSettings.load(other, store: store).enabled)
      #expect(!CameraSettings.load(instance, store: store).enabled)
      #expect(source.starts.isEmpty)
    }
  }

  @Test func permissionNeedsExplicitActionAndUsageDescription() async throws {
    try await withCamera { camera in
      camera.setEnabled(true)
      source.access = .undetermined
      restart(camera)
      #expect(!camera.settings.enabled)
      source.access = .missingDescription
      camera.setEnabled(true)
      #expect(!camera.settings.enabled)
      #expect(source.prompts == 0)
      source.access = .undetermined
      camera.setEnabled(true)
      while camera.requesting { await Task.yield() }
      #expect(source.prompts == 1)
      #expect(!camera.settings.enabled)
      #expect(source.starts.isEmpty)
    }
  }

  @Test func streamChangesReplaceTheCaptureSession() async throws {
    try await withCamera { camera in
      camera.setEnabled(true)
      restart(camera)
      camera.streaming(.front, format: format)
      let changed = EngineCameraFormat(width: 640, height: 480, fps: 15)!
      camera.streaming(.front, format: changed)
      camera.streaming(.back, format: nil)
      #expect(source.starts.map(\.format) == [format, changed])
      #expect(source.stops == 1)
    }
  }

  @Test func revocationStopsCapture() async throws {
    try await withCamera { camera in
      camera.setEnabled(true)
      restart(camera)
      camera.streaming(.front, format: format)
      source.access = .denied
      camera.refresh()
      #expect(source.stops == 1)
      #expect(!camera.settings.enabled)
    }
  }

  @Test(arguments: [15, 30])
  func limitsRateWithoutCatchingUpAfterAStall(fps: Int) throws {
    let mode = try #require(EngineCameraFormat(width: 1920, height: 1080, fps: fps))
    var rate = CameraFrameRate(format: mode)
    let sent = (0..<60).filter { rate.accepts(seconds: Double($0) / 60) }
    #expect(sent.count == fps)
    let afterStall = [5.0, 5.001, .nan].map { rate.accepts(seconds: $0) }
    #expect(afterStall == [true, false, false])
  }
}
