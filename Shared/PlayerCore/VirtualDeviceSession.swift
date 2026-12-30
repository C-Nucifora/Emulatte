import Foundation

public enum VirtualWindowCommand: Equatable, Sendable {
  /// The frame consumer has attached to this generation and received its ready event.
  case bound
  /// The frame connection ended. Require a fresh bind before launching or accepting input.
  case unbound
  case launch(activity: String)
  case resize(VirtualWindowGeometry)
  case close
  case key(VirtualKeyAction, keyCode: Int)
  case touch(VirtualTouchAction, pointer: Int, x: Int, y: Int)
  case ime(VirtualIMEPolicy)
  /// Send on focus loss or before pausing the VM. Resize also releases held input.
  case releaseInput
}

public enum VirtualDeviceEvent: Equatable, Sendable {
  public enum Operation: String, Sendable {
    case launch = "vdm.launch"
    case resize = "vdm.resize"
    case close = "vdm.close"
    case key = "vdm.key"
    case touch = "vdm.touch"
    case ime = "vdm.ime"
    case dismiss = "vdm.dismiss"
  }

  case pending
  case ready(session: UUID, association: Int32, device: Int32)
  case openRejected(window: Int64)
  case rejected(VirtualWindowID, Operation)
  /// Attach a CPU frame consumer, then send `bound` with this exact identity.
  case bind(VirtualWindowID, geometry: VirtualWindowGeometry, display: Int32)
  case retire(VirtualWindowID)
  /// Android accepted the launch. Only a top event and a frame confirm placement.
  case launched(VirtualWindowID)
  case top(VirtualWindowID, package: String, activity: String)
  /// The client dismisses any ticket. It never opens or launches the target.
  case blocked(VirtualWindowID, package: String, activity: String)
  case empty(VirtualWindowID)
  case stopped(VirtualWindowID)
  case closed(VirtualWindowID)
  /// Blank all content, including the last completed image of any retired generation.
  case disconnected
}

/// One control stream. All commands and replies pass through this state in wire order.
struct VirtualDeviceSession {
  typealias Header = VirtualDeviceReply.Window

  struct Effects {
    var events: [VirtualDeviceEvent] = []
    var frames: [Data] = []
  }

  private enum Phase: Equatable {
    case starting, pending
    case ready(UUID)
    case ended
  }

  private typealias Point = (x: Int, y: Int)

  private struct Input {
    enum Action { case down, move, release }

    let index: Int
    let action: Action
    var point: Point?
  }

  // Replies arrive in order. A new press can reuse an ID before the previous
  // release succeeds, so keep what Android accepted alongside the latest requests.
  private struct Press {
    private var confirmedHeld = false
    private var confirmedPoint: Point?
    private var pendingChange: (request: Int64, held: Bool)?
    private var pendingPoint: (request: Int64, point: Point)?

    var held: Bool { pendingChange?.held ?? confirmedHeld }
    var canRetryRelease: Bool { confirmedHeld && pendingChange == nil }
    var point: Point? { pendingPoint?.point ?? confirmedPoint }

    mutating func send(_ input: Input, request: Int64) {
      if input.action != .move { pendingChange = (request, input.action == .down) }
      if let point = input.point { pendingPoint = (request, point) }
    }

    static func complete(
      _ request: Int64, success: Bool, input: Input, in presses: inout [Int: Press]
    ) {
      guard var press = presses[input.index] else { return }
      if success {
        if input.action != .move { press.confirmedHeld = input.action == .down }
        press.confirmedPoint = press.confirmedHeld ? input.point : nil
      }
      if press.pendingChange?.request == request { press.pendingChange = nil }
      if press.pendingPoint?.request == request { press.pendingPoint = nil }
      presses[input.index] = press.confirmedHeld || press.pendingChange != nil ? press : nil
    }
  }

  private struct Window {
    enum Binding { case waiting, bound, skipped }
    enum Close { case open, requested, rejected }

    let id: VirtualWindowID
    let geometry: VirtualWindowGeometry
    let display: Int32
    var binding = Binding.waiting
    var resizing: VirtualWindowGeometry?
    var close = Close.open
    var keys: [Int: Press] = [:]
    var contacts: [Int: Press] = [:]
    var retryReleasesBefore: Int64 = 0

    // A close during resize skips the replacement's bind altogether.
    var retirement: [VirtualDeviceEvent] { binding == .skipped ? [] : [.retire(id)] }

    func validate(_ command: VirtualWindowCommand) throws {
      guard close != .requested else { throw VirtualDeviceError.busy }
      if command == .close { return }
      guard binding != .skipped else { throw VirtualDeviceError.notBound }
      if command == .bound || command == .unbound { return }
      guard resizing == nil else { throw VirtualDeviceError.busy }
      switch command {
      case .launch, .key, .touch:
        guard binding == .bound else { throw VirtualDeviceError.notBound }
      default: break
      }
    }
  }

  private enum Pending {
    case open(Int64, VirtualWindowGeometry)
    case command(VirtualWindowID, VirtualDeviceEvent.Operation, input: Input?)
  }

  private var phase = Phase.starting
  private var windows: [Int64: Window] = [:]
  private var pending: [Int64: Pending] = [:]
  private var nextRequest: Int64 = 1
  private var nextReply: Int64 = 1
  private var lastGeneration: Int64 = 0

  mutating func open(
    window: Int64, package: String, geometry: VirtualWindowGeometry, ime: VirtualIMEPolicy
  ) throws -> Data {
    guard case .ready = phase else { throw VirtualDeviceError.notReady }
    guard geometry.isValid, !package.isEmpty else { throw VirtualDeviceError.invalidArgument }
    guard windows[window] == nil,
      !pending.values.contains(where: {
        if case .open(window, _) = $0 { return true }
        return false
      })
    else { throw VirtualDeviceError.duplicateWindow }
    let request = VirtualDeviceRequest(
      op: "vdm.open", window: window, package: package, mode: "cpu",
      width: geometry.width, height: geometry.height, density: geometry.density, ime: ime)
    return try issue(request, pending: .open(window, geometry))
  }

  mutating func send(_ command: VirtualWindowCommand, to id: VirtualWindowID) throws -> [Data] {
    guard case .ready = phase else { throw VirtualDeviceError.notReady }
    guard var window = windows[id.window], window.id == id else {
      throw VirtualDeviceError.staleWindow
    }
    try window.validate(command)
    var frames: [Data] = []
    switch command {
    case .close:
      window.close = .requested
      // The resize reply will tell us which generation to close.
      if window.resizing == nil { frames.append(try issue(.close, for: id)) }
    case .bound:
      window.binding = .bound
    case .unbound, .releaseInput:
      if window.resizing == nil {
        frames = try releaseInput(&window)
        // A key or pointer up can already be in flight when focus or frames go away.
        // Retry through this batch only. Resize handles its own replacement binding.
        if window.binding == .bound { window.retryReleasesBefore = nextRequest }
      }
      if command == .unbound { window.binding = .waiting }
    case .launch(let activity):
      guard !activity.isEmpty else { throw VirtualDeviceError.invalidArgument }
      frames.append(try issue(.launch, for: id) { $0.activity = activity })
    case .resize(let geometry):
      guard geometry.isValid else { throw VirtualDeviceError.invalidArgument }
      frames = try releaseInput(&window)
      window.resizing = geometry
      frames.append(
        try issue(.resize, for: id) {
          $0.width = geometry.width
          $0.height = geometry.height
          $0.density = geometry.density
        })
    case .key(let action, let code):
      guard code >= 0, Int32(exactly: code) != nil,
        action == .down || window.keys[code]?.held == true
      else { throw VirtualDeviceError.invalidArgument }
      frames.append(try key(action, code: code, in: &window))
    case .touch(let action, let pointer, let x, let y):
      let touching = window.contacts[pointer]?.held == true
      guard (0...15).contains(pointer), (0..<window.geometry.width).contains(x),
        (0..<window.geometry.height).contains(y), action == .down ? !touching : touching
      else { throw VirtualDeviceError.invalidArgument }
      frames.append(try touch(action, pointer: pointer, at: (x, y), in: &window))
    case .ime(let policy):
      frames.append(try issue(.ime, for: id) { $0.ime = policy })
    }
    windows[id.window] = window
    return frames
  }

  private mutating func key(_ action: VirtualKeyAction, code: Int, in window: inout Window) throws
    -> Data
  {
    let input = Input(index: code, action: action == .down ? .down : .release)
    window.keys[code, default: Press()].send(input, request: nextRequest)
    return try issue(.key, for: window.id, input: input) {
      $0.action = action.rawValue
      $0.keyCode = code
    }
  }

  private mutating func touch(
    _ action: VirtualTouchAction, pointer: Int, at point: Point, in window: inout Window
  ) throws -> Data {
    let change: Input.Action =
      switch action {
      case .down: .down
      case .move: .move
      case .up, .cancel: .release
      }
    let input = Input(index: pointer, action: change, point: point)
    window.contacts[pointer, default: Press()].send(input, request: nextRequest)
    return try issue(.touch, for: window.id, input: input) {
      $0.action = action.rawValue
      $0.pointer = pointer
      $0.x = point.x
      $0.y = point.y
    }
  }

  private mutating func releaseInput(_ window: inout Window) throws -> [Data] {
    var frames: [Data] = []
    for code in window.keys.keys.sorted() where window.keys[code]?.held == true {
      frames.append(try key(.up, code: code, in: &window))
    }
    for pointer in window.contacts.keys.sorted() {
      guard let contact = window.contacts[pointer], contact.held, let point = contact.point else {
        continue
      }
      frames.append(try cancel(pointer, at: point, in: &window))
    }
    return frames
  }

  private mutating func cancel(_ pointer: Int, at point: Point, in window: inout Window) throws
    -> Data
  {
    // A surviving contact can lie outside the display after a shrink.
    let x = min(point.x, window.geometry.width - 1)
    let y = min(point.y, window.geometry.height - 1)
    return try touch(.cancel, pointer: pointer, at: (x, y), in: &window)
  }

  private mutating func issue(
    _ operation: VirtualDeviceEvent.Operation, for id: VirtualWindowID, input: Input? = nil,
    fields: (inout VirtualDeviceRequest) -> Void = { _ in }
  ) throws -> Data {
    var request = VirtualDeviceRequest(op: operation.rawValue)
    if operation != .dismiss {
      request.window = id.window
      request.generation = id.generation
    }
    fields(&request)
    return try issue(request, pending: .command(id, operation, input: input))
  }

  private mutating func issue(_ request: VirtualDeviceRequest, pending command: Pending) throws
    -> Data
  {
    var request = request
    request.request = nextRequest
    let frame = try request.frame()
    pending[nextRequest] = command
    nextRequest &+= 1
    return frame
  }

  mutating func receive(_ reply: VirtualDeviceReply) throws -> Effects {
    if phase == .starting || phase == .pending {
      switch reply {
      case .pending where phase == .starting:
        phase = .pending
        return Effects(events: [.pending])
      case .ready(let session, let association, let device):
        phase = .ready(session)
        return Effects(events: [.ready(session: session, association: association, device: device)])
      default: throw VirtualDeviceError.invalidReply
      }
    }
    guard case .ready(let session) = phase else { throw VirtualDeviceError.disconnected }
    switch reply {
    case .pending, .ready:
      throw VirtualDeviceError.invalidReply
    case .success(let request, let header):
      return try complete(request, session: session, success: true, header: header)
    case .rejected(let request):
      return try complete(request, session: session, success: false, header: nil)
    case .top(let header, let package, let activity):
      guard let window = current(header), window.close != .requested else { return Effects() }
      return Effects(events: [.top(window.id, package: package, activity: activity)])
    case .blocked(let header, let package, let activity, let ticket):
      guard let window = current(header), window.close != .requested else { return Effects() }
      var effects = Effects(events: [.blocked(window.id, package: package, activity: activity)])
      if let ticket {
        effects.frames = [try issue(.dismiss, for: window.id) { $0.ticket = ticket }]
      }
      return effects
    case .empty(let header):
      guard let window = current(header), window.close == .open else { return Effects() }
      return Effects(events: [.empty(window.id)], frames: try send(.close, to: window.id))
    case .stopped(let header):
      guard let window = current(header) else { return Effects() }
      windows.removeValue(forKey: header.window)
      return Effects(events: window.retirement + [.stopped(window.id)])
    }
  }

  private func current(_ header: Header) -> Window? {
    guard let window = windows[header.window], window.id.generation == header.generation,
      window.display == header.display
    else { return nil }
    return window
  }

  private mutating func complete(
    _ request: Int64, session: UUID, success: Bool, header: Header?
  ) throws -> Effects {
    guard request == nextReply, let command = pending.removeValue(forKey: request) else {
      throw VirtualDeviceError.invalidReply
    }
    nextReply &+= 1

    switch command {
    case .open(let number, let geometry):
      guard success else { return Effects(events: [.openRejected(window: number)]) }
      guard let header, header.window == number, header.generation > lastGeneration,
        !windows.values.contains(where: { $0.display == header.display })
      else { throw VirtualDeviceError.invalidReply }
      let id = VirtualWindowID(session: session, window: number, generation: header.generation)
      lastGeneration = header.generation
      windows[number] = Window(id: id, geometry: geometry, display: header.display)
      return Effects(events: [.bind(id, geometry: geometry, display: header.display)])

    case .command(let id, let operation, let input):
      if operation == .dismiss {
        guard header == nil else { throw VirtualDeviceError.invalidReply }
        guard windows[id.window]?.id == id else { return Effects() }
        return Effects(events: success ? [] : [.rejected(id, operation)])
      }
      guard var window = windows[id.window], window.id == id else {
        // A stopped event may have overtaken commands the guest had not read yet.
        guard !success else { throw VirtualDeviceError.invalidReply }
        return Effects()
      }
      if operation == .resize {
        guard let geometry = window.resizing else { throw VirtualDeviceError.invalidReply }
        let closing = window.close == .requested
        var effects = Effects()
        if success {
          guard let header, header.window == id.window, header.display == window.display,
            header.generation > lastGeneration
          else { throw VirtualDeviceError.invalidReply }
          let next = VirtualWindowID(
            session: session, window: id.window, generation: header.generation)
          lastGeneration = header.generation
          window = Window(
            id: next, geometry: geometry, display: header.display,
            binding: closing ? .skipped : .waiting, keys: window.keys, contacts: window.contacts)
          effects.events.append(.retire(id))
          if !closing {
            effects.events.append(.bind(next, geometry: geometry, display: header.display))
          }
        } else {
          window.resizing = nil
          window.close = .open
          effects.events.append(.rejected(id, .resize))
        }
        // Both input devices survive either outcome. Retry rejected releases once
        // on the surviving generation before another click or a queued close.
        effects.frames = try releaseInput(&window)
        windows[id.window] = window
        if closing { effects.frames += try send(.close, to: window.id) }
        return effects
      }
      if success {
        guard let header, current(header)?.id == id else { throw VirtualDeviceError.invalidReply }
      }
      if let input {
        if operation == .key {
          Press.complete(request, success: success, input: input, in: &window.keys)
        } else {
          Press.complete(request, success: success, input: input, in: &window.contacts)
        }
        windows[id.window] = window
      }
      if !success {
        var effects = Effects(events: [.rejected(id, operation)])
        if let input, input.action == .release, request < window.retryReleasesBefore,
          window.resizing == nil, window.close != .requested
        {
          // A newer press may already own this ID. Leave it and all other inputs alone.
          let index = input.index
          if operation == .key, window.keys[index]?.canRetryRelease == true {
            effects.frames = [try key(.up, code: index, in: &window)]
          } else if operation == .touch, let contact = window.contacts[index], contact.canRetryRelease,
            let point = contact.point
          {
            effects.frames = [try cancel(index, at: point, in: &window)]
          }
          windows[id.window] = window
        } else if operation == .close {
          // An empty display can still have held input if Android refuses to close it.
          window.close = .rejected
          effects.frames = try releaseInput(&window)
          windows[id.window] = window
        }
        return effects
      }
      if operation == .close {
        windows.removeValue(forKey: id.window)
        return Effects(events: window.retirement + [.closed(id)])
      }
      return Effects(events: operation == .launch ? [.launched(id)] : [])
    }
  }

  mutating func disconnect() -> [VirtualDeviceEvent] {
    guard phase != .ended else { return [] }
    phase = .ended
    let events = windows.values.flatMap(\.retirement)
    windows.removeAll()
    pending.removeAll()
    return events + [.disconnected]
  }
}
