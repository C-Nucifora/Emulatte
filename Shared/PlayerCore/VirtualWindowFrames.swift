import Foundation
import Synchronization

/// One CPU window generation. Keep this owner across reconnects so its sequence never resets.
/// On resize, retire it and create a new owner for the new generation.
@MainActor
public final class VirtualWindowFrames {
  public let id: VirtualWindowID
  private let layout: VirtualFrameLayout
  private var binding: VirtualFrameBinding?
  private var lastSequence: Int64 = 0
  private var retired = false

  public init(id: VirtualWindowID, width: Int, height: Int, bytesPerRow: Int? = nil) throws {
    self.id = id
    layout = try VirtualFrameLayout(
      id: id, width: width, height: height, bytesPerRow: bytesPerRow)
  }

  #if os(macOS)
    /// Opens a fresh socket. Launch or replay only after onReady. An unexpected disconnect
    /// throws. Clear the last picture before trying to attach again.
    public func run(
      client: GuestClient, onReady: @escaping @MainActor @Sendable () -> Void,
      onFrame: @escaping @MainActor @Sendable (VirtualWindowFrame) -> Void
    ) async throws {
      try await run(
        socket: GuestSocket(), path: client.labSocketPath, onReady: onReady, onFrame: onFrame)
    }
  #endif

  /// Stops delivery immediately. The running task waits for an accepted frame's release and
  /// reports any failure to drain it. Cancelling that task aborts even a partial payload.
  public func retire() {
    retired = true
    binding?.stop(draining: true)
  }

  /// Drain and release the previous activity's frames without disconnecting this display.
  func discardPendingFrames() {
    binding?.discardPendingFrames()
  }

  func run(
    socket: any VirtualFrameSocket, path: String,
    onReady: @escaping @MainActor @Sendable () -> Void,
    onFrame: @escaping @MainActor @Sendable (VirtualWindowFrame) -> Void
  ) async throws {
    guard !retired else { throw VirtualWindowFrameError.retired }
    guard binding == nil else { throw VirtualWindowFrameError.alreadyRunning }
    let connection = VirtualFrameBinding(socket: socket, layout: layout, after: lastSequence)
    binding = connection
    defer {
      lastSequence = connection.lastSequence
      binding = nil
    }
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      let result = await withCheckedContinuation { continuation in
        #if os(Linux)
          // A frame read can block for the entire session. Leave global workers
          // available for the control messages that retire these readers.
          let reader = DispatchQueue(label: "PlayerCore.VirtualWindow.frames", qos: .userInitiated)
        #else
          let reader = DispatchQueue.global(qos: .userInitiated)
        #endif
        reader.async {
          continuation.resume(
            returning: Result {
              try connection.receive(path: path, onReady: onReady, onFrame: onFrame)
            })
        }
      }
      try Task.checkCancellation()
      try result.get()
    } onCancel: {
      connection.stop(draining: false)
    }
  }
}

/// Only the frame worker reads and writes. Another thread can interrupt blocked I/O.
protocol VirtualFrameSocket: Sendable {
  func connect(path: String) throws
  func read(_ size: Int) throws -> Data
  func write(_ data: Data) throws
  func cancel()
}

#if os(macOS)
  extension GuestSocket: VirtualFrameSocket {}
#endif

/// A release belongs to this socket, even if a different generation has already attached.
private final class VirtualFrameBinding: Sendable {
  private struct State {
    var lastSequence: Int64
    var discardedThrough: Int64 = 0
    var accepted = false
    var stopped = false
    var pending: VirtualWindowFrame?
  }

  private let socket: any VirtualFrameSocket
  private let layout: VirtualFrameLayout
  private let state: Mutex<State>

  init(socket: any VirtualFrameSocket, layout: VirtualFrameLayout, after sequence: Int64) {
    self.socket = socket
    self.layout = layout
    state = Mutex(State(lastSequence: sequence))
  }

  var lastSequence: Int64 { state.withLock { $0.lastSequence } }
  private var stopped: Bool { state.withLock { $0.stopped } }

  func discardPendingFrames() {
    state.withLock { state in
      // lastSequence advances when the header is accepted. Its pixels may still be in transit.
      state.discardedThrough = state.lastSequence
      state.pending = nil
    }
  }

  func stop(draining: Bool) {
    let interrupt = state.withLock { state in
      state.stopped = true
      state.pending = nil
      return !draining || !state.accepted
    }
    if interrupt { socket.cancel() }
  }

  func receive(
    path: String, onReady: @escaping @MainActor @Sendable () -> Void,
    onFrame: @escaping @MainActor @Sendable (VirtualWindowFrame) -> Void
  ) throws {
    defer { stop(draining: false) }
    do {
      try socket.connect(path: path)
      try socket.write(VirtualFrameWire.request(layout.id))
      guard try VirtualFrameWire.read(for: layout, from: socket.read) == .ready else {
        throw VirtualWindowFrameError.invalidReply
      }
      DispatchQueue.main.async { [weak self] in
        if let self, !self.stopped { onReady() }
      }
      while !stopped {
        #if os(macOS)
          try autoreleasepool { try receiveFrame(onFrame) }
        #else
          try receiveFrame(onFrame)
        #endif
      }
    } catch {
      // Retirement interrupts an idle socket. A failed payload or release still matters.
      if !state.withLock({ $0.stopped && !$0.accepted }) { throw error }
    }
  }

  private func receiveFrame(
    _ onFrame: @escaping @MainActor @Sendable (VirtualWindowFrame) -> Void
  ) throws {
    let reply: VirtualFrameWire
    do {
      reply = try VirtualFrameWire.read(for: layout, from: socket.read)
    } catch let error as VirtualWindowFrameError {
      throw error
    } catch {
      // Android can retire the reader before replying on the control socket.
      // Never classify an interrupted payload or a failed release as retirement.
      throw VirtualWindowFrameError.ended
    }
    guard case .frame(let sequence) = reply else { throw VirtualWindowFrameError.invalidReply }
    let newer = try state.withLock { state in
      guard !state.stopped else { throw CancellationError() }
      state.accepted = true
      // Reattaching cannot replay this sequence, even if the payload ends early.
      guard sequence > state.lastSequence else { return false }
      state.lastSequence = sequence
      return true
    }

    // Even a duplicate carries a payload. Release once the bytes are private, before doing any
    // conversion or waiting for the main actor. A partial read instead closes this socket.
    let pixels = try socket.read(layout.payloadBytes)
    guard pixels.count == layout.payloadBytes else { throw VirtualWindowFrameError.invalidReply }
    try socket.write(VirtualFrameWire.request(layout.id, releasing: sequence))
    state.withLock { $0.accepted = false }
    guard newer, !stopped else { return }
    let frame = try layout.frame(sequence: sequence, rgba: consume pixels)

    // A single queued callback picks up the newest complete picture when the main actor is free.
    let schedule = state.withLock { state in
      guard !state.stopped, sequence > state.discardedThrough else { return false }
      let empty = state.pending == nil
      state.pending = frame
      return empty
    }
    if schedule {
      DispatchQueue.main.async { [weak self] in
        let next = self?.state.withLock { state in
          defer { state.pending = nil }
          return state.pending
        }
        if let next { onFrame(next) }
      }
    }
  }
}
