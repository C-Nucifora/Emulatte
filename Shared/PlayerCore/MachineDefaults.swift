/// The processors and memory Android gets on this Mac until a person sets them.
struct MachineDefaults: Equatable, Sendable {
  /// What every Mac got before. Nothing follows the Mac below these.
  static let oldCPUs = 4
  static let oldMemoryMiB = 4096
  /// Past this Android has little use for more, and it keeps what it has touched.
  static let mostMemoryMiB = 16 * 1024
  /// The most Android can have with the Mac's graphics hardware.
  static let graphicsMemoryMiB = 30 * 1024

  let cpus: Int
  let memoryMiB: Int

  /// One virtual CPU for each performance core, and a quarter of the memory in whole GiB. Never
  /// more CPUs than the hypervisor allows, also where that is fewer than the old number.
  init(performanceCores: Int, maximumCPUs: Int?, memoryBytes: UInt64) {
    let wanted = max(Self.oldCPUs, performanceCores)
    cpus = maximumCPUs.map { max(1, min(wanted, $0)) } ?? Self.oldCPUs
    let quarterGiB = Int((memoryBytes / 4) >> 30)
    memoryMiB = max(
      Self.oldMemoryMiB, min(quarterGiB * 1024, Self.mostMemoryMiB, Self.graphicsMemoryMiB))
  }

  /// A saved number without a mark is a person's choice, unless it is the old default: nobody
  /// is known to have chosen that one.
  static func saved(_ value: Int, chosen: Bool?, old: Int, mac: Int) -> (value: Int, chosen: Bool) {
    let chosen = chosen ?? (value != old)
    return (chosen ? value : mac, chosen)
  }
}

/// What one change to the text of a number's field did.
package enum NumberEntry: Equatable, Sendable {
  case accepted, emptied, invalid

  /// Puts a typed number into `value`. Emptying a field that can follow this Mac, one that has a
  /// `mac` number, puts that number there.
  package static func apply(_ text: String, mac: Int?, to value: inout Int) -> Self {
    if text.isEmpty, let mac {
      value = mac
      return .emptied
    }
    guard let number = Int(text), number > 0 else { return .invalid }
    value = number
    return .accepted
  }

  /// A field can write its own text back, which is not a person setting the number. Nil then, and
  /// nothing changes, so a choice that equals this Mac's number stays a choice.
  package static func enter(
    _ text: String, shown: String, mac: Int?, to value: inout Int
  ) -> Self? {
    text == shown ? nil : apply(text, mac: mac, to: &value)
  }

  /// What the field shows. One that was emptied stays empty only while its number is still this
  /// Mac's. A number that changed somewhere else is never hidden behind the placeholder.
  package static func text(
    emptied: Bool, unfinished: String?, value: Int, mac: Int?, format: (Int) -> String
  ) -> String {
    // Text that is not a number yet is what the person sees, whatever else is true.
    if let unfinished { return unfinished }
    if emptied, value == mac { return "" }
    return format(value)
  }
}
