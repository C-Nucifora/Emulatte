#if os(macOS)
  import AppKit
  import Carbon.HIToolbox
  import EngineClient
  import Foundation
  import IOKit.hidsystem
  import Testing

  @testable import PlayerInput

  @Suite("Key code mapping")
  struct KeyCodeMappingTests {
    @Test func namedConstantsMatchLinuxInputCodes() {
      #expect(KeyMap.backspace == 14)
      #expect(KeyMap.leftControl == 29)
      #expect(KeyMap.leftOption == 56)
      #expect(KeyMap.capsLock == 58)
      #expect(KeyMap.home == 102)
      #expect(KeyMap.end == 107)
      #expect(KeyMap.back == 158)
    }

    @Test(
      arguments: [
        (kVK_Escape, 1),
        (kVK_ANSI_1, 2), (kVK_ANSI_2, 3), (kVK_ANSI_3, 4), (kVK_ANSI_4, 5), (kVK_ANSI_5, 6),
        (kVK_ANSI_6, 7), (kVK_ANSI_7, 8), (kVK_ANSI_8, 9), (kVK_ANSI_9, 10), (kVK_ANSI_0, 11),
        (kVK_ANSI_Minus, 12), (kVK_ANSI_Equal, 13), (kVK_Delete, 14), (kVK_Tab, 15),
        (kVK_ANSI_Q, 16), (kVK_ANSI_W, 17), (kVK_ANSI_E, 18), (kVK_ANSI_R, 19), (kVK_ANSI_T, 20),
        (kVK_ANSI_Y, 21), (kVK_ANSI_U, 22), (kVK_ANSI_I, 23), (kVK_ANSI_O, 24), (kVK_ANSI_P, 25),
        (kVK_ANSI_LeftBracket, 26), (kVK_ANSI_RightBracket, 27), (kVK_Return, 28),
        (kVK_ANSI_A, 30), (kVK_ANSI_S, 31), (kVK_ANSI_D, 32), (kVK_ANSI_F, 33), (kVK_ANSI_G, 34),
        (kVK_ANSI_H, 35), (kVK_ANSI_J, 36), (kVK_ANSI_K, 37), (kVK_ANSI_L, 38),
        (kVK_ANSI_Semicolon, 39), (kVK_ANSI_Quote, 40), (kVK_ANSI_Backslash, 43),
        (kVK_ANSI_Z, 44), (kVK_ANSI_X, 45), (kVK_ANSI_C, 46), (kVK_ANSI_V, 47), (kVK_ANSI_B, 48),
        (kVK_ANSI_N, 49), (kVK_ANSI_M, 50),
        (kVK_ANSI_Comma, 51), (kVK_ANSI_Period, 52), (kVK_ANSI_Slash, 53), (kVK_Space, 57),
      ] as [(Int, UInt16)])
    func mapsMainKeyboardPositions(macKey: Int, linuxCode: UInt16) {
      #expect(KeyMap.code(for: UInt16(macKey)) == linuxCode)
    }

    @Test(
      arguments: [
        (kVK_F1, 59), (kVK_F2, 60), (kVK_F3, 61), (kVK_F4, 62), (kVK_F5, 63),
        (kVK_F6, 64), (kVK_F7, 65), (kVK_F8, 66), (kVK_F9, 67), (kVK_F10, 68),
        (kVK_F11, 87), (kVK_F12, 88),
        (kVK_F13, 183), (kVK_F14, 184), (kVK_F15, 185), (kVK_F16, 186),
        (kVK_F17, 187), (kVK_F18, 188), (kVK_F19, 189), (kVK_F20, 190),
      ] as [(Int, UInt16)])
    func mapsFunctionKeys(macKey: Int, linuxCode: UInt16) {
      #expect(KeyMap.code(for: UInt16(macKey)) == linuxCode)
    }

    @Test(
      arguments: [
        (kVK_Home, 102), (kVK_UpArrow, 103), (kVK_PageUp, 104), (kVK_LeftArrow, 105),
        (kVK_RightArrow, 106), (kVK_End, 107), (kVK_DownArrow, 108), (kVK_PageDown, 109),
        (kVK_Help, 110), (kVK_ForwardDelete, 111), (kVK_ContextualMenu, 127),
        (kVK_ANSI_KeypadClear, 69), (kVK_ANSI_KeypadMultiply, 55), (kVK_ANSI_KeypadMinus, 74),
        (kVK_ANSI_KeypadPlus, 78), (kVK_ANSI_KeypadDecimal, 83), (kVK_ANSI_KeypadEnter, 96),
        (kVK_ANSI_KeypadDivide, 98), (kVK_ANSI_KeypadEquals, 117),
        (kVK_ANSI_Keypad7, 71), (kVK_ANSI_Keypad8, 72), (kVK_ANSI_Keypad9, 73),
        (kVK_ANSI_Keypad4, 75), (kVK_ANSI_Keypad5, 76), (kVK_ANSI_Keypad6, 77),
        (kVK_ANSI_Keypad1, 79), (kVK_ANSI_Keypad2, 80), (kVK_ANSI_Keypad3, 81),
        (kVK_ANSI_Keypad0, 82),
        (kVK_JIS_Underscore, 89), (kVK_JIS_KeypadComma, 121), (kVK_JIS_Kana, 122),
        (kVK_JIS_Eisu, 123), (kVK_JIS_Yen, 124),
      ] as [(Int, UInt16)])
    func mapsNavigationKeypadAndJISKeys(macKey: Int, linuxCode: UInt16) {
      #expect(KeyMap.code(for: UInt16(macKey)) == linuxCode)
    }

    @Test @MainActor func swapsGraveAndSectionOnlyOnISOKeyboards() throws {
      let graveCode = try #require(KeyMap.code(for: UInt16(kVK_ANSI_Grave)))
      let sectionCode = try #require(KeyMap.code(for: UInt16(kVK_ISO_Section)))
      #expect(Set([graveCode, sectionCode]) == [41, 86])

      let isISO = Int(KBGetLayoutType(Int16(LMGetKbdType()))) == kKeyboardISO
      #expect(graveCode == (isISO ? 86 : 41))
      #expect(sectionCode == (isISO ? 41 : 86))
    }

    @Test(
      arguments: [
        UInt16(kVK_Command), UInt16(kVK_RightCommand),
        UInt16(kVK_Shift), UInt16(kVK_RightShift),
        UInt16(kVK_Control), UInt16(kVK_RightControl),
        UInt16(kVK_Option), UInt16(kVK_RightOption),
        UInt16(kVK_CapsLock), UInt16(kVK_Function),
        UInt16(kVK_VolumeUp), UInt16(kVK_VolumeDown), UInt16(kVK_Mute),
        200, .max,
      ])
    func returnsNilForModifierAndUnmappedKeyCodes(macKey: UInt16) {
      #expect(KeyMap.code(for: macKey) == nil)
    }

    @Test @MainActor func mappedCodesAreUniqueValidLinuxKeysAndDisjointFromModifiers() {
      var seen: Set<UInt16> = []
      let reserved: Set<UInt16> = [
        42, 54, KeyMap.leftControl, 97, KeyMap.leftOption, 100, KeyMap.capsLock, KeyMap.back,
      ]

      for macKey in UInt16(0)...UInt16(255) {
        guard let linuxCode = KeyMap.code(for: macKey) else { continue }
        #expect((1...248).contains(linuxCode))
        #expect(!reserved.contains(linuxCode))
        #expect(seen.insert(linuxCode).inserted)
      }

      #expect(seen.count == 107)
      #expect(EngineCommand.key(code: KeyMap.back, isDown: true) == .key(code: 158, isDown: true))
    }
  }

  @Suite("Modifier and shortcut handoff")
  struct ModifierHandoffTests {
    @Test(
      arguments: [
        NSEvent.ModifierFlags(),
        .command,
        .capsLock,
        .function,
        .numericPad,
        .help,
        [.command, .capsLock, .function, .numericPad, .help],
      ])
    func ignoresNonForwardedModifierFlags(flags: NSEvent.ModifierFlags) {
      #expect(KeyMap.modifiers(in: flags).isEmpty)
    }

    @Test func softwareModifierFlagsDefaultToLeftKeys() {
      #expect(KeyMap.modifiers(in: .shift) == [42])
      #expect(KeyMap.modifiers(in: .control) == [KeyMap.leftControl])
      #expect(KeyMap.modifiers(in: .option) == [KeyMap.leftOption])
      #expect(KeyMap.modifiers(in: [.shift, .control, .option]) == [42, 29, 56])
    }

    @Test func aKeyUpWithoutSideInformationCanKeepEitherModifierHeld() {
      #expect(
        KeyMap.modifiers(in: [.shift, .control, .option], bothIfUnspecified: true)
          == [42, 54, 29, 97, 56, 100])
      let mixed = modifierFlags(
        [.shift, .control, .option], mask: NX_DEVICERSHIFTKEYMASK, NX_DEVICELCTLKEYMASK)
      #expect(KeyMap.modifiers(in: mixed, bothIfUnspecified: true) == [54, 29, 56, 100])
    }

    @Test func onlyTheSideTheGameTookIsRemoved() {
      let both = modifierFlags(
        [.shift, .control, .option], mask: NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK,
        NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK, NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK)
      let left: Set<UInt16> = [UInt16(kVK_Shift), UInt16(kVK_Control), UInt16(kVK_Option)]
      let right: Set<UInt16> = [
        UInt16(kVK_RightShift), UInt16(kVK_RightControl), UInt16(kVK_RightOption),
      ]
      #expect(KeyMap.modifiers(in: KeyMap.inputFlags(both, excluding: left)) == [54, 97, 100])
      #expect(KeyMap.modifiers(in: KeyMap.inputFlags(both, excluding: right)) == [42, 29, 56])
      #expect(KeyMap.inputFlags(both, excluding: left.union(right)).isEmpty)
      #expect(KeyMap.inputFlags(both, excluding: [UInt16(kVK_ANSI_W)]) == both)
      // Software events have no side bits.
      let flags: NSEvent.ModifierFlags = [.control, .shift, .option, .command, .capsLock]
      #expect(KeyMap.inputFlags(flags, excluding: right) == [.command, .capsLock])
      #expect(KeyMap.inputFlags(flags, excluding: []) == flags)
    }

    @Test func deviceMasksDistinguishLeftRightAndSimultaneousModifiers() {
      #expect(KeyMap.modifiers(in: modifierFlags(.shift, mask: NX_DEVICELSHIFTKEYMASK)) == [42])
      #expect(KeyMap.modifiers(in: modifierFlags(.shift, mask: NX_DEVICERSHIFTKEYMASK)) == [54])
      #expect(
        KeyMap.modifiers(
          in: modifierFlags(.shift, mask: NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK))
          == [42, 54])

      #expect(
        KeyMap.modifiers(in: modifierFlags(.control, mask: NX_DEVICELCTLKEYMASK))
          == [KeyMap.leftControl])
      #expect(KeyMap.modifiers(in: modifierFlags(.control, mask: NX_DEVICERCTLKEYMASK)) == [97])
      #expect(
        KeyMap.modifiers(
          in: modifierFlags(.control, mask: NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK))
          == [29, 97])

      #expect(
        KeyMap.modifiers(in: modifierFlags(.option, mask: NX_DEVICELALTKEYMASK))
          == [KeyMap.leftOption])
      #expect(KeyMap.modifiers(in: modifierFlags(.option, mask: NX_DEVICERALTKEYMASK)) == [100])
      #expect(
        KeyMap.modifiers(
          in: modifierFlags(.option, mask: NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK))
          == [56, 100])
    }

    @Test func orphanDeviceMasksWithoutModifierFlagAreIgnored() {
      let orphanMasks = modifierFlags(
        [],
        mask: NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK,
        NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK,
        NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK)
      #expect(KeyMap.modifiers(in: orphanMasks).isEmpty)

      let mixed = modifierFlags(
        [.shift, .control, .option, .command, .capsLock, .function],
        mask: NX_DEVICELSHIFTKEYMASK, NX_DEVICERALTKEYMASK)
      #expect(KeyMap.modifiers(in: mixed) == [42, KeyMap.leftControl, 100])
    }

    @Test(
      arguments: [
        (kVK_LeftArrow, KeyMap.home, nil),
        (kVK_RightArrow, KeyMap.end, nil),
        (kVK_UpArrow, KeyMap.home, KeyMap.leftControl),
        (kVK_DownArrow, KeyMap.end, KeyMap.leftControl),
        (kVK_Delete, KeyMap.backspace, KeyMap.leftOption),
      ] as [(Int, UInt16, UInt16?)])
    @MainActor func translatesCommandNavigationAndDeleteShortcuts(
      macKey: Int, expectedCode: UInt16, expectedModifier: UInt16?
    ) throws {
      for flags: NSEvent.ModifierFlags in [.command, [.command, .shift]] {
        let event = try makeKeyEvent(keyCode: UInt16(macKey), flags: flags)
        let shortcut = try #require(KeyMap.shortcut(for: event))
        #expect(shortcut.code == expectedCode)
        #expect(shortcut.modifier == expectedModifier)
      }

      for systemFlags: NSEvent.ModifierFlags in [
        [.command, .control], [.command, .option], [.command, .control, .option],
      ] {
        let event = try makeKeyEvent(keyCode: UInt16(macKey), flags: systemFlags)
        #expect(KeyMap.shortcut(for: event) == nil)
      }
    }

    @Test func controlShortcutsMapOnlyAndroidLetters() {
      let expected: [String: UInt16] = [
        "a": 30, "b": 48, "c": 46, "f": 33, "g": 34, "i": 23, "k": 37, "l": 38,
        "p": 25, "r": 19, "s": 31, "t": 20, "u": 22, "v": 47, "x": 45, "y": 21, "z": 44,
      ]
      #expect(KeyMap.controlShortcuts == expected)

      for macWindowShortcut in ["h", "m", "n", "o", "q", "w"] {
        #expect(KeyMap.controlShortcuts[macWindowShortcut] == nil)
      }
    }

    @Test @MainActor func letterShortcutsMatchCommandCharacterRegardlessOfLayout() throws {
      let printableKeys = [
        kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
        kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
        kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
        kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
        kVK_ANSI_Y, kVK_ANSI_Z, kVK_ANSI_Semicolon, kVK_ANSI_Quote, kVK_ANSI_Comma,
        kVK_ANSI_Period, kVK_ANSI_Slash, kVK_ANSI_LeftBracket, kVK_ANSI_RightBracket,
        kVK_ANSI_Minus, kVK_ANSI_Equal,
      ]
      var seenLetters: Set<String> = []
      var sampleRemappedKey: (keyCode: UInt16, linuxCode: UInt16)?

      for key in printableKeys {
        let event = try makeKeyEvent(keyCode: UInt16(key), flags: .command)
        let letter = event.characters(byApplyingModifiers: .command)?.lowercased()
        if let letter { seenLetters.insert(letter) }
        if let letter, let expectedCode = KeyMap.controlShortcuts[letter] {
          let shortcut = try #require(KeyMap.shortcut(for: event))
          #expect(shortcut.code == expectedCode)
          #expect(shortcut.modifier == KeyMap.leftControl)
          if sampleRemappedKey == nil { sampleRemappedKey = (UInt16(key), expectedCode) }
        } else {
          #expect(KeyMap.shortcut(for: event) == nil)
        }
      }

      #expect(seenLetters.isSuperset(of: KeyMap.controlShortcuts.keys))
      #expect(seenLetters.isSuperset(of: ["h", "m", "n", "o", "q", "w"]))

      let sample = try #require(sampleRemappedKey)
      let shifted = try makeKeyEvent(keyCode: sample.keyCode, flags: [.command, .shift])
      let shiftedShortcut = try #require(KeyMap.shortcut(for: shifted))
      #expect(shiftedShortcut.code == sample.linuxCode)
      #expect(shiftedShortcut.modifier == KeyMap.leftControl)

      for systemFlags: NSEvent.ModifierFlags in [
        [.command, .control], [.command, .option], [.command, .control, .option],
      ] {
        let event = try makeKeyEvent(keyCode: sample.keyCode, flags: systemFlags)
        #expect(KeyMap.shortcut(for: event) == nil)
      }

      for nonLetterKey in [kVK_Space, kVK_Tab, kVK_Return, kVK_Escape, kVK_ANSI_1] {
        let event = try makeKeyEvent(keyCode: UInt16(nonLetterKey), flags: .command)
        #expect(KeyMap.shortcut(for: event) == nil)
      }
    }

    @Test func functionRemapsAndWordEditingSetsMatchMappedCodes() {
      let expectedFunctionRemaps = Set(
        [kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete]
          .compactMap { KeyMap.code(for: UInt16($0)) })
      #expect(KeyMap.functionRemaps == expectedFunctionRemaps)
      #expect(KeyMap.functionRemaps == [102, 107, 104, 109, 111])
      #expect(!KeyMap.functionRemaps.contains(KeyMap.backspace))

      let expectedWordEditing = Set(
        [kVK_Delete, kVK_LeftArrow, kVK_RightArrow, kVK_ForwardDelete]
          .compactMap { KeyMap.code(for: UInt16($0)) })
      #expect(KeyMap.wordEditing == expectedWordEditing)
      #expect(KeyMap.wordEditing == [14, 105, 106, 111])
      #expect(!KeyMap.wordEditing.contains(KeyMap.home))
      #expect(!KeyMap.wordEditing.contains(KeyMap.end))
    }
  }

  @Suite("Touch bindings")
  struct TouchBindingTests {
    @Test func codableRoundTripPreservesFieldsAndOrder() throws {
      let bindings = [
        TouchBinding(keyCode: UInt16(kVK_Space), label: "Space", x: 0.5, y: 0.85),
        TouchBinding(keyCode: UInt16(kVK_LeftArrow), label: "←", x: 0, y: 1),
        TouchBinding(keyCode: UInt16(kVK_ANSI_W), label: "W", x: 1, y: 0),
      ]
      let encoded = try JSONEncoder().encode(bindings)
      let decoded = try JSONDecoder().decode([TouchBinding].self, from: encoded)

      #expect(decoded == bindings)
      #expect(decoded[0].keyCode == UInt16(kVK_Space))
      #expect(decoded[1].label == "←")
      #expect(decoded[2].x == 1)
      #expect(decoded[2].y == 0)
    }

    @Test func equalityChecksEveryField() {
      let base = TouchBinding(keyCode: UInt16(kVK_ANSI_A), label: "A", x: 0.25, y: 0.75)
      #expect(base == TouchBinding(keyCode: UInt16(kVK_ANSI_A), label: "A", x: 0.25, y: 0.75))
      #expect(base != TouchBinding(keyCode: UInt16(kVK_ANSI_B), label: "A", x: 0.25, y: 0.75))
      #expect(base != TouchBinding(keyCode: UInt16(kVK_ANSI_A), label: "Left", x: 0.25, y: 0.75))
      #expect(base != TouchBinding(keyCode: UInt16(kVK_ANSI_A), label: "A", x: 0.3, y: 0.75))
      #expect(base != TouchBinding(keyCode: UInt16(kVK_ANSI_A), label: "A", x: 0.25, y: 0.8))
    }
  }

  private func modifierFlags(_ base: NSEvent.ModifierFlags, mask: Int32...)
    -> NSEvent.ModifierFlags
  {
    let raw = mask.reduce(base.rawValue) { $0 | UInt($1) }
    return NSEvent.ModifierFlags(rawValue: raw)
  }

  private func makeKeyEvent(
    keyCode: UInt16,
    flags: NSEvent.ModifierFlags = [],
    characters: String = ""
  ) throws -> NSEvent {
    try #require(
      NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: flags,
        timestamp: 0,
        windowNumber: 0,
        context: nil,
        characters: characters,
        charactersIgnoringModifiers: characters,
        isARepeat: false,
        keyCode: keyCode))
  }
#endif
