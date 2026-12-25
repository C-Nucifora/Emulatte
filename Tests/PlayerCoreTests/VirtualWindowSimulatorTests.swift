#if os(macOS)
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Virtual windows with the acceptance simulator", .timeLimit(.minutes(1)))
  struct VirtualWindowSimulatorTests {
    @Test(arguments: [false, true], [nil, "com.android.settings.Settings"] as [String?])
    func launchInputResizeAndCloseAcrossRealGuestSockets(
      endBeforeReply: Bool, activityOverride: String?
    ) async throws {
      try await withTemporaryFolder { runtime in
        let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let simulator = Process()
        let input = Pipe()
        let output = Pipe()
        simulator.executableURL = URL(filePath: "/usr/bin/env")
        simulator.currentDirectoryURL = runtime
        simulator.arguments = [
          "python3", "-I", "-B", "-c",
          """
          import sys
          sys.path.insert(0, sys.argv[1])
          from sim import Simulator, vdm
          with Simulator(".", vdm=True) as sim:
              sim.vdm.faults["end_before_ack"] = sys.argv[2] == "1"
              if sys.argv[3]:
                  sim.vdm.launchers[vdm.SETTINGS] = sys.argv[3]
              print(".", end="", flush=True)
              sys.stdin.readline()
          assert sim.operations == ["list", "image.info", "vdm.session", "vdm.frames", "vdm.frames"]
          assert not sim.vdm.session.windows
          """,
          tests.appending(path: "Acceptance").path, endBeforeReply ? "1" : "0",
          activityOverride ?? "",
        ]
        simulator.standardInput = input
        simulator.standardOutput = output
        try simulator.run()
        try await withTaskCancellationHandler {
          defer {
            input.fileHandleForWriting.closeFile()
            simulator.waitUntilExit()
            #expect(simulator.terminationStatus == 0)
          }
          try #require(output.fileHandleForReading.availableData == Data(".".utf8))
          let guest = GuestClient(runtime: runtime)
          let listed = try await guest.list()
          let settings = try #require(listed.apps.first { $0.package == "com.android.settings" })
          if let activityOverride { #expect(settings.activity == activityOverride) }
          try await exercise(guest, app: settings)
        } onCancel: {
          if simulator.isRunning { simulator.terminate() }
        }
      }
    }

    @MainActor
    private func exercise(_ guest: GuestClient, app: GuestApp) async throws {
      let control = guest.virtualDeviceControl()
      let (events, sink) = AsyncStream.makeStream(of: VirtualDeviceEvent.self)
      var replies = events.makeAsyncIterator()
      async let session: Void = listen(control, sink)
      defer { control.disconnect() }
      try #require(await replies.next() == .pending)
      guard case .ready(let uuid, _, _) = await replies.next() else {
        Issue.record("The simulator did not open a virtual device.")
        return
      }
      let portrait = VirtualWindowGeometry(width: 3, height: 5, density: 240)
      let landscape = VirtualWindowGeometry(width: 5, height: 3, density: 240)
      let first = VirtualWindowID(session: uuid, window: 17, generation: 1)
      let second = VirtualWindowID(session: uuid, window: 17, generation: 2)
      try control.open(window: first.window, package: app.package, geometry: portrait, ime: .hide)
      try #require(await replies.next() == .bind(first, geometry: portrait, display: 101))

      let original = try VirtualWindowFrames(
        id: first, width: portrait.width, height: portrait.height)
      let (pictures, source) = AsyncStream.makeStream(of: VirtualWindowFrame.self)
      var frames = pictures.makeAsyncIterator()
      async let reading: Void = attach(original, guest, control, source)
      // The simulator sends the empty display before the launch. Waiting for it also
      // proves that the next picture depends on releasing the first one.
      let blank = try #require(await frames.next())
      try #require(blank.id == first && blank.sequence == 1)
      #expect(Array(blank.bgra.prefix(4)) == [0, 0, 0, 255])
      try control.send(.launch(activity: app.activity), to: first)
      try #require(await replies.next() == .launched(first))
      try #require(
        await replies.next() == .top(first, package: app.package, activity: app.activity))
      let launched = try #require(await frames.next())
      #expect(launched.id == first && launched.sequence == 2)
      #expect(Array(launched.bgra.prefix(4)) == [215, 90, 40, 255])
      #expect(Array(launched.bgra.suffix(4)) == [213, 94, 42, 255])

      try control.send(.key(.down, keyCode: 29), to: first)
      try control.send(.key(.up, keyCode: 29), to: first)
      let typed = try #require(await frames.next())
      #expect(typed.id == first && typed.sequence == 3)
      #expect(Array(typed.bgra.prefix(4)) == [175, 180, 80, 255])
      try control.send(.resize(landscape), to: first)
      try #require(await replies.next() == .retire(first))
      original.retire()
      try await reading
      try #require(await replies.next() == .bind(second, geometry: landscape, display: 101))
      #expect(throws: VirtualDeviceError.staleWindow) { try control.send(.close, to: first) }

      let resized = try VirtualWindowFrames(
        id: second, width: landscape.width, height: landscape.height)
      let (replacement, next) = AsyncStream.makeStream(of: VirtualWindowFrame.self)
      var rotated = replacement.makeAsyncIterator()
      async let reattached: Void = attach(resized, guest, control, next)
      let picture = try #require(await rotated.next())
      #expect(picture.id == second && picture.sequence == 1)
      #expect(picture.width == 5 && picture.height == 3 && picture.bytesPerRow == 20)
      #expect(Array(picture.bgra.suffix(4)) == [131, 16, 124, 255])
      try control.send(.close, to: second)
      try #require(await replies.next() == .retire(second))
      resized.retire()
      try await reattached
      try #require(await replies.next() == .closed(second))
      control.disconnect()
      try await session
      #expect(await replies.next() == .disconnected)
      #expect(await replies.next() == nil)
    }

    @MainActor
    private func listen(
      _ control: VirtualDeviceControl, _ events: AsyncStream<VirtualDeviceEvent>.Continuation
    ) async throws {
      defer { events.finish() }
      try await control.run { events.yield($0) }
    }

    @MainActor
    private func attach(
      _ frames: VirtualWindowFrames, _ guest: GuestClient, _ control: VirtualDeviceControl,
      _ pictures: AsyncStream<VirtualWindowFrame>.Continuation
    ) async throws {
      defer { pictures.finish() }
      do {
        try await frames.run(
          client: guest,
          onReady: {
            do {
              try control.send(.bound, to: frames.id)
            } catch {
              Issue.record(error)
              frames.retire()
            }
          },
          onFrame: { pictures.yield($0) })
      } catch VirtualWindowFrameError.ended {
        // The simulator can close this socket before its retirement reaches the
        // control reader. The caller requires each picture and retirement in order.
      }
    }
  }
#endif
