package enum EngineQuery: String {
  case features, stats

  package static func capabilities(_ body: String) -> Set<String> {
    Set(body.split(whereSeparator: \.isWhitespace).map(String.init))
  }
}

extension EngineControl {
  /// Older engines reject the query. Transport failures still reach the caller.
  public func features() async throws -> Set<String> {
    do {
      let body = try await reply(to: EngineQuery.features.rawValue)
      return EngineQuery.capabilities(body)
    } catch EngineError.rejected {
      return []
    }
  }

  public func stats() async throws -> EngineStats {
    let body = try await reply(to: EngineQuery.stats.rawValue)
    return try EngineStats(body: body)
  }
}
