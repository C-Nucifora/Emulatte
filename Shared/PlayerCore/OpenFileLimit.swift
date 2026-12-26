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

  /// The most that this Mac's kernel lets one process open, `kern.maxfilesperproc`. macOS holds a
  /// process to it even where `getrlimit` reports a higher soft limit.
  static var kernelCeiling: rlim_t {
    #if canImport(Darwin)
      var count: Int32 = 0
      var size = MemoryLayout<Int32>.size
      if sysctlbyname("kern.maxfilesperproc", &count, &size, nil, 0) == 0, count > 0 {
        return rlim_t(count)
      }
    #endif
    return ceiling
  }

  /// How many files a shared folder may hold open. It takes half of what the process can use.
  static func shareAllowance(soft: rlim_t, kernel: rlim_t = kernelCeiling) -> Int {
    Int(min(soft, ceiling, kernel)) / 2
  }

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

  static func raise(
    get: (inout rlimit) -> Int32, set: (inout rlimit) -> Int32, kernel: rlim_t = kernelCeiling
  ) {
    var limit = rlimit()
    guard get(&limit) == 0 else { return }
    let wanted = min(ceiling, limit.rlim_max, kernel)
    guard wanted > limit.rlim_cur else { return }
    limit.rlim_cur = wanted
    _ = set(&limit)
  }
}
