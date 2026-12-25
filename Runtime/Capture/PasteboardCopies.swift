/// A PNG may finish after another request or a copy in a different app.
/// The request identifies which encoding the window still wants. The pasteboard
/// count tells whether the person copied something else in the meantime.
package struct PasteboardCopies {
  package final class Request: Sendable {
    fileprivate let changeCount: Int

    fileprivate init(changeCount: Int) { self.changeCount = changeCount }
  }

  private var latest: Request?

  package init() {}

  package mutating func begin(changeCount: Int) -> Request {
    let request = Request(changeCount: changeCount)
    latest = request
    return request
  }

  package mutating func finish(_ request: Request, changeCount: Int) -> Bool {
    guard latest === request else { return false }
    latest = nil
    return request.changeCount == changeCount
  }

  package mutating func cancel() { latest = nil }
}
