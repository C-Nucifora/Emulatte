/// A delayed failure can belong to an alert that Android already replaced or removed.
package enum NotificationFailure {
  case ignore, turnOff, retryLatest, withdraw

  package static func action<Content: Equatable>(
    attempted: Content, latest: Content?, denied: Bool, sameRun: Bool
  ) -> Self {
    guard sameRun else { return .ignore }
    // Permission applies to the whole watch, even if this alert has gone away.
    if denied { return .turnOff }
    guard let latest else { return .ignore }
    return latest == attempted ? .withdraw : .retryLatest
  }
}
