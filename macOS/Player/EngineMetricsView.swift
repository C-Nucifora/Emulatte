import AppKit
import Darwin
import SwiftUI

struct EngineMetricsView: View {
  let pid: pid_t
  @State private var expanded = false
  @State private var windowVisible = false
  @State private var inView = true
  @State private var sample: EngineSample?
  @State private var cpu: Double?
  @State private var failure: EngineSample.Failure?

  private var activePID: pid_t? { expanded && inView && windowVisible ? pid : nil }

  var body: some View {
    Section {
      DisclosureGroup("Engine usage on this Mac", isExpanded: $expanded) {
        VStack(alignment: .leading, spacing: 6) {
          if let failure {
            Text(failure.rawValue).foregroundStyle(.secondary)
          } else if let sample, sample.pid == pid {
            LabeledContent(
              "CPU usage",
              value: cpu?.formatted(.percent.precision(.fractionLength(1))) ?? "Measuring…")
            LabeledContent("Physical memory footprint") {
              Text("\(sample.footprintMiB, format: .number.precision(.fractionLength(1))) MiB")
            }
            Text("100% CPU equals one Mac core.").font(.caption).foregroundStyle(.secondary)
          } else {
            Text("Measuring…").foregroundStyle(.secondary)
          }
        }
        .monospacedDigit()
        .background(MetricsWindowVisibility(visible: $windowVisible))
        .onScrollVisibilityChange(threshold: 0.01) { inView = $0 }
        .task(id: activePID) {
          guard let activePID else { return }
          await measure(activePID)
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

private struct EngineSample {
  enum Failure: String, Error {
    case exited = "The engine has stopped."
    case unavailable = "Engine usage is unavailable."
  }

  let pid: pid_t
  let start: UInt64
  let footprintMiB: Double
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
    footprintMiB = Double(usage.ri_phys_footprint) / 1_048_576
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
private struct MetricsWindowVisibility: NSViewRepresentable {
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
