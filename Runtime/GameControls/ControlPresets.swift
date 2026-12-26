/// Each choice builds an ordinary editable profile. No saved file refers back
/// to the catalog, so changing a starting layout cannot change a user's game.
public enum ControlPresets {
  public struct Preset: Identifiable, Sendable {
    public let id: String
    public let title: String
    /// Resolve letter keys on the Mac's current keyboard layout.
    package let summary: @Sendable ((UInt16) -> String) -> String
    fileprivate let controls: @Sendable (Scale) -> [Control]

    public var profile: ControlProfile { profile(aspect: 1) }

    /// The width divided by the height of the Android picture, without bars.
    public func profile(aspect: Double) -> ControlProfile {
      ControlProfile(name: title, controls: controls(Scale(aspect: aspect)))
    }
  }

  /// Profiles shipped for particular packages. There are none.
  public static let bundled: [String: ControlProfile] = [:]

  public static let all = [
    movementAndLook, directionPad, movementAndSkills, twoButtons, arrowSwipes, tiltSteering,
  ]

  package static func available(hasMotion: Bool) -> [Preset] {
    all.filter { hasMotion || $0.id != tiltSteering.id }
  }

  /// Offsets from a bottom corner are fractions of the shorter side. A pad
  /// keeps equal spacing on both axes, even in a very wide or tall picture.
  fileprivate struct Scale {
    let x: Double
    let y: Double

    init(aspect: Double) {
      let aspect = aspect.isFinite && aspect > 0 ? aspect : 1
      x = min(1, 1 / aspect)
      y = min(1, aspect)
    }

    func left(_ across: Double, _ up: Double) -> ControlPoint {
      ControlPoint(x: across * x, y: 1 - up * y)
    }

    func right(_ across: Double, _ up: Double) -> ControlPoint {
      ControlPoint(x: 1 - across * x, y: 1 - up * y)
    }
  }

  /// Mac virtual key codes.
  private enum Key {
    static let a: UInt16 = 0
    static let s: UInt16 = 1
    static let d: UInt16 = 2
    static let z: UInt16 = 6
    static let x: UInt16 = 7
    static let w: UInt16 = 13
    static let l: UInt16 = 37
    static let j: UInt16 = 38
    static let k: UInt16 = 40
    static let tab: UInt16 = 48
    static let left: UInt16 = 123
    static let right: UInt16 = 124
    static let down: UInt16 = 125
    static let up: UInt16 = 126
  }

  private static func move(_ scale: Scale) -> Control {
    let radius = max(ControlLimits.joystickRadius.lowerBound, 0.12 * scale.y)
    // At the profile's minimum radius a very narrow picture needs more
    // clearance than the usual inset. Centre the stick if it cannot fit.
    let inset = radius / scale.y
    let center = scale.left(min(0.5, max(inset, 0.22)), max(inset, 0.25))
    return Control(
      id: "move", label: "Move",
      kind: .joystick(
        JoystickControl(
          center: center, radius: radius,
          up: [.key(Key.w)], down: [.key(Key.s)], left: [.key(Key.a)], right: [.key(Key.d)])))
  }

  private static func tap(_ id: String, _ label: String, _ at: ControlPoint, _ keys: UInt16...)
    -> Control
  {
    Control(
      id: id, label: label,
      kind: .tap(ButtonControl(at: at, bindings: keys.map(InputBinding.key))))
  }

  public static let movementAndLook = Preset(
    id: "movement-look", title: "Movement and Mouse Look",
    summary: { key in
      "\(movementKeys(key)) to move. Tab to capture the pointer. Left click to fire. Escape to release."
    },
    controls: { scale in
      [
        move(scale),
        Control(
          id: "look", label: "Look",
          kind: .mouseLook(
            MouseLookControl(
              region: ControlRegion(x: 0.5, y: 0.1, width: 0.45, height: 0.5),
              toggle: [.key(Key.tab)]))),
        Control(
          id: "fire", label: "Fire",
          kind: .fire(ButtonControl(at: scale.right(0.15, 0.25), bindings: [.mouse(.left)]))),
      ]
    })

  public static let directionPad = Preset(
    id: "direction-pad", title: "Direction Pad and Two Buttons",
    summary: { key in "Arrow keys to move. \(key(Key.z)) and \(key(Key.x)) for the two buttons." },
    controls: { scale in
      [
        tap("up", "Up", scale.left(0.22, 0.37), Key.up),
        tap("down", "Down", scale.left(0.22, 0.13), Key.down),
        tap("left", "Left", scale.left(0.10, 0.25), Key.left),
        tap("right", "Right", scale.left(0.34, 0.25), Key.right),
        tap("button-1", "Button 1", scale.right(0.30, 0.17), Key.z),
        tap("button-2", "Button 2", scale.right(0.13, 0.28), Key.x),
      ]
    })

  public static let movementAndSkills = Preset(
    id: "movement-skills", title: "Movement and Skills",
    summary: { key in
      "\(movementKeys(key)) to move. \(key(Key.j)), \(key(Key.k)) and \(key(Key.l)) for skills."
    },
    controls: { scale in
      [
        move(scale),
        tap("skill-1", "Skill 1", scale.right(0.42, 0.18), Key.j),
        tap("skill-2", "Skill 2", scale.right(0.27, 0.25), Key.k),
        tap("skill-3", "Skill 3", scale.right(0.12, 0.18), Key.l),
      ]
    })

  private static func movementKeys(_ key: (UInt16) -> String) -> String {
    [Key.w, Key.a, Key.s, Key.d].map(key).joined(separator: ", ")
  }

  public static let twoButtons = Preset(
    id: "two-buttons", title: "Two Tap Targets",
    summary: { key in
      "\(key(Key.a)) or Left Arrow to tap the left side. \(key(Key.d)) or Right Arrow to tap the right."
    },
    controls: { scale in
      [
        tap("left", "Left", scale.left(0.2, 0.2), Key.a, Key.left),
        tap("right", "Right", scale.right(0.2, 0.2), Key.d, Key.right),
      ]
    })

  public static let arrowSwipes = Preset(
    id: "arrow-swipes", title: "Four-Way Swipes",
    summary: { _ in "Press an arrow key to swipe from the center in that direction." },
    controls: { scale in
      let distance = max(ControlLimits.swipeDistance.lowerBound, 0.2 * scale.y)
      func swipe(_ id: String, _ label: String, _ angle: Double, _ key: UInt16) -> Control {
        Control(
          id: id, label: label,
          kind: .swipe(
            SwipeControl(
              from: ControlPoint(x: 0.5, y: 0.5), angle: angle, distance: distance,
              bindings: [.key(key)])))
      }
      return [
        swipe("swipe-up", "Up", 270, Key.up),
        swipe("swipe-down", "Down", 90, Key.down),
        swipe("swipe-left", "Left", 180, Key.left),
        swipe("swipe-right", "Right", 0, Key.right),
      ]
    })

  public static let tiltSteering = Preset(
    id: "tilt-steering", title: "Tilt Steering",
    summary: { key in
      "\(key(Key.a)) and \(key(Key.d)) to lean left and right. Arrow keys to tilt in any direction."
    },
    controls: { _ in
      [
        Control(
          id: "steer", label: "Steer",
          kind: .tilt(
            TiltControl(
              left: [.key(Key.a), .key(Key.left)], right: [.key(Key.d), .key(Key.right)],
              forward: [.key(Key.up)], back: [.key(Key.down)])))
      ]
    })
}
