import Foundation
import Testing

@testable import PlayerCore

struct JSONScanTests {
  @Test func countsOnlyStructuralDelimiters() throws {
    let data = Data(#"[{"a":"[],{}\"\\","b":[true,false,null]},[],42]"#.utf8)
    let scan = try JSONScan.read(data)
    #expect(scan.bytes == data.count)
    #expect(scan.arrayLength == 3)
    #expect(scan.values == 9)
    #expect(scan.depth == 3)
    #expect(try JSONScan.read(Data("[]".utf8)).arrayLength == 0)
    #expect(try JSONScan.read(Data("{}".utf8)).arrayLength == nil)
  }

  @Test(arguments: ["", "[", "[1,", "tru", "1e", "{", "{\"a\":", "[}", "[]{}", "\"x", "\"\\", "\"\\u00", "[1,]"])
  func unfinished(_ text: String) {
    #expect(throws: JSONScan.Failure.malformed) { try JSONScan.read(Data(text.utf8)) }
  }

  @Test func depthAndCounts() throws {
    func nested(_ n: Int) -> Data {
      Data((String(repeating: "[", count: n) + String(repeating: "]", count: n)).utf8)
    }
    #expect(try JSONScan.read(nested(64)).depth == 64)
    #expect(throws: JSONScan.Failure.tooLarge) { try JSONScan.read(nested(65)) }
    let data = Data("[1,2]".utf8)
    #expect(try JSONScan.read(data, maxValues: 3, maxArray: 2).values == 3)
    #expect(throws: JSONScan.Failure.tooLarge) { try JSONScan.read(data, maxValues: 2) }
    #expect(throws: JSONScan.Failure.tooLarge) { try JSONScan.read(data, maxArray: 1) }
  }
}
