import Foundation
import Testing

@testable import EngineClient

@Suite("Engine camera wire format")
struct CameraProtocolTests {
  @Test func switchesToBinaryAndSendsInlineJPEG() throws {
    #expect(EngineCommand.cameraFeed == Data("camera feed\n".utf8))
    let format = try #require(EngineCameraFormat(width: 1280, height: 720, fps: 30))
    let jpeg = Data([0xff, 0xd8, 10, 0, 0xff, 0xd9])
    let packet = try EngineCommand.cameraFrame(.front, format: format, jpeg: jpeg)
    #expect(packet == Data([1, 0, 0, 0, 0, 5, 0, 0, 208, 2, 0, 0, 6, 0, 0, 0]) + jpeg)
    #expect(try EngineEvent(line: "camera 1 on 1280 720 30") == .camera(.front, format))
    #expect(try EngineEvent(line: "camera 0 off") == .camera(.back, nil))
  }

  @Test func respectsGuestBufferSize() throws {
    let format = try #require(EngineCameraFormat(width: 640, height: 480, fps: 15))
    let jpeg = Data(count: 460800)
    let packet = try EngineCommand.cameraFrame(.back, format: format, jpeg: jpeg)
    #expect(packet.prefix(4) == Data(count: 4))
    #expect(packet.count == 16 + jpeg.count)
    for invalid in [Data(), Data(count: jpeg.count + 1)] {
      #expect(throws: EngineError.self) {
        try EngineCommand.cameraFrame(.back, format: format, jpeg: invalid)
      }
    }
  }

  @Test(arguments: [
    "camera", "camera 0 on", "camera 1 off 0 0 0", "camera 2 off",
    "camera 0 on 640 720 15", "camera 1 on 1920 1080 60", "camera 0 on -1 480 30",
  ])
  func rejectsInvalidStreamEvents(_ line: String) {
    #expect(throws: EngineError.protocolViolation(line: line)) { try EngineEvent(line: line) }
  }
}
