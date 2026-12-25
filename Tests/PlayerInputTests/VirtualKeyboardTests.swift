import PlayerInput
import Testing

@Suite("Android virtual keyboard")
struct VirtualKeyboardTests {
  @Test func mapsANSIKeyboardRowsToAndroidKeyEvents() {
    // Physical rows, including punctuation. Android's A is 29 and Return is 66.
    #expect(
      codes([50, 18, 19, 20, 21, 23, 22, 26, 28, 25, 29, 27, 24, 51])
        == [68, 8, 9, 10, 11, 12, 13, 14, 15, 16, 7, 69, 70, 67])
    #expect(
      codes([48, 12, 13, 14, 15, 17, 16, 32, 34, 31, 35, 33, 30, 42])
        == [61, 45, 51, 33, 46, 48, 53, 49, 37, 43, 44, 71, 72, 73])
    #expect(
      codes([0, 1, 2, 3, 5, 4, 38, 40, 37, 41, 39, 36])
        == [29, 47, 32, 34, 35, 36, 38, 39, 40, 74, 75, 66])
    #expect(
      codes([6, 7, 8, 9, 11, 45, 46, 43, 47, 44, 49])
        == [54, 52, 31, 50, 30, 42, 41, 55, 56, 76, 62])
  }

  @Test func mapsEscapeAndCursorKeysWithoutInvokingBackOrHome() {
    #expect(codes([53, 114, 115, 116, 117, 119, 121]) == [111, 124, 122, 92, 112, 123, 93])
    #expect(codes([123, 124, 125, 126]) == [21, 22, 20, 19])
  }

  @Test func keepsModifierSidesDistinct() {
    #expect(codes([56, 57, 58, 59, 60, 61, 62]) == [59, 115, 57, 113, 60, 58, 114])
  }

  @Test func mapsFunctionKeys() {
    #expect(
      codes([122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105])
        == [131, 132, 133, 134, 135, 136, 137, 138, 139, 140, 141, 142, 326])
  }

  @Test func mapsJISKeys() {
    // Yen, underscore (Ro), keypad comma, Eisu and Kana.
    #expect(codes([93, 94, 95, 102, 104]) == [216, 217, 159, 212, 218])
  }

  @Test func keepsKeypadDigitsOperatorsAndEnterDistinct() {
    #expect(codes([71, 81, 75, 67]) == [143, 161, 154, 155])
    #expect(codes([89, 91, 92, 78, 86, 87, 88, 69]) == [151, 152, 153, 156, 148, 149, 150, 157])
    #expect(codes([83, 84, 85, 82, 65, 76]) == [145, 146, 147, 144, 158, 160])
  }

  @Test(
    arguments: [
      54, 55, 63,  // Command and Fn
      72, 73, 74, 127,  // Volume, mute and power
      10, 107, 110, UInt16.max,  // ISO, F14, context menu and unknown
    ] as [UInt16])
  func leavesSystemAndUnsupportedKeysUnmapped(macKey: UInt16) {
    #expect(VirtualKeyboard.androidKeyCode(for: macKey) == nil)
  }

  private func codes(_ macKeys: [UInt16]) -> [Int?] {
    macKeys.map(VirtualKeyboard.androidKeyCode(for:))
  }
}
