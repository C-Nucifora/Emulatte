import PlayerInput
import Testing

@Suite("Virtual window key presses")
struct VirtualKeyPressesTests {
  private var keys = VirtualKeyPresses()

  private mutating func send(
    _ event: VirtualKeyPresses.Event, _ code: UInt16, command: Bool = false, function: Bool = false
  ) -> [VirtualKeyPresses.Key] {
    keys.handle(event, keyCode: code, command: command, function: function)
  }

  @Test mutating func leavesRepeatsToAndroidAndReleasesOnce() {
    #expect(send(.keyDown(isRepeat: true), 0) == [])
    #expect(send(.keyDown(isRepeat: false), 0) == [.down(29)])
    #expect(send(.keyDown(isRepeat: false), 0) == [])
    #expect(send(.keyDown(isRepeat: true), 0) == [])
    #expect(send(.keyDown(isRepeat: true), 1) == [])
    #expect(send(.keyUp, 0) == [.up(29)])
    #expect(send(.keyUp, 0) == [])
    #expect(send(.keyDown(isRepeat: true), 0) == [])
  }

  @Test(arguments: [(115, 122), (119, 123), (116, 92), (121, 93), (117, 112)] as [(UInt16, Int)])
  mutating func compactKeyboardNavigation(mac: UInt16, android: Int) {
    #expect(send(.flagsChanged(isDown: true), 63, function: true) == [])
    #expect(send(.keyDown(isRepeat: false), mac, function: true) == [.down(android)])
    #expect(send(.keyDown(isRepeat: true), mac, function: true) == [])
    #expect(send(.keyUp, mac, function: true) == [.up(android)])
    #expect(send(.keyDown(isRepeat: false), mac, function: true) == [.down(android)])
    #expect(send(.flagsChanged(isDown: false), 63) == [])
    #expect(send(.keyUp, mac) == [.up(android)])
    #expect(send(.keyUp, mac) == [])
  }

  @Test(arguments: [
    (123, 115, 122), (124, 119, 123), (126, 116, 92), (125, 121, 93), (51, 117, 112),
  ] as [(UInt16, UInt16, Int)])
  mutating func releasingFnCanChangeTheKeyUp(plain: UInt16, mapped: UInt16, android: Int) {
    #expect(send(.flagsChanged(isDown: true), 63, function: true) == [])
    #expect(send(.keyDown(isRepeat: false), mapped, function: true) == [.down(android)])
    #expect(send(.flagsChanged(isDown: false), 63) == [])
    #expect(send(.keyDown(isRepeat: true), plain) == [])
    #expect(send(.keyUp, plain) == [.up(android)])
    #expect(send(.keyUp, mapped) == [])
    // A dedicated navigation key still needs its own release.
    #expect(send(.keyDown(isRepeat: false), mapped) == [.down(android)])
    #expect(send(.keyUp, plain) == [])
    #expect(send(.keyUp, mapped) == [.up(android)])
  }

  @Test mutating func commandTakesPriorityOverFnNavigation() {
    #expect(send(.keyDown(isRepeat: false), 115, command: true, function: true) == [])
    #expect(send(.keyUp, 115, function: true) == [])
  }

  @Test mutating func plainEscapeStaysEscape() {
    #expect(send(.keyDown(isRepeat: false), 53) == [.down(111)])
    #expect(send(.keyUp, 53) == [.up(111)])
  }

  @Test mutating func resetForgetsBothKeysAndModifiers() {
    #expect(send(.flagsChanged(isDown: true), 56) == [.down(59)])
    #expect(send(.keyDown(isRepeat: false), 123) == [.down(21)])
    keys.reset()
    #expect(send(.keyDown(isRepeat: true), 123) == [])
    #expect(send(.keyUp, 123) == [])
    #expect(send(.flagsChanged(isDown: false), 56) == [])
    #expect(send(.keyDown(isRepeat: false), 123) == [.down(21)])
  }

  @Test(
    arguments: [(56, 60, 59, 60), (59, 62, 113, 114), (58, 61, 57, 58)]
      as [(UInt16, UInt16, Int, Int)])
  mutating func eachSideHasItsOwnRelease(left: UInt16, right: UInt16, first: Int, second: Int) {
    #expect(send(.flagsChanged(isDown: true), left) == [.down(first)])
    #expect(send(.flagsChanged(isDown: true), right) == [.down(second)])
    #expect(send(.flagsChanged(isDown: false), left) == [.up(first)])
    #expect(send(.flagsChanged(isDown: true), right) == [])
    #expect(send(.flagsChanged(isDown: false), right) == [.up(second)])
  }

  @Test mutating func capsLockTapsOncePerChange() {
    #expect(send(.flagsChanged(isDown: true), 57) == [.down(115), .up(115)])
    #expect(send(.flagsChanged(isDown: true), 57) == [])
    #expect(send(.flagsChanged(isDown: false), 57) == [.down(115), .up(115)])
  }

  @Test(arguments: [true, false])
  mutating func systemShortcutsEndEarlierPresses(command: Bool) {
    #expect(send(.keyDown(isRepeat: false), 0) == [.down(29)])
    #expect(send(.flagsChanged(isDown: true), 61) == [.down(58)])
    let releases = send(
      .flagsChanged(isDown: true), command ? 55 : 63, command: command, function: !command)
    #expect(releases == [.up(29), .up(58)])
    #expect(send(.keyDown(isRepeat: false), 1, command: command, function: !command) == [])
    #expect(send(.flagsChanged(isDown: true), 56, command: command, function: !command) == [])
    #expect(send(.keyDown(isRepeat: true), 0) == [])
    #expect(send(.keyUp, 0) == [])
    #expect(send(.keyUp, 1) == [])
    #expect(send(.flagsChanged(isDown: false), 56) == [])
  }

  @Test mutating func ignoresUnmappedKeysAndUnrelatedFlagChanges() {
    #expect(send(.keyDown(isRepeat: false), .max) == [])
    #expect(send(.flagsChanged(isDown: true), 0) == [])
    #expect(send(.keyDown(isRepeat: false), 56) == [])
  }
}
