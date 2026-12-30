import Foundation

/// The document that macOS's text input system edits when the real one is in Android.
///
/// It holds only what the Mac typed since it last lost track of the Android caret, then the
/// text its input method is composing. The caret is always at the end. Nothing is read from
/// the Android editor, so text that was there before is not part of it.
///
/// Each change returns the edits to make in Android. Ranges and counts are UTF-16 units, which
/// is what both `NSRange` and Android's `InputConnection` count in.
struct TextComposer {
  enum Edit: Equatable {
    /// Replaces the composing text if there is some, and otherwise `replacing` units before
    /// the caret.
    case commit(String, replacing: Int)
    case compose(String, selection: Range<Int>, replacing: Int)
    case finish(suffix: Bool)
    case delete(Int)
  }

  /// Typing kept beyond this is dropped from the front. Nothing reaches back this far.
  /// Only the Mac's memory of it is cut. Android gets every edit whole.
  static let limit = 4_096

  /// What the Mac typed before the caret, oldest first.
  private var typed: [UInt16] = []
  /// How `typed` divides into the operations that put it there. The number is 0 until the
  /// edits have been sent.
  private var runs: [(count: Int, sequence: UInt64)] = []
  private var marked: [UInt16]?
  /// The part of the composing text that the input method has selected.
  private var selection = 0..<0
  /// Typing that stood after a composition begun in the middle of it. Android does not have
  /// it while the composition lasts. It goes back when the composition ends.
  private var tail: [UInt16] = []

  var hasMarkedText: Bool { marked != nil }

  var markedRange: NSRange {
    guard let marked else { return NSRange(location: NSNotFound, length: 0) }
    return NSRange(location: typed.count, length: marked.count)
  }

  var selectedRange: NSRange {
    guard marked != nil else { return NSRange(location: typed.count, length: 0) }
    return NSRange(location: typed.count + selection.lowerBound, length: selection.count)
  }

  /// The text in `range` and the range it really covers, or nil if the range lies outside.
  func substring(in range: NSRange) -> (text: String, range: NSRange)? {
    let document = typed + (marked ?? []) + tail
    guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
      range.location <= document.count
    else { return nil }
    let found = Self.whole(
      range.location..<min(range.location + min(range.length, document.count), document.count),
      in: document)
    return (
      String(decoding: document[found], as: UTF16.self),
      NSRange(location: found.lowerBound, length: found.count)
    )
  }

  /// The input method, the emoji picker or dictation produced final text.
  ///
  /// A range of `NSNotFound` means the usual place: over the composing text, or at the caret.
  /// A range inside the typing replaces that part. Press and hold does this to swap a letter
  /// for its accented form, and dictation to correct earlier words.
  mutating func insert(_ text: String, replacing range: NSRange) -> [Edit] {
    var edits: [Edit] = []
    if marked != nil {
      guard range.location != NSNotFound, range != markedRange else {
        let end = tail
        marked = nil
        tail = []
        append(Array(text.utf16) + end)
        return [.commit(text + String(decoding: end, as: UTF16.self), replacing: 0)]
      }
      edits = unmark()
    }
    let replaced = typedRange(range)
    let removed = typed.count - replaced.lowerBound
    // Android deletes backwards from the caret, so what follows the range is typed again.
    let new = Array(text.utf16) + typed[replaced.upperBound...]
    removeLast(removed)
    append(new)
    if !new.isEmpty {
      edits.append(.commit(String(decoding: new, as: UTF16.self), replacing: removed))
    } else if removed > 0 {
      edits.append(.delete(removed))
    }
    return edits
  }

  /// The input method changed the text it is composing. `chosen` is the part it has selected,
  /// within `text`. An empty text ends the composition and leaves nothing behind.
  mutating func mark(_ text: String, selection chosen: NSRange, replacing range: NSRange)
    -> [Edit]
  {
    let units = Array(text.utf16)
    guard !units.isEmpty else {
      guard marked != nil else { return insert("", replacing: range) }
      let end = tail
      marked = nil
      tail = []
      append(end)
      return [.commit(String(decoding: end, as: UTF16.self), replacing: 0)]
    }
    let lower =
      chosen.location == NSNotFound ? units.count : min(max(chosen.location, 0), units.count)
    let within = Self.whole(
      lower..<min(lower + min(max(chosen.length, 0), units.count), units.count), in: units)
    if marked != nil, range.location == NSNotFound || range == markedRange {
      marked = units
      selection = within
      return [.compose(text, selection: within, replacing: 0)]
    }
    // A composition somewhere else. Input methods reopen text they have just committed.
    var edits = unmark()
    let replaced = typedRange(range)
    let removed = typed.count - replaced.lowerBound
    tail = Array(typed[replaced.upperBound...])
    removeLast(removed)
    marked = units
    selection = within
    edits.append(.compose(text, selection: within, replacing: removed))
    return edits
  }

  /// Keeps the composing text as ordinary text.
  mutating func unmark() -> [Edit] {
    settle(inAndroid: true)
  }

  /// The Android editor started over and kept the composing text as ordinary text itself.
  mutating func abandonMarkedText() -> [Edit] {
    settle(inAndroid: false)
  }

  /// Call after sending edits. `sequence` is the number of the last operation sent.
  mutating func sent(through sequence: UInt64) {
    for index in runs.indices where runs[index].sequence == 0 { runs[index].sequence = sequence }
  }

  /// Android says that what operations up to `sequence` typed may no longer sit before the
  /// caret. Later typing went in at the new caret and still counts.
  mutating func displaced(through sequence: UInt64) {
    var lost = 0
    var count = 0
    for run in runs {
      guard run.sequence != 0, run.sequence <= sequence else { break }
      lost += run.count
      count += 1
    }
    typed.removeFirst(lost)
    runs.removeFirst(count)
  }

  /// The caret may have moved, so the typing so far no longer sits before it.
  mutating func forget() {
    typed = []
    runs = []
  }

  private mutating func settle(inAndroid: Bool) -> [Edit] {
    guard let marked else { return [] }
    var edits: [Edit] = []
    var caret = selection.isEmpty ? selection.lowerBound : marked.count
    if !tail.isEmpty, caret < marked.count {
      // The rest of the typing has to go back after the whole text.
      caret = marked.count
      if inAndroid {
        let text = String(decoding: marked, as: UTF16.self)
        edits.append(.compose(text, selection: caret..<caret, replacing: 0))
      }
    }
    // An earlier compose can still arrive after the editor started over.
    edits.append(.finish(suffix: !tail.isEmpty))
    // With the caret inside the text, only the part before it sits before the caret.
    append(Array(marked[..<caret]))
    if !tail.isEmpty {
      edits.append(.commit(String(decoding: tail, as: UTF16.self), replacing: 0))
      append(tail)
    }
    self.marked = nil
    tail = []
    return edits
  }

  /// The part of the typing that `range` covers. A range that starts at or after the caret
  /// covers none of it.
  private func typedRange(_ range: NSRange) -> Range<Int> {
    guard range.location != NSNotFound else { return typed.count..<typed.count }
    let lower = min(max(range.location, 0), typed.count)
    let length = min(max(range.length, 0), typed.count)
    return Self.whole(lower..<min(lower + length, typed.count), in: typed)
  }

  /// Widens a range that would split a surrogate pair.
  private static func whole(_ range: Range<Int>, in units: [UInt16]) -> Range<Int> {
    func splitsPair(_ index: Int) -> Bool {
      index > 0 && index < units.count && UTF16.isLeadSurrogate(units[index - 1])
        && UTF16.isTrailSurrogate(units[index])
    }
    let lower = splitsPair(range.lowerBound) ? range.lowerBound - 1 : range.lowerBound
    let upper = splitsPair(range.upperBound) ? range.upperBound + 1 : range.upperBound
    return lower..<upper
  }

  private mutating func append(_ units: [UInt16]) {
    guard !units.isEmpty else { return }
    typed += units
    if let last = runs.indices.last, runs[last].sequence == 0 {
      runs[last].count += units.count
    } else {
      runs.append((units.count, 0))
    }
    while typed.count > Self.limit, runs.count > 1 {
      typed.removeFirst(runs.removeFirst().count)
    }
    trimLastRun()
  }

  /// One operation can be longer than the limit. Cut it between two characters.
  private mutating func trimLastRun() {
    let excess = typed.count - Self.limit
    guard excess > 0 else { return }
    var cut = 0
    for character in String(decoding: typed, as: UTF16.self) {
      cut += character.utf16.count
      if cut >= excess { break }
    }
    typed.removeFirst(cut)
    runs[0].count -= cut
    if runs[0].count == 0 { runs.removeFirst() }
  }

  private mutating func removeLast(_ count: Int) {
    typed.removeLast(count)
    var remaining = count
    while remaining > 0, let last = runs.indices.last {
      if runs[last].count > remaining {
        runs[last].count -= remaining
        return
      }
      remaining -= runs.removeLast().count
    }
  }
}
