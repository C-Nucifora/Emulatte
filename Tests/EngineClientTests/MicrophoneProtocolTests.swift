#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
  import Foundation
  import Testing

  @testable import EngineClient

  @Suite("Engine microphone wire format", .timeLimit(.minutes(1)))
  struct MicrophoneProtocolTests {
    @Test func encodesOnAndOffLines() throws {
      #expect(try EngineCommand.microphone(true).encoded() == "microphone on")
      #expect(try EngineCommand.microphone(false).encoded() == "microphone off")
    }

    @Test func sendsMicrophoneCommandsOverControlSocket() async throws {
      let path = FileManager.default.temporaryDirectory
        .appending(path: "mic-\(UUID().uuidString.prefix(8)).sock").path
      defer { unlink(path) }

      let listener = try openControlSocket(at: path)
      defer { close(listener) }

      let received: Task<[String], Error> = Task.detached {
        var accepted: Int32
        repeat {
          accepted = accept(listener, nil, nil)
        } while accepted < 0 && errno == EINTR
        guard accepted >= 0 else {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(accepted) }

        var lines: [String] = []
        for reply in ["ok\n", "ok\n", "error microphone busy\n"] {
          lines.append(try readLine(from: accepted))
          try writeAll(Data(reply.utf8), to: accepted)
        }
        return lines
      }

      let control = try EngineControl(socketPath: path)
      defer { control.close() }

      try await control.perform(.microphone(true))
      try await control.perform(.microphone(false))
      await #expect(throws: EngineError.rejected(command: "microphone on", reason: "microphone busy"))
      {
        try await control.perform(.microphone(true))
      }

      let lines = try await received.value
      #expect(lines == ["microphone on", "microphone off", "microphone on"])
    }

    /// An answer that comes after the deadline still belongs to its own command.
    @Test func aSilentEngineEndsTheWaitButNotTheConnection() async throws {
      let path = FileManager.default.temporaryDirectory
        .appending(path: "mic-\(UUID().uuidString.prefix(8)).sock").path
      defer { unlink(path) }
      let listener = try openControlSocket(at: path)
      defer { close(listener) }
      let (gaveUp, signal) = AsyncStream.makeStream(of: Void.self)
      let engine = Task.detached {
        let accepted = accept(listener, nil, nil)
        guard accepted >= 0 else { throw POSIXError(.EIO) }
        defer { close(accepted) }
        _ = try readLine(from: accepted)
        for await _ in gaveUp { break }
        try writeAll(Data("ok late\n".utf8), to: accepted)
        _ = try readLine(from: accepted)
        try writeAll(Data("ok stats\n".utf8), to: accepted)
      }
      let control = try EngineControl(socketPath: path)
      defer { control.close() }
      await #expect(throws: EngineError.noReply(command: "resume")) {
        try await control.perform(.resume, timeout: .milliseconds(50))
      }
      signal.yield()
      #expect(try await control.features() == ["stats"])
      try await engine.value
    }

    /// The way a pause turns the microphone off while a request to turn it on is
    /// on its way. The engine must hear off last, or it goes on recording.
    @Test func aCancelledCommandNeverOvertakesTheNextOne() async throws {
      let path = FileManager.default.temporaryDirectory
        .appending(path: "mic-\(UUID().uuidString.prefix(8)).sock").path
      defer { unlink(path) }
      let listener = try openControlSocket(at: path)
      defer { close(listener) }
      let rounds = 20_000
      let received: Task<Int, Error> = Task.detached {
        let accepted = accept(listener, nil, nil)
        guard accepted >= 0 else { throw POSIXError(.EIO) }
        defer { close(accepted) }
        var recording = false
        var left = 0
        var round = 0
        while round < rounds {
          let line = try readLine(from: accepted)
          try writeAll(Data("ok\n".utf8), to: accepted)
          switch line {
          case "microphone on": recording = true
          case "microphone off": recording = false
          default:
            // A round is over once both of its commands had their chance.
            if recording { left += 1 }
            round += 1
          }
        }
        return left
      }
      let control = try EngineControl(socketPath: path)
      defer { control.close() }
      for round in 0..<rounds {
        let turnOn = Task.detached { try await control.perform(.microphone(true)) }
        for _ in 0..<(round % 400) { _ = Task.isCancelled }
        turnOn.cancel()
        control.post(.microphone(false))
        _ = await turnOn.result
        control.post(.motionOff)
      }
      let left = try await received.value
      #expect(left == 0)
    }
  }

  func openControlSocket(at path: String) throws -> Int32 {
    #if canImport(Darwin)
      let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    #else
      let fd = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var address = sockaddr_un()
    let bytes = Array(path.utf8)
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    address.sun_family = sa_family_t(AF_UNIX)
    #if canImport(Darwin)
      address.sun_len = UInt8(size)
    #endif
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    let bound = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
    }
    guard bound == 0, listen(fd, 1) == 0 else {
      let code = errno
      close(fd)
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    return fd
  }

  func readLine(from fd: Int32) throws -> String {
    var bytes: [UInt8] = []
    var byte: UInt8 = 0
    while true {
      let count = recv(fd, &byte, 1, 0)
      if count < 0 {
        let code = errno
        if code == EINTR { continue }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
      }
      guard count > 0 else { throw POSIXError(.ECONNRESET) }
      if byte == 10 { return String(decoding: bytes, as: UTF8.self) }
      bytes.append(byte)
    }
  }

  func writeAll(_ data: Data, to fd: Int32) throws {
    try data.withUnsafeBytes { buffer in
      var sent = 0
      while sent < buffer.count {
        let count = send(fd, buffer.baseAddress! + sent, buffer.count - sent, 0)
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        sent += count
      }
    }
  }
