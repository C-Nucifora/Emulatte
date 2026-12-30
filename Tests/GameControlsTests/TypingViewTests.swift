#if canImport(AppKit)
  import AppKit
  import Darwin
  import EngineClient
  import Testing

  @testable import GameControls
  @testable import PlayerInput

  /// Stands where Android's input method would. These tests only need an editor with input.
  @MainActor
  private final class Channel: TextInputChannel {
    private var sent: UInt64 = 0

    private func next() -> UInt64 {
      sent += 1
      return sent
    }

    func commit(_ text: String, replacing units: Int) -> UInt64 { next() }
    func compose(_ text: String, selection: Range<Int>, replacing units: Int) -> UInt64 { next() }
    func finishComposing(restoringSuffix: Bool) -> UInt64 { next() }
    func settle() -> UInt64 { next() }
    func delete(before units: Int) -> UInt64 { next() }
    func performEditorAction(_ action: Int) -> UInt64 { next() }
    func sendKey(_ keyCode: Int, metaState: Int) -> UInt64 { next() }
    func keysSent(_ keys: [Int], skipped: Int) {}
  }

  /// A socket for the view's engine connection. Nothing reads it.
  private final class Listener {
    let path: String
    private let folder: URL
    private let descriptor: Int32

    init() throws {
      folder = FileManager.default.temporaryDirectory.appending(
        path: "controls-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      path = folder.appending(path: "control.sock").path
      descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let bytes = Array(path.utf8)
      guard descriptor >= 0, bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
        throw POSIXError(.ENAMETOOLONG)
      }
      withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
      let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      guard bound == 0, listen(descriptor, 1) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }

    deinit {
      close(descriptor)
      try? FileManager.default.removeItem(at: folder)
    }
  }

  /// The window's part: asks the view what typing is doing, then asks the rule.
  @MainActor
  private final class Mapper: ControlsSink {
    private var order = KeyOrder()
    private let view: InputView
    private(set) var session: ControlsSession?
    private(set) var fingers: Set<Int> = []

    init(view: InputView, controls: [Control]) throws {
      self.view = view
      session = try ControlsSession(
        profile: ControlProfile(name: "n", controls: controls), width: 1000, height: 500,
        sink: self)
    }

    func touchDown(contact id: Int, x: Double, y: Double) { fingers.insert(id) }
    func touchMove(contact id: Int, x: Double, y: Double) {}
    func touchUp(contact id: Int, x: Double, y: Double) { fingers.remove(id) }
    func touchesDidChange() {}

    /// True when the controls used the key. False leaves it to the view.
    func key(_ code: UInt16, isDown: Bool) -> Bool {
      guard let session else { return false }
      let typing = KeyOrder.Typing(
        isTypingText: view.isTypingText, isComposing: view.isComposingText)
      return order.route(
        ControlsKeyEvent(code: code, isDown: isDown, time: 0), to: session, typing: typing)
    }
  }

  @MainActor
  @Suite("Game controls beside a view that types")
  struct TypingViewTests {
    private static let tab: UInt16 = 48
    private let listener: Listener
    private let view: InputView
    private let channel = Channel()
    private let mapper: Mapper

    init() throws {
      listener = try Listener()
      view = InputView(
        frame: NSRect(x: 0, y: 0, width: 100, height: 200), display: 3,
        control: try EngineControl(socketPath: listener.path))
      view.textInput = channel
      view.clickedContent = true
      var look = mouseLook(stick: nil)
      look.setBindings([.key(Self.tab)], for: .main)
      mapper = try Mapper(
        view: view,
        controls: [
          joystick(travelTime: 0, stick: nil), look, tapButton("jump", 0.8, 0.5, .key(Keys.space)),
        ])
    }

    private func focusEditor(isPassword: Bool = false) {
      view.textInputEditorChanged(
        display: 9, package: "com.example.game", inputType: isPassword ? 0x81 : 0x1, imeOptions: 6,
        action: nil, isPassword: isPassword, restarted: false)
    }

    private func compose(_ text: String) {
      view.setMarkedText(
        text, selectedRange: NSRange(location: text.utf16.count, length: 0),
        replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    /// The typing checklist's item: with controls bound, open a text field.
    @Test func boundKeysPassWhileTheViewTypesText() {
      #expect(mapper.key(Keys.space, isDown: true))
      #expect(mapper.key(Keys.space, isDown: false))

      focusEditor()
      #expect(view.isTypingText)
      for code in [Keys.space, Keys.w, Keys.grave, Self.tab] {
        #expect(!mapper.key(code, isDown: true))
        #expect(!mapper.key(code, isDown: false))
      }
      #expect(mapper.fingers.isEmpty)
      #expect(mapper.session?.isEnabled == true)

      // The field is gone. No switch is needed to play again.
      view.textInputEditorLost()
      #expect(!view.isTypingText)
      #expect(mapper.key(Keys.space, isDown: true))
      #expect(mapper.fingers.count == 1)
    }

    /// A password field gives no input context, and the keyboard layout types into it.
    @Test func aBoundKeyInAPasswordFieldIsTyped() {
      focusEditor(isPassword: true)
      #expect(view.inputContext == nil)
      #expect(view.isTypingText && !view.isComposingText)
      for code in [Keys.space, Keys.w, Keys.grave] {
        #expect(!mapper.key(code, isDown: true))
        #expect(!mapper.key(code, isDown: false))
      }
      #expect(mapper.fingers.isEmpty)
    }

    @Test func aCompositionKeepsEscape() {
      #expect(mapper.key(Self.tab, isDown: true))
      #expect(mapper.key(Self.tab, isDown: false))
      #expect(mapper.session?.isPointerCaptured == true)

      focusEditor()
      compose("ni")
      #expect(view.isComposingText)
      // Esc cancels the open text, and Space picks a candidate.
      #expect(!mapper.key(KeyOrder.escapeKey, isDown: true))
      #expect(!mapper.key(Keys.space, isDown: true))
      #expect(mapper.session?.isPointerCaptured == true)

      view.unmarkText()
      #expect(!view.isComposingText && view.isTypingText)
      #expect(mapper.key(KeyOrder.escapeKey, isDown: true))
      #expect(mapper.session?.isPointerCaptured == false)
    }
  }
#endif
