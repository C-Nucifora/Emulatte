#if canImport(Darwin)
  import Darwin
  import Synchronization
#endif

/// Decides whether the process that answers on an engine socket is the engine
/// that Emulatte started.
///
/// Any program of this Mac user can edit the session record and put sockets of
/// its own where the record points. It can also start a genuine engine itself, so
/// a signature alone proves too little. But only Emulatte has child processes of
/// Emulatte, and no program can make itself one.
public struct EnginePeerRule: Sendable {
  let ownID: Int32
  /// Nil if the process is gone.
  let parent: @Sendable (Int32) -> Int32?
  /// Whether this process is the copy of Emulatte that may manage Android.
  let isManager: @Sendable (Int32) -> Bool

  public init(
    ownID: Int32, parent: @escaping @Sendable (Int32) -> Int32?,
    isManager: @escaping @Sendable (Int32) -> Bool
  ) {
    self.ownID = ownID
    self.parent = parent
    self.isManager = isManager
  }

  /// `isAttached` is true for an engine that somebody else started on purpose.
  /// Only development builds can use one.
  public func accepts(_ peer: Int32, isAttached: Bool = false) -> Bool {
    guard let starter = parent(peer) else { return false }
    if starter == ownID || isAttached { return true }
    // When a process ends, its children go to process 1. Asking again shows that
    // `starter` was still the same process while it was checked.
    return starter > 1 && isManager(starter) && parent(peer) == starter
  }
}

#if canImport(Darwin)
  /// The check on every connection to an engine socket in this process.
  public enum EnginePeer {
    public typealias Check = @Sendable (audit_token_t) -> Bool

    private static let check = Mutex<Check?>(nil)

    /// Call this once, before the first connection. Without it everyone is
    /// accepted, for tests and for tools that are told which socket to use.
    public static func require(_ check: @escaping Check) { self.check.withLock { $0 = check } }

    /// Whether to keep this connection. Ask before sending anything.
    public static func accepts(_ descriptor: Int32) -> Bool {
      guard let check = check.withLock({ $0 }) else { return true }
      return accepts(descriptor, check: check)
    }

    static func accepts(_ descriptor: Int32, check: Check) -> Bool {
      token(of: descriptor).map(check) ?? false
    }

    static func token(of descriptor: Int32) -> audit_token_t? {
      var token = audit_token_t()
      var length = socklen_t(MemoryLayout<audit_token_t>.size)
      guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
        length == MemoryLayout<audit_token_t>.size
      else { return nil }
      return token
    }

    /// The process that started `process`, or nil if either is gone.
    public static func parent(of process: Int32) -> Int32? {
      info(process).map { Int32(bitPattern: $0.pbi_ppid) }
    }

    /// In microseconds. With the process ID this names one process for good.
    /// An exited child can still have a process table entry until it is reaped.
    public static func startTime(of process: Int32) -> UInt64? {
      guard let info = info(process), info.pbi_status != SZOMB else { return nil }
      return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    private static func info(_ process: Int32) -> proc_bsdinfo? {
      var info = proc_bsdinfo()
      let size = Int32(MemoryLayout<proc_bsdinfo>.size)
      return proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }
  }

  extension audit_token_t {
    /// What `audit_token_to_pid` returns.
    public var process: Int32 { Int32(bitPattern: val.5) }

    /// The PID version changes when a process exits and its number is reused.
    package func matches(_ original: audit_token_t, process expected: Int32) -> Bool {
      process == expected && process == original.process && val.7 == original.val.7
    }
  }
#endif
