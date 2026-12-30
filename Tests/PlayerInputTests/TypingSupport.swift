import Foundation

@testable import PlayerInput

let noRange = NSRange(location: NSNotFound, length: 0)

/// A plain text field, the kind where Return makes a new line.
let notes = TextInputEditor(
  display: 9, package: "com.example.notes", inputType: 0x20001, imeOptions: 0x4000_0000,
  customAction: nil, isPassword: false)
/// A password field whose Return key says Done.
let bank = TextInputEditor(
  display: 9, package: "com.example.bank", inputType: 0x81, imeOptions: 6, customAction: nil,
  isPassword: true)
/// A single-line field whose Return key searches.
let search = TextInputEditor(
  display: 9, package: "com.example.browser", inputType: 0x1, imeOptions: 0x3, customAction: nil,
  isPassword: false)

final class Recorder<Value> {
  var values: [Value] = []
}

@MainActor
final class RecordingChannel: TextInputChannel {
  enum Call: Equatable {
    case commit(String, Int)
    case compose(String, Range<Int>, Int)
    case finish
    case finishBeforeSuffix
    case delete(Int)
    case action(Int)
    case key(Int, Int)
  }

  var calls: [Call] = []
  var sequence: UInt64 = 0
  var isConnected = true

  private func record(_ call: Call) -> UInt64 {
    guard isConnected else { return 0 }
    calls.append(call)
    sequence += 1
    return sequence
  }

  func commit(_ text: String, replacing units: Int) -> UInt64 { record(.commit(text, units)) }
  func compose(_ text: String, selection: Range<Int>, replacing units: Int) -> UInt64 {
    record(.compose(text, selection, units))
  }
  func finishComposing(restoringSuffix: Bool) -> UInt64 {
    record(restoringSuffix ? .finishBeforeSuffix : .finish)
  }
  func delete(before units: Int) -> UInt64 { record(.delete(units)) }
  func performEditorAction(_ action: Int) -> UInt64 { record(.action(action)) }
  func sendKey(_ keyCode: Int, metaState: Int) -> UInt64 { record(.key(keyCode, metaState)) }

  /// The numbers of the questions whether input has settled. They are not typing.
  var questions: [UInt64] = []
  func settle() -> UInt64 {
    guard isConnected else { return 0 }
    sequence += 1
    questions.append(sequence)
    return sequence
  }

  /// The keys named for each operation that had some, by the operation's number.
  var keysBefore: [UInt64: [Int]] = [:]
  func keysSent(_ keys: [Int], skipped: Int) { keysBefore[sequence + 1] = keys }
}

/// A clock that moves only when a test says so.
@MainActor
final class ManualClock {
  private var now = Duration.zero
  private var waits: [Int: (due: Duration, action: Delay.Action)] = [:]
  private var started = 0

  var delay: Delay {
    Delay(start: { [self] duration, action in
      started += 1
      let id = started
      waits[id] = (now + duration, action)
      return { [self] in waits[id] = nil }
    })
  }

  /// Everything due by then happens in turn, also what starts on the way.
  func advance(by duration: Duration) {
    let end = now + duration
    while let next = waits.filter({ $0.value.due <= end })
      .min(by: { ($0.value.due, $0.key) < ($1.value.due, $1.key) })
    {
      waits[next.key] = nil
      now = next.value.due
      next.value.action()
    }
    now = end
  }
}
