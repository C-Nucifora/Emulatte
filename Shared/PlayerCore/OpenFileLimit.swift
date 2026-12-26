#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// macOS starts an app from Finder with a soft limit of 256 open files. A shared folder, every
/// Android window and the engine's connections draw on it.
public enum OpenFileLimit {
  /// The most that macOS takes as a soft limit, `OPEN_MAX`.
  static let ceiling: rlim_t = 10_240

  /// Raises this process's soft limit towards its hard limit and never lowers it. Programs that
  /// it starts afterwards, the engine among them, inherit the result. If macOS refuses, the old
  /// limit stays.
  public static func raise() {
    #if canImport(Darwin)
      let resource = RLIMIT_NOFILE
    #else
      let resource = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
    #endif
    raise(get: { getrlimit(resource, &$0) }, set: { setrlimit(resource, &$0) })
  }

  static func raise(get: (inout rlimit) -> Int32, set: (inout rlimit) -> Int32) {
    var limit = rlimit()
    guard get(&limit) == 0 else { return }
    let wanted = min(ceiling, limit.rlim_max)
    guard wanted > limit.rlim_cur else { return }
    limit.rlim_cur = wanted
    _ = set(&limit)
  }
}
