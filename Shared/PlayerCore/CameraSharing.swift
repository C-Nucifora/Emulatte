#if canImport(Combine)
  import Combine
#endif
import EngineClient
import Foundation

public struct CameraSettings: Codable, Equatable, Sendable {
  public var enabled = false
  public var deviceID: String?
  public var facing: EngineCamera = .front

  static func load(_ instance: UUID, store: InstanceStore) -> Self {
    store.setting("camera", of: instance, fallback: Self())
  }

  func save(_ instance: UUID, store: InstanceStore) throws {
    try store.save(self, as: "camera", of: instance)
  }

  func bootCamera(authorized: Bool) -> EngineCamera? {
    enabled && authorized ? facing : nil
  }
}

public struct CameraDevice: Identifiable, Equatable, Sendable {
  public let id: String
  public let name: String

  public init(id: String, name: String) {
    self.id = id
    self.name = name
  }
}

public struct CameraRequest: Equatable, Sendable {
  public let deviceID: String
  public let facing: EngineCamera
  public let format: EngineCameraFormat
  public let controlPath: String
}

public enum CameraAccess: Sendable {
  case missingDescription, undetermined, denied, authorized
}

@MainActor
public protocol CameraCaptureSource: AnyObject {
  var access: CameraAccess { get }
  var devices: [CameraDevice] { get }
  var devicesChanged: (@MainActor () -> Void)? { get set }
  func requestAccess() async -> Bool
  func start(_ request: CameraRequest, failed: @escaping @MainActor @Sendable () -> Void)
  func stop()
}

@MainActor
public final class CameraSharing {
  #if canImport(Combine)
    @Published
  #endif
  public private(set) var settings = CameraSettings()
  #if canImport(Combine)
    @Published
  #endif
  public private(set) var devices: [CameraDevice] = []
  #if canImport(Combine)
    @Published
  #endif
  public private(set) var status = "Start Android to share a camera."
  #if canImport(Combine)
    @Published
  #endif
  public private(set) var saveError: String?
  public private(set) var needsDisableSave = false
  #if canImport(Combine)
    @Published
  #endif
  public private(set) var requesting = false

  private let source: any CameraCaptureSource
  /// Camera settings belong to an instance and are kept in its record.
  private let store: InstanceStore
  private let trustsSavedChoice: Bool
  private var instance: UUID?
  private var controlPath = ""
  private var bootCamera: EngineCamera?
  private var stream: EngineCameraFormat?
  private var running = false
  /// Capture failed. Wait for Android or the user to do something new, or a
  /// camera that never works would be tried again with every update.
  private var halted = false
  /// The instances the user turned sharing on for since the app opened.
  #if canImport(Combine)
    @Published
  #endif
  private var chosen: Set<UUID> = []
  private var active: CameraRequest?
  private var generation = 0
  private var permission: Task<Void, Never>?

  /// Any program of this Mac user can edit the saved choice. Pass false for
  /// `trustsSavedChoice` in a build that macOS lets use the camera under its own
  /// name. Sharing then starts off until the user turns it on in this run of the app.
  public init(
    source: any CameraCaptureSource, store: InstanceStore = InstanceStore(),
    trustsSavedChoice: Bool = true
  ) {
    self.source = source
    self.store = store
    self.trustsSavedChoice = trustsSavedChoice
    source.devicesChanged = { [weak self] in self?.refresh() }
  }

  public var authorized: Bool { source.access == .authorized }
  /// Whether Android gets pictures when it opens the camera.
  public var isOn: Bool { settings.enabled && isChosen }
  private var isChosen: Bool { trustsSavedChoice || instance.map(chosen.contains) == true }

  package func forget(_ id: UUID) { chosen.remove(id) }

  public func connect(instance: UUID, controlPath: String, camera: EngineCamera?) {
    // A permission prompt or stream from the previous boot can still be open.
    if self.instance != nil { disconnect() }
    self.instance = instance
    self.controlPath = controlPath
    bootCamera = camera
    halted = false
    settings = .load(instance, store: store)
    refresh()
  }

  public func setRunning(_ value: Bool) {
    running = value
    halted = false
    // The macOS prompt can outlast a pause. Its answer still counts.
    if requesting { update() } else { refresh() }
  }

  public func disconnect() {
    cancelPermission()
    running = false
    instance = nil
    bootCamera = nil
    stream = nil
    needsDisableSave = false
    saveError = nil
    settings = CameraSettings()
    devices = []
    update()
  }

  public func streaming(_ camera: EngineCamera, format: EngineCameraFormat?) {
    guard camera == bootCamera else { return }
    stream = format
    halted = false
    update()
  }

  public func subscriptionLost() {
    stream = nil
    halted = false
    update()
  }

  public func select(deviceID: String) {
    guard devices.contains(where: { $0.id == deviceID }) else { return }
    guard save({ $0.deviceID = deviceID }) else { return }
    halted = false
    update()
  }

  public func select(facing: EngineCamera) {
    guard save({ $0.facing = facing }) else { return }
    halted = false
    update()
  }

  public func setEnabled(_ enabled: Bool) {
    cancelPermission()
    halted = false
    guard enabled else {
      rememberChoice(false)
      return
    }
    guard running, let instance else { return }
    if source.access == .undetermined {
      requesting = true
      status = "Waiting for camera access."
      permission = Task { [weak self, source] in
        let granted = await source.requestAccess()
        guard !Task.isCancelled, let self, self.instance == instance else { return }
        self.permission = nil
        self.requesting = false
        self.rememberChoice(granted)
        self.refresh()
      }
    } else {
      rememberChoice(authorized)
      refresh()
    }
  }

  private func rememberChoice(_ enabled: Bool) {
    guard let instance else { return }
    if enabled {
      if save({ $0.enabled = true }) { chosen.insert(instance) }
    } else {
      // Stop capture before touching the file. A refresh or resume must not
      // restore the old grant, even when the record is unreadable.
      needsDisableSave = needsDisableSave || settings.enabled
      chosen.remove(instance)
      settings.enabled = false
      update()
      _ = save { $0.enabled = false }
    }
  }

  private func cancelPermission() {
    permission?.cancel()
    permission = nil
    requesting = false
  }

  public func refresh() {
    guard instance != nil, !requesting else { return }
    devices = authorized ? source.devices : []
    if settings.enabled && !authorized {
      rememberChoice(false)
    }
    // Keep a disconnected camera's ID. Never silently switch to another lens.
    if settings.deviceID == nil, let first = devices.first {
      _ = save { $0.deviceID = first.id }
    }
    update()
  }

  private func save(_ change: (inout CameraSettings) -> Void) -> Bool {
    guard let instance else { return false }
    var next = settings
    change(&next)
    do {
      try next.save(instance, store: store)
      settings = next
      needsDisableSave = false
      saveError = nil
      return true
    } catch {
      if needsDisableSave {
        let restart = trustsSavedChoice
          ? "Unless you save this change, sharing will turn back on when Android starts with the old setting."
          : "Even if Android starts with the old setting, you need to turn sharing on again."
        saveError = "Camera sharing is off now. Emulatte couldn't save this change. \(restart) \(error.localizedDescription)"
      } else {
        saveError = error.localizedDescription
      }
      return false
    }
  }

  private func update() {
    guard instance != nil else { return stop("Start Android to share a camera.") }
    guard running else { return stop("Resume Android to share the camera.") }
    if requesting { return stop("Waiting for camera access.") }
    switch source.access {
    case .missingDescription:
      return stop("Camera sharing needs a newer build of Emulatte.")
    case .denied:
      return stop("Allow camera access for Emulatte in System Settings, then turn this on again.")
    case .undetermined, .authorized: break
    }
    guard settings.enabled, authorized else {
      return stop(bootCamera == nil
        ? "Android uses emulated cameras."
        : "Sharing is off. Restart Android to restore emulated cameras.")
    }
    guard isChosen else {
      return stop("You shared the camera last time. Turn this on to share it again.")
    }
    guard settings.facing == bootCamera else {
      return stop("Restart Android to use the Mac camera as the \(settings.facing.rawValue) camera.")
    }
    guard let deviceID = settings.deviceID, devices.contains(where: { $0.id == deviceID }) else {
      return stop("Connect the selected camera or choose another one.")
    }
    guard let stream else {
      return stop("Waiting for an Android app to open the \(settings.facing.rawValue) camera.")
    }
    guard !halted else {
      return stop("Camera sharing stopped. Open the camera in Android again to retry.")
    }
    let request = CameraRequest(
      deviceID: deviceID, facing: settings.facing, format: stream, controlPath: controlPath)
    guard request != active else { return }
    stop("Sharing the camera at \(stream.width) × \(stream.height).")
    active = request
    let token = generation
    source.start(request) { [weak self] in
      guard let self, self.generation == token else { return }
      // Keep the user's choice. A crash or a busy camera is no reason to need a
      // new one, and `refresh` drops it if macOS has withdrawn permission.
      self.halted = true
      self.refresh()
    }
  }

  private func stop(_ message: String) {
    generation &+= 1
    if active != nil { source.stop() }
    active = nil
    status = message
  }
}

/// Use capture timestamps so slow writes never build up a backlog of frames.
public struct CameraFrameRate {
  private let interval: Double
  private var next: Double?

  public init(format: EngineCameraFormat) {
    interval = 1 / Double(format.fps)
  }

  public mutating func accepts(seconds: Double) -> Bool {
    guard seconds.isFinite else { return false }
    if let next, seconds < next { return false }
    // Stay on cadence through timestamp jitter. After a gap skip missed slots.
    let due = next ?? seconds
    next = (seconds - due >= interval ? seconds : due) + interval
    return true
  }
}

#if canImport(Combine)
  extension CameraSharing: ObservableObject {}
#endif
