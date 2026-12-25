import Foundation

enum AlertText {
  /// Removes characters that can reorder or hide text, then cuts it to `limit` UTF-16 units
  /// without splitting a character. Line breaks become spaces unless `lines` is set.
  static func clean(_ text: String, limit: Int, lines: Bool = false) -> String {
    var scalars = String.UnicodeScalarView()
    var previous: Unicode.Scalar?
    for scalar in text.unicodeScalars {
      defer { previous = scalar }
      switch scalar.properties.generalCategory {
      case .lineSeparator, .paragraphSeparator: scalars.append(lines ? "\n" : " ")
      case .control where scalar == "\n" && previous == "\r": continue
      case .control where scalar == "\n" || scalar == "\r": scalars.append(lines ? "\n" : " ")
      case .control where scalar == "\t": scalars.append(" ")
      // The two joiners are part of ordinary spelling and emoji.
      case .format where scalar == "\u{200C}" || scalar == "\u{200D}": scalars.append(scalar)
      // Apple's logo is a private-use character.
      case .control, .format, .privateUse, .surrogate: continue
      default: scalars.append(scalar)
      }
    }
    var result = ""
    var length = 0
    for character in String(scalars).trimmingCharacters(in: .whitespacesAndNewlines) {
      length += character.utf16.count
      if length > limit { break }
      result.append(character)
    }
    return result
  }
}

/// How the Mac shows an error that Android worded.
///
/// A compromised Android can write anything here, such as a request for the
/// Mac's password. So its words are always quoted, short and named as Android's.
public enum AndroidMessage {
  /// UTF-16 units. The guest's own messages are under 150.
  static let limit = 300
  static let unexplained = "Android declined the request."

  public static func quoted(_ reason: String) -> String {
    // A reply can be 16 MiB, so never go through all of it.
    let prefix = reason.unicodeScalars.prefix(8 * limit)
    let start = String(prefix)
    // A quotation mark inside could seem to end what Android said.
    let marks: Set<Unicode.Scalar> = ["\"", "“", "”", "„", "‟", "«", "»"]
    var text = AlertText.clean(start, limit: limit)
    if prefix.endIndex != reason.endIndex || text != AlertText.clean(start, limit: .max) {
      text += "…"
    }
    text = String(String.UnicodeScalarView(text.unicodeScalars.map { marks.contains($0) ? "'" : $0 }))
    return text.isEmpty || text == unexplained ? unexplained : "Android said: \u{201C}\(text)\u{201D}"
  }
}
