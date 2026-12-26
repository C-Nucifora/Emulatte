import AppKit
import Darwin
import EngineClient
import SwiftUI

struct EngineMetricsView: View {
  let pid: pid_t
  let session: RuntimeManager
  @State private var stats: EngineStats?
  @State private var statsFailure: String?
  @State private var expanded = false
  @State private var windowVisible = false
  @State private var inView = true
  @State private var sample: EngineSample?
  @State private var cpu: Double?
  @State private var failure: EngineSample.Failure?

  private var activePID: pid_t? { expanded && inView && windowVisible ? pid : nil }

  var body: some View {
    Section {
      DisclosureGroup("How Android uses this Mac", isExpanded: $expanded) {
        VStack(alignment: .leading, spacing: 6) {
          if let failure {
            Text(failure.rawValue).foregroundStyle(.secondary)
          } else if let sample, sample.pid == pid {
            LabeledContent(
              "CPU usage",
              value: cpu?.formatted(.percent.precision(.fractionLength(1))) ?? "Measuring…")
            LabeledContent("Memory in use") {
              Text(sample.footprint.formatted(.byteCount(style: .memory)))
            }
            Text("100% CPU equals one Mac core.").font(.caption).foregroundStyle(.secondary)
            if let stats { EngineCounters(stats: stats) }
            if let statsFailure { Text(statsFailure).foregroundStyle(.secondary) }
          } else {
            Text("Measuring…").foregroundStyle(.secondary)
          }
        }
        .monospacedDigit()
        .background(RuntimeWindowVisibility(visible: $windowVisible))
        .onScrollVisibilityChange(threshold: 0.01) { inView = $0 }
        .task(id: activePID) {
          guard let activePID else { return }
          await measure(activePID)
        }
        .task(id: activePID) {
          stats = nil
          statsFailure = nil
          guard let activePID else { return }
          while !Task.isCancelled, self.activePID == activePID {
            do {
              let next = try await session.engineStats()
              try Task.checkCancellation()
              stats = next
              statsFailure = nil
            } catch EngineError.replyTooLarge {
              guard !Task.isCancelled else { return }
              statsFailure = "The latest Android statistics were too large. Emulatte will try again."
            } catch EngineError.protocolViolation {
              guard !Task.isCancelled else { return }
              statsFailure = "Emulatte couldn’t read the latest Android statistics. It will try again."
            } catch {
              return
            }
            try? await Task.sleep(for: .seconds(1))
          }
        }
      }
    }
  }

  private func measure(_ pid: pid_t) async {
    var previous: EngineSample?
    while !Task.isCancelled, activePID == pid {
      do {
        let next = try EngineSample(pid: pid)
        // A PID can be reused while the window is hidden.
        if let sample, sample.pid == pid, sample.start != next.start {
          failure = .exited
          return
        }
        failure = nil
        cpu = previous.flatMap { next.cpuFraction(since: $0) }
        sample = next
        previous = next
      } catch {
        failure = error
        return
      }
      try? await Task.sleep(for: .seconds(1))
    }
  }
}

private struct EngineCounters: View {
  let stats: EngineStats

  var body: some View {
    Divider()
    Text("Since Android started").font(.headline)
    ForEach(stats.displays.keys.sorted(), id: \.self) { index in
      if let display = stats.displays[index] {
        LabeledContent("Display \(index)") {
          Text("\(display.published) frames shared, \(display.read) read from graphics hardware, \(display.skipped) skipped, \(display.unchanged) unchanged")
            .multilineTextAlignment(.trailing)
        }
      }
    }
    LabeledContent("Requests to save pending changes") {
      Text("\(stats.flushes) in \(stats.flushMicroseconds) µs, \(stats.syncs) partitions synced")
    }
    LabeledContent("Network activity now") { Text("\(stats.tcp) TCP, \(stats.udp) UDP") }
    DisclosureGroup("Times a virtual CPU returned control to the Mac") {
      ForEach(stats.exits.keys.sorted(), id: \.self) { index in
        if let exits = stats.exits[index] {
          Text("CPU \(index)").font(.headline)
          counts(exits)
        }
      }
    }
    if !stats.mmio.isEmpty {
      DisclosureGroup("Device access through memory") { counts(stats.mmio) }
    }
  }

  private func counts(_ values: [String: UInt64]) -> some View {
    ForEach(values.keys.sorted(), id: \.self) { key in
      LabeledContent(key, value: values[key, default: 0].formatted())
    }
  }
}

private struct EngineSample {
  enum Failure: String, Error {
    case exited = "Android has stopped."
    case unavailable = "Emulatte can’t measure Android’s CPU and memory use."
  }

  let pid: pid_t
  let start: UInt64
  let footprint: Int64
  private let cpuTime: UInt64
  private let timestamp: UInt64

  init(pid: pid_t) throws(Failure) {
    guard pid > 0 else { throw .unavailable }
    var usage = rusage_info_v0()
    let result = withUnsafeMutablePointer(to: &usage) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
      }
    }
    guard result == 0 else { throw errno == ESRCH ? .exited : .unavailable }
    guard usage.ri_proc_exit_abstime == 0 else { throw .exited }
    guard usage.ri_proc_start_abstime != 0 else { throw .unavailable }
    self.pid = pid
    start = usage.ri_proc_start_abstime
    footprint = Int64(usage.ri_phys_footprint)
    cpuTime = usage.ri_user_time + usage.ri_system_time
    timestamp = mach_absolute_time()
  }

  func cpuFraction(since previous: Self) -> Double? {
    // Both counters use Mach ticks. A core busy for the whole interval yields 1.
    guard timestamp > previous.timestamp, cpuTime >= previous.cpuTime else { return nil }
    return Double(cpuTime - previous.cpuTime) / Double(timestamp - previous.timestamp)
  }
}

// The library keeps its hosting controller alive when the window closes.
struct RuntimeWindowVisibility: NSViewRepresentable {
  @Binding var visible: Bool

  func makeNSView(context: Context) -> Observer {
    let view = Observer()
    view.report = { visible = $0 }
    return view
  }

  func updateNSView(_ view: Observer, context: Context) {}

  final class Observer: NSView {
    var report: ((Bool) -> Void)?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      let center = NotificationCenter.default
      let name = NSWindow.didChangeOcclusionStateNotification
      center.removeObserver(self, name: name, object: nil)
      if let window {
        center.addObserver(
          self, selector: #selector(visibilityChanged(_:)), name: name, object: window)
      }
      // Let SwiftUI finish attaching the background before updating its binding.
      Task { @MainActor [weak self] in self?.reportVisibility() }
    }

    @objc private func visibilityChanged(_ notification: Notification) {
      reportVisibility()
    }

    private func reportVisibility() {
      report?(window?.occlusionState.contains(.visible) == true)
    }
  }
}
