import CoreGraphics
import Foundation

/// One thing for Android's input method to do, as a `text.attach` session carries it.
/// Counts and offsets are UTF-16 units.
enum TextInputOperation: Equatable, Sendable {
  /// Replaces the composing text, or `replacing` units before the caret that this session
  /// typed, and leaves the caret after the new text.
  case commit(text: String, replacing: Int)
  /// As `commit`, but the text stays open. `selection` lies within it.
  case compose(text: String, selection: Range<Int>, replacing: Int)
  case finish(suffix: Bool)
  /// Asks to hear once input has settled. A change of editor that a key, a click or an editor
  /// action caused is reported before the guest answers this.
  case settle
  case delete(before: Int)
  case action(id: Int)
  case key(code: Int, meta: Int)

  /// The body of the frame. Fields at their default are left out. `keys` are the raw keys
  /// sent since the last operation, as the engine's key codes, negative for a release, and
  /// `skipped` counts older ones that are not named.
  func frame(sequence: UInt64, keys: [Int] = [], skipped: Int = 0) throws -> Data {
    var body = Body(op: "", seq: sequence)
    body.keys = keys.isEmpty ? nil : keys
    body.skipped = skipped > 0 ? skipped : nil
    switch self {
    case .commit(let text, let replacing):
      body.op = "commit"
      body.text = text
      body.replace = replacing > 0 ? replacing : nil
    case .compose(let text, let selection, let replacing):
      body.op = "compose"
      body.text = text
      body.replace = replacing > 0 ? replacing : nil
      // The guest's default is a caret after the text.
      let end = text.utf16.count
      body.selection =
        selection == end..<end ? nil : [selection.lowerBound, selection.upperBound]
    case .finish(let suffix):
      body.op = "finish"
      body.suffix = suffix
    case .settle:
      // An older guest does not know the field, and then this only finishes composing text.
      body.op = "finish"
      body.settle = true
    case .delete(let before):
      body.op = "delete"
      body.before = before
    case .action(let id):
      body.op = "action"
      body.id = id
    case .key(let code, let meta):
      body.op = "key"
      body.code = code
      body.meta = meta == 0 ? nil : meta
    }
    return try JSONEncoder().encode(body)
  }

  private struct Body: Encodable {
    let v = 1
    var op: String
    let seq: UInt64
    var text: String?
    var replace: Int?
    var selection: [Int]?
    var settle: Bool?
    var suffix: Bool?
    var before: Int?
    var id: Int?
    var code: Int?
    var meta: Int?
    var keys: [Int]?
    var skipped: Int?
  }
}

/// What the guest says about the editor on the session's display. It never sends the
/// editor's text.
enum TextInputEvent: Equatable, Sendable {
  struct Editor: Equatable, Sendable {
    /// Android's ID for the display, which changes when the display is plugged in again.
    var display: Int
    var package: String
    var inputType: Int
    var imeOptions: Int
    /// Set only for an editor that names its own Return action.
    var action: Int?
    var isPassword: Bool
  }

  struct Caret: Equatable, Sendable {
    /// In pixels of the unrotated display, with y running down.
    var rect: CGRect
    var displaySize: CGSize
  }

  case ready
  /// An editor took input, or the same one started over because the app changed its text.
  case editor(Editor, restarted: Bool)
  /// No editor on this display takes text. `password` says that Android asks for one all the
  /// same, such as its screen lock, and takes it from the raw keyboard.
  case idle(password: Bool)
  /// Nil if the editor cannot say where its caret is.
  case caret(Caret?)
  /// The guest has dealt with every operation up to this number.
  case applied(UInt64)
  /// The guest is well and still waits for the app to run what was typed.
  case busy
  /// Something other than this session's operations moved the caret. What operations up to
  /// this number typed may no longer sit before it.
  case moved(through: UInt64, composing: Bool)

  /// Reads the body of a frame. Returns nil for an event this version does not know.
  static func read(_ body: Data) throws -> TextInputEvent? {
    guard let frame = try? CheckedJSON(body, bytes: 1 << 20).decode(Frame.self), frame.v == 1 else {
      throw GuestError.invalidReply
    }
    guard frame.ok else {
      throw GuestError.rejected(frame.error ?? "Android declined the text input session.")
    }
    switch frame.event {
    case "ready":
      return .ready
    case "idle":
      return .idle(password: frame.password ?? false)
    case "editor":
      guard let display = frame.display, let package = frame.package,
        let inputType = frame.inputType, let imeOptions = frame.imeOptions,
        let password = frame.password
      else { throw GuestError.invalidReply }
      return .editor(
        Editor(
          display: display, package: package, inputType: inputType, imeOptions: imeOptions,
          action: frame.action, isPassword: password), restarted: frame.restart ?? false)
    case "caret":
      guard let rect = frame.rect else { return .caret(nil) }
      guard rect.count == 4, let size = frame.size, size.count == 2,
        (rect + size).allSatisfy(\.isFinite), rect[2] >= rect[0], rect[3] >= rect[1],
        size[0] > 0, size[1] > 0
      else { throw GuestError.invalidReply }
      return .caret(
        Caret(
          rect: CGRect(x: rect[0], y: rect[1], width: rect[2] - rect[0], height: rect[3] - rect[1]),
          displaySize: CGSize(width: size[0], height: size[1])))
    case "applied":
      guard let seq = frame.seq else { throw GuestError.invalidReply }
      return .applied(seq)
    case "busy":
      return .busy
    case "moved":
      guard let seq = frame.seq else { throw GuestError.invalidReply }
      return .moved(through: seq, composing: frame.composing ?? false)
    case .some:
      return nil
    case nil:
      throw GuestError.invalidReply
    }
  }

  private struct Frame: Decodable {
    let v: Int
    let ok: Bool
    let error: String?
    let event: String?
    let display: Int?
    let package: String?
    let inputType: Int?
    let imeOptions: Int?
    let password: Bool?
    let restart: Bool?
    let action: Int?
    let rect: [Double]?
    let size: [Double]?
    let seq: UInt64?
    let composing: Bool?
  }
}
