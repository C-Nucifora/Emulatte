import Darwin
import Foundation
import PlayerCore

@MainActor
final class BackgroundMemory {
  private let source = DispatchSource.makeMemoryPressureSource(
    eventMask: [.normal, .warning, .critical], queue: .main)
  private(set) var underPressure = false

  init() {
    source.setEventHandler { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        let event = self.source.data
        self.underPressure = event.contains(.warning) || event.contains(.critical)
      }
    }
    source.activate()
  }

  // Sample only when the menu opens. The configured guest RAM can be much
  // larger than the engine's current physical footprint.
  func footprint(_ session: RuntimeManager) -> String {
    guard let pid = session.enginePID else { return "Memory use unavailable" }
    var usage = rusage_info_v0()
    let result = withUnsafeMutablePointer(to: &usage) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
      }
    }
    guard result == 0, usage.ri_proc_exit_abstime == 0, session.enginePID == pid else {
      return "Memory use unavailable"
    }
    return RuntimeLabels.footprint(usage.ri_phys_footprint)
  }
}
