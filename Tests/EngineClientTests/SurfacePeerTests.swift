import Darwin
import Foundation
import Testing

@testable import EngineClient

@Suite("Control connection peer")
struct SurfacePeerTests {
  @Test func identifiesTheProcessThatListens() throws {
    let path = FileManager.default.temporaryDirectory
      .appending(path: "peer-\(UUID().uuidString.prefix(8)).sock").path
    defer { unlink(path) }
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    try #require(listener >= 0)
    defer { close(listener) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    try #require(bound == 0 && listen(listener, 1) == 0)

    let control = try EngineControl(socketPath: path)
    defer { control.close() }
    let token = try #require(control.peer)
    #expect(pid_t(bitPattern: token.val.5) == getpid())
    #expect(token.val.1 == geteuid())
  }
}
