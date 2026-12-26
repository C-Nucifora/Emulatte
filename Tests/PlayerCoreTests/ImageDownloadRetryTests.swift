import Foundation
import Testing

@testable import ImageStore

@Suite("Download tries")
struct DownloadRetryTests {
  private struct Other: Error, Equatable {}
  private struct Final: Error, Equatable {}

  /// The runs and the recorded waits for an operation that fails with `errors` in turn and then
  /// succeeds. Nothing sleeps.
  private func run(
    _ errors: [any Error], passingTries: Int = DownloadRetry.chunkTries
  ) async -> (runs: Int, waits: [Duration], worked: Bool) {
    var runs = 0
    var waits: [Duration] = []
    var worked = false
    do {
      try await DownloadRetry.run(
        passingTries: passingTries, backoff: { waits.append($0) }, isOther: { $0 is Other }
      ) {
        runs += 1
        if runs <= errors.count { throw errors[runs - 1] }
      }
      worked = true
    } catch {}
    return (runs, waits, worked)
  }

  private func seconds(_ values: [Int]) -> [Duration] { values.map { .seconds($0) } }

  @Test func aFailureThatCanPassGetsSixTries() async {
    let failed = await run(Array(repeating: PassingFailure(), count: 9))
    #expect(failed.runs == 6 && !failed.worked)
    #expect(failed.waits == seconds([1, 2, 4, 8, 16]))
    let late = await run(Array(repeating: PassingFailure(), count: 5))
    #expect(late.runs == 6 && late.worked)
  }

  @Test func theCallerSetsHowOftenAPassingFailureIsTried() async {
    let failed = await run(Array(repeating: PassingFailure(), count: 9), passingTries: 3)
    #expect(failed.runs == 3 && failed.waits == seconds([1, 2]) && !failed.worked)
  }

  @Test func anyOtherDownloadFailureKeepsThreeTries() async {
    let failed = await run(Array(repeating: Other(), count: 9))
    #expect(failed.runs == 3 && !failed.worked)
    #expect(failed.waits == seconds([1, 2]))
    // Also after passing failures have used up those three.
    let mixed = await run([PassingFailure(), PassingFailure(), Other(), PassingFailure()])
    #expect(mixed.runs == 3 && !mixed.worked)
  }

  @Test func anErrorThatIsNotADownloadFailureIsNotTriedAgain() async {
    let failed = await run([Final()])
    #expect(failed.runs == 1 && failed.waits.isEmpty && !failed.worked)
  }

  @Test func theAnswersThatCanChange() {
    for status in [408, 429, 500, 502, 503, 504, 599] {
      #expect(DownloadRetry.passes(status: status), "\(status)")
    }
    for status in [200, 302, 400, 401, 403, 404, 407, 409, 410, 416, 428, 499, 600] {
      #expect(!DownloadRetry.passes(status: status), "\(status)")
    }
  }
}
