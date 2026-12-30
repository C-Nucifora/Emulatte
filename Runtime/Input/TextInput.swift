import Foundation
#if canImport(CoreGraphics)
  import CoreGraphics
#endif

/// The way to Android's input method for one display. `InputView` types through it while an
/// Android editor has input there.
///
/// Counts and offsets are UTF-16 units, which is what both macOS and Android count in. Each
/// method returns the number of the operation it sent. Those numbers only grow. A return of 0
/// means that nothing was sent, because the guest is not connected.
///
/// PlayerCore's `TextInputSession` has exactly these methods, and `InputView` has the ones in its
/// `TextInputSessionDelegate`. Neither module imports the other, so the app declares both
/// conformances where it creates the window.
@MainActor
public protocol TextInputChannel: AnyObject {
  /// Replaces `units` before the caret, or the composing text if there is some, and leaves the
  /// caret after the new text.
  func commit(_ text: String, replacing units: Int) -> UInt64
  /// As `commit`, but the text stays open for the Mac's input method to change. `selection` is
  /// the part of it that the input method has selected.
  func compose(_ text: String, selection: Range<Int>, replacing units: Int) -> UInt64
  /// Makes the composing text ordinary text.
  func finishComposing(restoringSuffix: Bool) -> UInt64
  /// Asks the guest to report this as applied once input has settled. It reports a new editor
  /// before that. There is no composing text when this is called.
  func settle() -> UInt64
  /// Deletes text before the caret.
  func delete(before units: Int) -> UInt64
  /// Does what the editor's Return key does: search, send, go to the next field.
  func performEditorAction(_ action: Int) -> UInt64
  /// Presses and releases an Android key in the editor, in step with the text around it.
  func sendKey(_ keyCode: Int, metaState: Int) -> UInt64
  /// Names the raw keys that went to the engine's keyboard since the last operation, oldest
  /// first. Each is the engine's key code, negative for a release. `skipped` counts older
  /// ones that are left out. The next operation carries them, and the guest lets those keys
  /// pass before it types.
  func keysSent(_ keys: [Int], skipped: Int)
}

/// One thing to send over a `TextInputChannel`.
enum TextOperation: Equatable {
  case commit(String, replacing: Int)
  case compose(String, selection: Range<Int>, replacing: Int)
  case finish(suffix: Bool)
  case settle
  case delete(Int)
  case action(Int)
  case key(Int, meta: Int)
}

/// The Android editor that has input on this view's display.
struct TextInputEditor: Equatable {
  /// Android's current logical display id. The session itself follows a port.
  var display: Int
  var package: String
  /// `android.text.InputType` bits.
  var inputType: Int
  /// `android.view.inputmethod.EditorInfo` IME option bits.
  var imeOptions: Int
  /// The action for an editor that names its own Return key.
  var customAction: Int?
  var isPassword: Bool

  /// What Return should do here, or nil if the editor wants the key itself.
  ///
  /// Android's own keyboard decides the same way. A multi-line editor sets the flag that asks
  /// for no action, so Return makes a new line there. An editor without a particular action
  /// also gets the key, which is what apps expect from a real keyboard.
  var returnAction: Int? {
    guard imeOptions & AndroidText.noEnterAction == 0 else { return nil }
    if let customAction { return customAction }
    let action = imeOptions & AndroidText.actionMask
    return AndroidText.actions.contains(action) ? action : nil
  }
}

/// Constants from Android's SDK.
enum AndroidText {
  /// `EditorInfo.IME_MASK_ACTION` and `IME_FLAG_NO_ENTER_ACTION`.
  static let actionMask = 0xff
  static let noEnterAction = 0x4000_0000
  /// `IME_ACTION_GO`, `SEARCH`, `SEND`, `NEXT`, `DONE` and `PREVIOUS`. Not `UNSPECIFIED` or `NONE`.
  static let actions = 2...7

  /// `KeyEvent` key codes for the commands that macOS can send without a key press.
  static let enter = 66
  static let delete = 67
  static let forwardDelete = 112
  static let tab = 61
  static let escape = 111
  static let up = 19
  static let down = 20
  static let left = 21
  static let right = 22
  static let lineStart = 122
  static let lineEnd = 123
  static let pageUp = 92
  static let pageDown = 93

  /// The guest takes at most this many UTF-16 units in one operation.
  static let maxText = 16_384
}

/// Where the Android caret is, as the guest reports it.
struct TextCaret: Equatable {
  /// In pixels of the display, with y running down.
  var rect: CGRect
  var displaySize: CGSize

  /// The caret in a view that shows the display in `video`, with y running up as in AppKit.
  /// Returns nil for a caret that cannot be placed.
  func rect(in video: CGRect) -> CGRect? {
    guard displaySize.width > 0, displaySize.height > 0, !video.isEmpty,
      rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite
    else { return nil }
    let scaleX = video.width / displaySize.width
    let scaleY = video.height / displaySize.height
    // A caret that has scrolled out of sight stays at the nearest edge.
    let left = min(max(video.minX + rect.minX * scaleX, video.minX), video.maxX)
    let right = min(max(video.minX + rect.maxX * scaleX, left), video.maxX)
    let top = min(max(video.maxY - rect.minY * scaleY, video.minY), video.maxY)
    let bottom = min(max(video.maxY - rect.maxY * scaleY, video.minY), top)
    return CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
  }

  /// Where panels go when the editor cannot say where its caret is: just under `point`, which
  /// is the last click, or near the bottom left of the display.
  static func fallback(in video: CGRect, near point: CGPoint?) -> CGRect {
    let height = min(18, video.height)
    guard let point, video.contains(point) else {
      return CGRect(
        x: video.minX + min(16, video.width / 2), y: video.minY + min(16, video.height / 2),
        width: 0, height: height)
    }
    return CGRect(x: point.x, y: max(point.y - height / 2, video.minY), width: 0, height: height)
  }
}
