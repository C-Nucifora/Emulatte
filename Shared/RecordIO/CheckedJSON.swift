import Foundation

/// The only way to obtain a document for Foundation to decode. Keep the bytes
/// private so a second decode (a version header, for example) uses the same scan.
package struct CheckedJSON: Sendable {
  private let data: Data
  package let scan: JSONScan

  package init(
    _ data: Data, bytes: Int, values: Int? = nil, arrays: [String: Int] = [:],
    wordBytes: [String: Int] = [:], maxArray: Int = .max, maxKeys: Int = .max,
    maxAssociations: Int = .max, acceptsUTF8BOM: Bool = false
  ) throws {
    guard data.count <= bytes else { throw JSONScan.Failure.tooLarge }
    // Count the mark against the original byte budget. Scan exactly what we decode.
    let data = acceptsUTF8BOM && data.starts(with: [0xef, 0xbb, 0xbf]) ? data.dropFirst(3) : data
    // Even a list of single digits needs separators. Preserve the full byte
    // allowance for formats without a smaller schema-specific value budget.
    scan = try JSONScan.read(
      data, arrays: arrays, wordBytes: wordBytes, maxValues: values ?? bytes / 2 + 1,
      maxArray: maxArray, maxKeys: maxKeys, maxAssociations: maxAssociations)
    self.data = data
  }

  package func decode<T: Decodable>(
    _ type: T.Type, dates: JSONDecoder.DateDecodingStrategy = .deferredToDate
  ) throws -> T {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = dates
    return try decoder.decode(type, from: data)
  }

  /// Keep NSNumber types and unknown keys for strict manifest checks and
  /// preference edits that must preserve fields from newer versions.
  package func object() throws -> [String: Any] {
    guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw JSONScan.Failure.malformed }
    return result
  }
}
