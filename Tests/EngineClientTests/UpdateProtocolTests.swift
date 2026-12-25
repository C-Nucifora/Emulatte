import Testing

@testable import EngineClient

@Suite("Update commands")
struct UpdateProtocolTests {
  @Test func confirmNamesTheFolderThatRuns() throws {
    #expect(try EngineCommand.updateConfirm(current: 2).encoded() == "update-confirm 2")
    #expect(throws: EngineError.self) { try EngineCommand.updateConfirm(current: 0).encoded() }
  }
}
