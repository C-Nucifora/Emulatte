import EngineClient
import GameControls

/// An engine touch command replaces every finger on the display at once.
@MainActor
package final class GameTouches: ControlsSink {
  private var contacts: [Int: TouchContact] = [:]
  private let send: ([TouchContact]) -> Void

  package init(send: @escaping ([TouchContact]) -> Void) {
    self.send = send
  }

  package func touchDown(contact id: Int, x: Double, y: Double) {
    contacts[id] = TouchContact(id: UInt32(id), x: x, y: y)
  }

  package func touchMove(contact id: Int, x: Double, y: Double) {
    touchDown(contact: id, x: x, y: y)
  }

  package func touchUp(contact id: Int, x: Double, y: Double) { contacts[id] = nil }

  package func touchesDidChange() {
    send(contacts.keys.sorted().compactMap { contacts[$0] })
  }
}
