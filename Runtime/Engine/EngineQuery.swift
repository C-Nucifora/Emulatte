package enum EngineQuery: String {
  case features, stats

  package static func capabilities(_ body: String) throws(EngineError) -> Set<String> {
    var features = Set<String>()
    var count = 0
    for range in body.lazy.split(whereSeparator: \.isWhitespace) {
      let word = body[range.startIndex..<range.endIndex]
      guard count < 256, word.utf8.count <= 256 else { throw .replyTooLarge }
      count += 1
      features.insert(String(word))
    }
    return features
  }
}

extension EngineControl {
  /// Older engines reject the query. Transport failures still reach the caller.
  public func features() async throws -> Set<String> {
    do {
      let body = try await reply(to: EngineQuery.features.rawValue)
      return try EngineQuery.capabilities(body)
    } catch EngineError.rejected {
      return []
    }
  }

  public func stats() async throws -> EngineStats {
    try EngineStats(body: try await statsBody())
  }

  /// The counters as the engine sent them, to hand on to another process.
  package func statsBody() async throws -> String {
    try await reply(to: EngineQuery.stats.rawValue)
  }
}
