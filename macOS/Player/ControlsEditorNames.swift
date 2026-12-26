import Carbon.HIToolbox
import Foundation
import GameControls

/// The words the editor uses for inputs, kinds and warnings.
@MainActor
enum ControlsEditorNames {
  static func handle(_ handle: GameControls.ControlHandle, of control: GameControls.Control)
    -> String
  {
    let name = control.label.isEmpty ? ControlsEditorNames.type(control.type) : control.label
    return switch handle {
    case .body: name
    case .radius, .corner: "Resize \(name)"
    case .end: "End of \(name)"
    case .step(let index): "\(name) step \(index + 1)"
    case .stepEnd(let index): "End of \(name) step \(index + 1)"
    }
  }

  static func adjustment(_ fit: ControlFit) -> String? {
    let name = handle(.body, of: fit.control)
    return switch fit.adjustment {
    case .moved:
      "\(name) is farther inside the picture at this window size. Your saved position hasn’t changed."
    case .smaller:
      "\(name) is smaller at this window size. Your saved size hasn’t changed."
    case nil: nil
    }
  }

  /// Keep a one-point keyboard move audible even on a large display.
  static func position(_ point: ControlPoint) -> String {
    let style = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0...2))
    return "\(point.x.formatted(style)) across, \(point.y.formatted(style)) down"
  }

  static func type(_ type: ControlType) -> String {
    switch type {
    case .tap: "Tap"
    case .toggle: "Toggle"
    case .turbo: "Turbo"
    case .joystick: "Joystick"
    case .mouseLook: "Mouse look"
    case .fire: "Fire"
    case .swipe: "Swipe"
    case .pinchRotate: "Pinch and rotate"
    case .macro: "Macro"
    case .tilt: "Tilt"
    case .shake: "Shake"
    }
  }

  static func role(_ role: BindingRole, of type: ControlType) -> String {
    switch role {
    case .main: type == .mouseLook ? "Capture pointer" : "Inputs"
    case .up: "Up"
    case .down: "Down"
    case .left: "Left"
    case .right: "Right"
    case .forward: "Forward"
    case .back: "Back"
    case .mouseTilt: "Hold to steer with the mouse"
    case .zoomIn: "Zoom in"
    case .zoomOut: "Zoom out"
    case .rotateClockwise: "Rotate clockwise"
    case .rotateCounterclockwise: "Rotate counterclockwise"
    }
  }

  static func binding(_ binding: InputBinding) -> String {
    switch binding {
    case .key(let code): key(code)
    case .mouse(let button): mouse(button)
    case .controller(let button): "Pad \(controller(button))"
    case .trigger(let side): side == .left ? "Left trigger" : "Right trigger"
    case .scroll(let direction): "Scroll \(direction.rawValue)"
    }
  }

  static func mouse(_ button: MouseButton) -> String {
    switch button {
    case .left: "Left click"
    case .right: "Right click"
    case .middle: "Middle click"
    case .back: "Mouse back"
    case .forward: "Mouse forward"
    }
  }

  static func controller(_ button: ControllerButton) -> String {
    switch button {
    case .a: "A"
    case .b: "B"
    case .x: "X"
    case .y: "Y"
    case .leftShoulder: "LB"
    case .rightShoulder: "RB"
    case .leftStick: "left stick click"
    case .rightStick: "right stick click"
    case .start: "Start"
    case .select: "Select"
    case .mode: "Home"
    case .dpadUp: "D-pad up"
    case .dpadDown: "D-pad down"
    case .dpadLeft: "D-pad left"
    case .dpadRight: "D-pad right"
    }
  }

  /// Keys that type nothing visible, or the same character as another key.
  private static let keys: [Int: String] = [
    kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete",
    kVK_Escape: "Esc", kVK_ForwardDelete: "Fwd Del", kVK_Help: "Help",
    kVK_ContextualMenu: "Menu", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑",
    kVK_DownArrow: "↓", kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "Pg Up",
    kVK_PageDown: "Pg Dn", kVK_Shift: "Left Shift", kVK_RightShift: "Right Shift",
    kVK_Control: "Left Control", kVK_RightControl: "Right Control", kVK_Option: "Left Option",
    kVK_RightOption: "Right Option", kVK_Command: "Command", kVK_RightCommand: "Right Command",
    kVK_Function: "Fn", kVK_CapsLock: "Caps Lock",
    kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
    kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17",
    kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    kVK_ANSI_Keypad0: "Num 0", kVK_ANSI_Keypad1: "Num 1", kVK_ANSI_Keypad2: "Num 2",
    kVK_ANSI_Keypad3: "Num 3", kVK_ANSI_Keypad4: "Num 4", kVK_ANSI_Keypad5: "Num 5",
    kVK_ANSI_Keypad6: "Num 6", kVK_ANSI_Keypad7: "Num 7", kVK_ANSI_Keypad8: "Num 8",
    kVK_ANSI_Keypad9: "Num 9", kVK_ANSI_KeypadDecimal: "Num .", kVK_ANSI_KeypadPlus: "Num +",
    kVK_ANSI_KeypadMinus: "Num -", kVK_ANSI_KeypadMultiply: "Num *",
    kVK_ANSI_KeypadDivide: "Num /", kVK_ANSI_KeypadEquals: "Num =",
    kVK_ANSI_KeypadEnter: "Enter", kVK_ANSI_KeypadClear: "Clear",
  ]

  /// Named by what the key types on the current layout.
  static func key(_ code: UInt16) -> String {
    if let name = keys[Int(code)] { return name }
    return typed(code)?.uppercased() ?? "Key \(code)"
  }

  private static func typed(_ code: UInt16) -> String? {
    guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
      let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
    else { return nil }
    let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
    var deadKeys: UInt32 = 0
    var length = 0
    var characters = [UniChar](repeating: 0, count: 4)
    let status = data.withUnsafeBytes { bytes -> OSStatus in
      guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else {
        return OSStatus(paramErr)
      }
      return UCKeyTranslate(
        layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
        OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, characters.count, &length,
        &characters)
    }
    guard status == noErr, length > 0 else { return nil }
    let text = String(utf16CodeUnits: characters, count: length)
      .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
    return text.isEmpty ? nil : text
  }

  static func warning(_ warning: ProfileWarning, in profile: ControlProfile) -> String {
    func label(_ id: String) -> String {
      profile.controls.first { $0.id == id }?.label ?? id
    }
    switch warning {
    case .shared(let input, let controls):
      let name = binding(input)
      guard controls.count > 1 else {
        return "\(name) is bound twice in \(label(controls.first ?? "")). Only one direction gets it."
      }
      let names = controls.map(label).joined(separator: " and ")
      return "\(name) is bound on \(names). The first one in the list takes it."
    case .toggleKey(let id):
      return "\(label(id)) uses the key that switches game controls off and on."
    case .escape(let id):
      return "\(label(id)) uses Esc, which releases the pointer during mouse look."
    case .command(let id):
      return "\(label(id)) uses Command, which belongs to the Mac."
    case .noCaptureBinding(let id):
      return "\(label(id)) has no input that captures the pointer."
    case .fireNeedsMouseLook(let id):
      return "\(label(id)) fires from the mouse only during mouse look. Add mouse look."
    case .takesLeftClick(let id):
      return "\(label(id)) takes the left click, so the mouse cannot tap Android."
    }
  }
}
