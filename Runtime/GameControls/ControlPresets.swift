/// Starting layouts for no game in particular. The user moves the controls onto
/// the buttons of the game.
public enum ControlPresets {
  public struct Preset: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let profile: ControlProfile
  }

  /// Profiles shipped for particular packages. There are none.
  public static let bundled: [String: ControlProfile] = [:]

  public static let all = [movementAndLook, twoButtons, arrowSwipes, tiltSteering]

  /// Mac virtual key codes.
  private enum Key {
    static let a: UInt16 = 0
    static let s: UInt16 = 1
    static let d: UInt16 = 2
    static let w: UInt16 = 13
    static let tab: UInt16 = 48
    static let left: UInt16 = 123
    static let right: UInt16 = 124
    static let down: UInt16 = 125
    static let up: UInt16 = 126
  }

  public static let movementAndLook = Preset(
    id: "movement-look", title: "WASD, mouse look and fire",
    profile: ControlProfile(
      name: "WASD, mouse look and fire",
      controls: [
        Control(
          id: "move", label: "Move",
          kind: .joystick(
            JoystickControl(
              center: ControlPoint(x: 0.22, y: 0.75), radius: 0.12, up: [.key(Key.w)],
              down: [.key(Key.s)], left: [.key(Key.a)], right: [.key(Key.d)]))),
        Control(
          id: "look", label: "Look",
          kind: .mouseLook(
            MouseLookControl(
              region: ControlRegion(x: 0.5, y: 0.1, width: 0.45, height: 0.5),
              toggle: [.key(Key.tab)]))),
        Control(
          id: "fire", label: "Fire",
          kind: .fire(
            ButtonControl(at: ControlPoint(x: 0.85, y: 0.75), bindings: [.mouse(.left)]))),
      ]))

  public static let twoButtons = Preset(
    id: "two-buttons", title: "Two tap buttons",
    profile: ControlProfile(
      name: "Two tap buttons",
      controls: [
        Control(
          id: "left", label: "Left",
          kind: .tap(
            ButtonControl(
              at: ControlPoint(x: 0.2, y: 0.8), bindings: [.key(Key.a), .key(Key.left)]))),
        Control(
          id: "right", label: "Right",
          kind: .tap(
            ButtonControl(
              at: ControlPoint(x: 0.8, y: 0.8), bindings: [.key(Key.d), .key(Key.right)]))),
      ]))

  public static let tiltSteering = Preset(
    id: "tilt-steering", title: "Tilt with A, D and the arrow keys",
    profile: ControlProfile(
      name: "Tilt with A, D and the arrow keys",
      controls: [
        Control(
          id: "steer", label: "Steer",
          kind: .tilt(
            TiltControl(
              left: [.key(Key.a), .key(Key.left)], right: [.key(Key.d), .key(Key.right)],
              forward: [.key(Key.up)], back: [.key(Key.down)])))
      ]))

  public static let arrowSwipes = Preset(
    id: "arrow-swipes", title: "Arrow keys as swipes",
    profile: ControlProfile(
      name: "Arrow keys as swipes",
      controls: [
        swipe("swipe-up", "Up", angle: 270, key: Key.up),
        swipe("swipe-down", "Down", angle: 90, key: Key.down),
        swipe("swipe-left", "Left", angle: 180, key: Key.left),
        swipe("swipe-right", "Right", angle: 0, key: Key.right),
      ]))

  private static func swipe(_ id: String, _ label: String, angle: Double, key: UInt16) -> Control {
    Control(
      id: id, label: label,
      kind: .swipe(
        SwipeControl(
          from: ControlPoint(x: 0.5, y: 0.5), angle: angle, distance: 0.2,
          bindings: [.key(key)])))
  }
}
