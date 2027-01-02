import APKInspector
import CoreServices
import Darwin
import Foundation
import UniformTypeIdentifiers

/// Remember the item we verified during the save, even if its name is temporarily inaccessible.
public struct FolderRecoveryLocation: Identifiable, Equatable, Sendable {
  public let id = UUID()
  public let date = Date()
  public let url: URL
  private let identity: FolderAccess.Identity

  init(_ url: URL, identity: FolderAccess.Identity) {
    self.url = url
    self.identity = identity
  }

  public var isCurrent: Bool {
    FolderAccess.recoveryIdentity(at: url) == identity
  }
}

/// Owned by one session's serial request worker. Only entries and opaque handles cross the socket.
final class FolderAccess {
  struct Entry: Codable {
    let id: String
    let name: String
    let directory: Bool
    let size: Int64
    let modified: Int64
    let writable: Bool
  }

  struct Identity: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t
    let generation: UInt32
    let created: Int
    let nanos: Int

    init(_ info: Darwin.stat) {
      device = info.st_dev
      inode = info.st_ino
      generation = info.st_gen
      created = info.st_birthtimespec.tv_sec
      nanos = info.st_birthtimespec.tv_nsec
    }
  }

  /// A temporary name may point at a different item by the time Finder is opened.
  static func recoveryIdentity(at url: URL) -> Identity? {
    let flags = O_EVTONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | O_NOCTTY
    guard let fd = try? io({ Int(Darwin.open(url.path, flags)) }),
      let file = try? file(Int32(fd)), let info = try? status(file),
      info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFDIR
    else { return nil }
    return Identity(info)
  }

  private struct Node: Hashable, Sendable {
    let parent: String?
    let url: URL
    let identity: Identity
    let directory: Bool

    func entry(_ id: String, _ info: Darwin.stat) throws -> Entry {
      guard identity == Identity(info) else { throw POSIXError(.ESTALE) }
      guard info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
        info.st_flags & UInt32(UF_HIDDEN) == 0,
        directory || (info.st_nlink == 1 && info.st_mode & 0o111 == 0 && info.st_size >= 0)
      else { throw POSIXError(.EACCES) }
      let name = url.lastPathComponent
      try FolderAccess.checkName(name, directory: directory)
      let keys: Set<URLResourceKey> = [
        .fileIdentifierKey, .isAliasFileKey, .isHiddenKey, .isPackageKey, .isVolumeKey,
        .isMountTriggerKey, .isReadableKey, .isExecutableKey, .isWritableKey,
      ]
      // A URL can cache these flags across changes made in Finder.
      var current = url
      current.removeAllCachedResourceValues()
      guard let values = try? current.resourceValues(forKeys: keys),
        values.fileIdentifier == identity.inode, values.isHidden == false,
        values.isAliasFile == false,
        values.isPackage == false, values.isVolume == false, values.isMountTrigger == false,
        values.isReadable == true, values.isExecutable == directory
      else { throw POSIXError(.EACCES) }
      let modified =
        Int64(info.st_mtimespec.tv_sec) * 1000 + Int64(info.st_mtimespec.tv_nsec / 1_000_000)
      return Entry(
        id: id, name: name, directory: directory, size: directory ? 0 : info.st_size,
        modified: modified, writable: values.isWritable == true)
    }
  }

  private struct Handle {
    enum State { case pendingTruncate, ready, quarantined }

    let id: String
    var file: FileHandle
    let flags: Int32
    var state: State
    /// A write or a sync failed, so the contents may be incomplete. That is final for this handle.
    var failed = false

    var writes: Bool { flags & O_ACCMODE != O_RDONLY }
  }

  /// Hold the old contents until the reply has been sent and, if requested,
  /// acknowledged. An editor on the Mac can still write to the old file.
  struct Replacement {
    enum Reply { case delivered, lost }

    struct Previous {
      let location: FolderRecoveryLocation?
      let edited: Bool
    }

    let file: URL
    let finish: (Reply) -> Previous?
  }

  /// The old file is still in place. Retrying with a plain rename could lose a Mac save.
  struct SwapUnavailable: Error {
    let file: URL
  }

  /// A swap succeeded, but neither version was safe to discard.
  struct SaveConflict: Error {
    let file: URL
    let folder: FolderRecoveryLocation?
  }

  /// The temporary name can outlive its directory or be reused by another file.
  private struct TemporaryFile {
    let url: URL
    private let folder: URL
    private let identity: Identity

    init(for destination: URL) throws {
      let created = try FileManager.default.url(
        for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination,
        create: true)
      // Resolve links such as /var and record the directory behind the open handle.
      let handle = try FolderAccess.file(Darwin.open(created.path, O_DIRECTORY | O_CLOEXEC))
      folder = URL(fileURLWithPath: try FolderAccess.path(handle), isDirectory: true)
      identity = try Identity(FolderAccess.status(handle))
      url = folder.appending(path: destination.lastPathComponent, directoryHint: .notDirectory)
    }

    var verifiedFolder: URL? {
      guard let info = try? FolderAccess.status(at: AT_FDCWD, name: folder.path),
        info.st_mode & S_IFMT == S_IFDIR, Identity(info) == identity
      else { return nil }
      return folder
    }

    var recoveryFolder: FolderRecoveryLocation? {
      verifiedFolder.map { FolderRecoveryLocation($0, identity: identity) }
    }

    func removeEmptyFolder() {
      if let verifiedFolder { rmdir(verifiedFolder.path) }
    }
  }

  /// A swap changes ctime. Watch the open file for writes
  /// across that step, even if the writer restores its size and date.
  private struct WriteWatch {
    private let queue: FileHandle

    init?(_ file: FileHandle) {
      guard let queue = try? FolderAccess.file(kqueue()),
        fcntl(queue.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0
      else { return nil }
      var change = kevent64_s()
      change.ident = UInt64(file.fileDescriptor)
      change.filter = Int16(EVFILT_VNODE)
      change.flags = UInt16(EV_ADD | EV_ONESHOT)
      change.fflags = UInt32(NOTE_WRITE | NOTE_EXTEND)
      guard kevent64(queue.fileDescriptor, &change, 1, nil, 0, 0, nil) == 0 else { return nil }
      self.queue = queue
    }

    var unchanged: Bool {
      var event = kevent64_s()
      let flags = UInt32(KEVENT_FLAG_IMMEDIATE)
      return kevent64(queue.fileDescriptor, nil, 0, &event, 1, flags, nil) == 0
    }
  }

  /// The new contents of a file that Android is replacing. Until they are complete,
  /// only Android sees them, through every handle and entry of that file. Only the
  /// owner can write them. Another writer would lose its edits if the owner gave up.
  private final class Draft {
    /// The handle that emptied the file. Its close says the contents are complete.
    let owner: String
    private let original: Darwin.stat
    let file: FileHandle
    let temporary: TemporaryFile
    var url: URL { temporary.url }
    var canDiscard = true

    init(owner: String, original: Darwin.stat, file: FileHandle, temporary: TemporaryFile) {
      self.owner = owner
      self.original = original
      self.file = file
      self.temporary = temporary
    }

    /// An editor can change the contents without replacing the file.
    func matches(_ info: Darwin.stat) -> Bool {
      Self.matches(info, original)
    }

    static func matches(_ info: Darwin.stat, _ before: Darwin.stat) -> Bool {
      Identity(info) == Identity(before) && info.st_size == before.st_size
        && info.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec
        && info.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
    }

    /// A copy can keep the size and modification date.
    func canReplace(_ info: Darwin.stat) -> Bool {
      Self.unchanged(info, since: original)
    }

    private static func unchanged(_ info: Darwin.stat, since before: Darwin.stat) -> Bool {
      matches(info, before) && info.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec
        && info.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec
    }

    /// Watch the open file until Android answers. Another rename can
    /// take away the only name we had for it.
    func finish(
      _ reply: Replacement.Reply, replaced: FileHandle, atPublication: Darwin.stat,
      writes: WriteWatch?, destination: URL
    ) -> Replacement.Previous? {
      var written = writes?.unchanged != true
      // Compare ctime only across the wait for Android's reply.
      func hasEdits(_ info: Darwin.stat) -> Bool {
        written || !matches(info) || !Self.unchanged(info, since: atPublication)
      }

      func recoverFromHandle() -> Replacement.Previous? {
        guard let source = try? FolderAccess.status(replaced),
          Identity(source) == Identity(original)
        else { return written ? .init(location: nil, edited: true) : nil }
        // Simply losing the temporary name also changes ctime.
        let edited = written || !matches(source)
        guard reply == .lost || edited else { return nil }
        let copy = copyOriginal(replaced, source: source, destination: destination)
        return .init(location: copy, edited: edited)
      }

      func previous(_ info: Darwin.stat) -> Replacement.Previous {
        .init(
          location: FolderRecoveryLocation(url, identity: Identity(info)), edited: hasEdits(info))
      }

      // From here on, cleanup must never retry deleting the old file on its own.
      canDiscard = false
      guard temporary.verifiedFolder != nil else { return recoverFromHandle() }
      guard let found = try? FolderAccess.status(at: AT_FDCWD, name: url.path) else {
        // The directory can become inaccessible. Use the descriptor to report
        // the old file's location, never to authorise deleting it by name.
        guard let info = try? FolderAccess.status(replaced), info.st_nlink == 1,
          Identity(info) == Identity(original), (try? FolderAccess.path(replaced)) == url.path
        else { return recoverFromHandle() }
        return previous(info)
      }
      guard Identity(found) == Identity(original) else { return recoverFromHandle() }
      if reply == .delivered, !hasEdits(found) {
        if unlink(url.path) == 0 {
          // A Mac app could write between our last check and the unlink.
          guard writes?.unchanged == true else {
            written = true
            return recoverFromHandle()
          }
          return nil
        }
        guard let remaining = try? FolderAccess.status(at: AT_FDCWD, name: url.path),
          Identity(remaining) == Identity(original)
        else { return recoverFromHandle() }
        return previous(remaining)
      }
      return previous(found)
    }

    private func copyOriginal(
      _ replaced: FileHandle, source: Darwin.stat, destination: URL
    ) -> FolderRecoveryLocation? {
      func create(_ target: URL) -> Int32 {
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | O_NOCTTY
        return Darwin.open(target.path, flags, 0o600)
      }
      var target = temporary
      var fd: Int32 = -1
      if temporary.verifiedFolder != nil {
        fd = create(url)
        if fd < 0 && errno != EEXIST { return nil }
      }
      if fd < 0 {
        // The name or its parent changed. Leave it alone even on failure.
        guard let fresh = try? TemporaryFile(for: destination) else { return nil }
        target = fresh
        fd = create(target.url)
      }
      var complete = false
      defer {
        if !complete { target.removeEmptyFolder() }
      }
      guard fd >= 0 else { return nil }
      defer { Darwin.close(fd) }
      let copied =
        fcopyfile(replaced.fileDescriptor, fd, nil, copyfile_flags_t(COPYFILE_ALL)) == 0
        && fsync(fd) == 0
      guard let copy = try? FolderAccess.status(fd),
        target.verifiedFolder != nil,
        let found = try? FolderAccess.status(at: AT_FDCWD, name: target.url.path),
        Identity(copy) == Identity(found)
      else { return nil }
      guard copied, copy.st_size == source.st_size,
        let after = try? FolderAccess.status(replaced), Self.unchanged(after, since: source)
      else {
        unlink(target.url.path)
        return nil
      }
      complete = true
      return FolderRecoveryLocation(target.url, identity: Identity(copy))
    }

    /// Also takes away the old contents, which are here after a publication.
    deinit {
      if canDiscard, temporary.verifiedFolder != nil,
        let info = try? FolderAccess.status(at: AT_FDCWD, name: url.path),
        matches(info) || (try? FolderAccess.status(file)).map(Identity.init) == Identity(info)
      {
        unlink(url.path)
      }
      temporary.removeEmptyFolder()
    }
  }

  private static let flags = O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW | O_NOCTTY
  private let anchor: FileHandle
  private let base: Node
  private var nodes: [String: Node] = [:]
  private var ids: [Node: String] = [:]
  private var handles: [String: Handle] = [:]
  private var drafts: [String: Draft] = [:]
  private let maximumHandles: Int
  private let maximumNodes: Int
  private let supportsSwap: Bool?
  private let swap: (String, Int32, String) -> Bool
  let root: Entry

  static func swapFiles(_ source: String, _ folder: Int32, _ name: String) -> Bool {
    renameatx_np(AT_FDCWD, source, folder, name, UInt32(RENAME_SWAP)) == 0
  }

  init(
    folder: URL, maximumHandles: Int = GuestLimits.folderHandles,
    maximumNodes: Int = GuestLimits.folderNodes, supportsSwap: Bool? = nil,
    swap: @escaping (String, Int32, String) -> Bool = FolderAccess.swapFiles
  ) throws {
    self.swap = swap
    self.maximumHandles = maximumHandles
    self.maximumNodes = maximumNodes
    guard folder.isFileURL, !folder.path.utf8.contains(0) else { throw POSIXError(.EINVAL) }
    anchor = try Self.file(Darwin.open(folder.path, O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY))
    let url = URL(fileURLWithPath: try Self.path(anchor), isDirectory: true)
    // All shared files stay on this volume. If it doesn't report the capability,
    // the swap itself still has to succeed before we acknowledge a replacement.
    let volume = try? url.resourceValues(forKeys: [.volumeSupportsSwapRenamingKey])
    self.supportsSwap = supportsSwap ?? volume?.volumeSupportsSwapRenaming
    let info = try Self.status(anchor)
    base = Node(parent: nil, url: url, identity: Identity(info), directory: true)
    root = try base.entry(UUID().uuidString, info)
    nodes[root.id] = base
  }

  /// The socket can stay connected while Finder moves the folder or one of its parents.
  /// Reuse the identity and access checks from guest requests so a replacement at
  /// the old path never looks shared.
  func watchRoot(
    _ report: @escaping @MainActor @Sendable (Bool) -> Void
  ) -> [any DispatchSourceFileSystemObject] {
    let queue = DispatchQueue(label: "org.local.emulatte.shared-folder")
    let registered = DispatchGroup()
    let check: @Sendable () -> Void = { [anchor, base, id = root.id] in
      let available = (try? Self.verify(anchor, base, id)) != nil
      DispatchQueue.main.async { report(available) }
    }
    var watches: [any DispatchSourceFileSystemObject] = []
    func watch(_ file: FileHandle) {
      let source = DispatchSource.makeFileSystemObjectSource(
        fileDescriptor: file.fileDescriptor, eventMask: [.rename, .delete, .revoke, .attrib],
        queue: queue)
      registered.enter()
      source.setRegistrationHandler { registered.leave() }
      source.setEventHandler(handler: check)
      // Dispatch must release the descriptor before FileHandle closes it.
      source.setCancelHandler { withExtendedLifetime(file) {} }
      source.activate()
      watches.append(source)
    }
    watch(anchor)
    // A parent can already have moved while Android was connecting. Walk up
    // from the open directory so the watch follows it back. Skip the root.
    var directory = anchor
    for _ in base.url.pathComponents.dropFirst(2) {
      let flags = O_EVTONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
      guard let parent = try? Self.file(openat(directory.fileDescriptor, "..", flags)) else { break }
      watch(parent)
      directory = parent
    }
    // Catch a move made during the Android handshake or while installing the watches.
    registered.notify(queue: queue, execute: check)
    return watches
  }

  func stat(_ id: String) throws -> Entry {
    try drafted(resolve(id).entry)
  }

  /// Android sees the size and date of what it wrote so far.
  private func drafted(_ entry: Entry) throws -> Entry {
    guard let draft = drafts[entry.id] else { return entry }
    let info = try Self.status(draft.file)
    return Entry(
      id: entry.id, name: entry.name, directory: false, size: info.st_size,
      modified: Int64(info.st_mtimespec.tv_sec) * 1000
        + Int64(info.st_mtimespec.tv_nsec / 1_000_000),
      writable: entry.writable)
  }

  func list(_ id: String) throws -> [Entry] {
    let (folder, entry) = try resolve(id)
    guard entry.directory, let parent = nodes[id] else { throw POSIXError(.ENOTDIR) }
    // A fresh open gives each enumeration an independent directory offset.
    let fd = openat(folder.fileDescriptor, ".", O_DIRECTORY | Self.flags)
    guard fd >= 0 else { throw Self.error() }
    guard let stream = fdopendir(fd) else {
      let error = Self.error()
      Darwin.close(fd)
      throw error
    }
    defer { closedir(stream) }
    var entries: [Entry] = []
    while true {
      errno = 0
      guard let record = readdir(stream) else {
        guard errno == 0 else { throw Self.error() }
        break
      }
      let length = Int(record.pointee.d_namlen)
      let name = withUnsafeBytes(of: &record.pointee.d_name) {
        String(validating: $0.prefix(length), as: UTF8.self)
      }
      guard let name, name.utf8.first != UInt8(ascii: ".") else { continue }
      // Individual children can disappear or be ineligible for sharing. Running out of IDs is
      // different. Leaving those files out would make the folder look complete.
      do {
        entries.append(
          try autoreleasepool {
            try drafted(
              register(name, parent: parent, id: id, fd: fd, inode: record.pointee.d_ino))
          })
      } catch let error as POSIXError where error.code == .ENOMEM {
        throw error
      } catch {}
    }
    _ = try resolve(id)
    return entries
  }

  func child(_ id: String, of parent: String) throws -> Bool {
    _ = try stat(id)
    var next = nodes[id]?.parent
    while let ancestor = next {
      if ancestor == parent { return true }
      next = nodes[ancestor]?.parent
    }
    return false
  }

  func create(parent: String, name: String, directory: Bool) throws -> Entry {
    try Self.checkName(name, directory: directory)
    let (folder, entry) = try resolve(parent)
    guard entry.directory, let node = nodes[parent] else { throw POSIXError(.ENOTDIR) }
    guard nodes.count < maximumNodes else { throw POSIXError(.ENOMEM) }
    let fd = folder.fileDescriptor
    defer { withExtendedLifetime(folder) {} }
    if directory {
      guard mkdirat(fd, name, 0o700) == 0 else { throw Self.error() }
      let info = try Self.status(at: fd, name: name)
      return try undoOnFailure(name, in: fd, created: info) {
        let child = try register(name, parent: node, id: parent, fd: fd, inode: info.st_ino)
        guard child.directory else { throw POSIXError(.ESTALE) }
        return try stat(child.id)
      }
    }
    let file = try Self.file(openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | Self.flags, 0o600))
    let info = try Self.status(file)
    return try undoOnFailure(name, in: fd, created: info) {
      let child = try register(name, parent: node, id: parent, fd: fd, inode: info.st_ino)
      try quarantine(file, id: child.id)
      return child
    }
  }

  /// Takes a new, still empty item away again if Android will not be told about it.
  private func undoOnFailure(
    _ name: String, in fd: Int32, created: Darwin.stat, _ body: () throws -> Entry
  ) throws -> Entry {
    do {
      return try body()
    } catch {
      let identity = Identity(created)
      for (id, node) in nodes where node.identity == identity {
        nodes[id] = nil
        ids[node] = nil
      }
      // Someone on the Mac may have replaced or filled it already. Leave that alone. macOS does
      // not remove a folder that has contents.
      if let info = try? Self.status(at: fd, name: name), Identity(info) == identity,
        info.st_mode & S_IFMT == S_IFDIR || info.st_size == 0
      {
        unlinkat(fd, name, info.st_mode & S_IFMT == S_IFDIR ? AT_REMOVEDIR : 0)
      }
      throw error
    }
  }

  func open(_ id: String, mode: String, prepareTruncate: Bool) throws -> String {
    let flags: Int32
    switch (mode, prepareTruncate) {
    case ("r", false): flags = O_RDONLY
    case ("w", true), ("wt", true): flags = O_WRONLY
    case ("wa", false): flags = O_WRONLY | O_APPEND
    case ("rw", false), ("rwt", true): flags = O_RDWR
    default: throw POSIXError(.EINVAL)
    }
    guard nodes[id]?.directory == false else { throw POSIXError(.EINVAL) }
    guard handles.count + drafts.count < maximumHandles else { throw POSIXError(.EMFILE) }
    guard flags & O_ACCMODE == O_RDONLY || drafts[id] == nil else { throw POSIXError(.EBUSY) }
    let (pinned, entry) = try resolve(id, flags: flags)
    guard flags & O_ACCMODE == O_RDONLY || entry.writable else { throw POSIXError(.EACCES) }
    // An app can read a file back before Android has told the Mac of its close.
    let file = try drafts[id].map { try Self.reopen($0, flags) } ?? pinned
    let handle = UUID().uuidString
    handles[handle] = Handle(
      id: id, file: file, flags: flags, state: prepareTruncate ? .pendingTruncate : .ready)
    return handle
  }

  /// Empties the file for this handle. The original stays as it is until the new
  /// contents are complete, so a share that ends before then changes nothing.
  func truncate(_ handle: String, isCancelled: () -> Bool) throws {
    guard let opened = handles[handle], opened.state == .pendingTruncate else {
      throw POSIXError(.EBADF)
    }
    // Both were opened before either emptied the file. The first one goes on.
    guard drafts[opened.id] == nil else { throw POSIXError(.EBUSY) }
    // Checks the pinned file's identity and writability again after proxy setup.
    let entry = try resolve(opened.id, existing: opened.file).entry
    guard entry.writable else { throw POSIXError(.EACCES) }
    if entry.size == 0 {
      // Nothing to lose, as in a file that Android just created.
      try quarantine(opened.file, id: opened.id)
      guard !isCancelled() else { throw CancellationError() }
      handles[handle]?.state = .quarantined
      return
    }
    let draft = try makeDraft(of: opened.id, owner: handle)
    guard !isCancelled() else { throw CancellationError() }
    // Everyone who has the file open reads the new contents from here on, as if the
    // original had been emptied.
    var files: [String: FileHandle] = [:]
    for (key, other) in handles where other.id == opened.id {
      files[key] = try Self.reopen(draft, other.flags)
    }
    for (key, file) in files { handles[key]?.file = file }
    handles[handle]?.state = .quarantined
    drafts[opened.id] = draft
  }

  /// An empty copy with the original's permissions, tags and other attributes, in a
  /// folder that macOS keeps on the same volume for this purpose.
  private func makeDraft(of id: String, owner: String) throws -> Draft {
    guard let node = nodes[id], let parent = node.parent else { throw POSIXError(.ENOENT) }
    guard supportsSwap != false else { throw SwapUnavailable(file: node.url) }
    // A draft holds a descriptor of its own.
    guard handles.count + drafts.count < maximumHandles else { throw POSIXError(.EMFILE) }
    // Find out now, and not once the new contents are complete.
    try withExtendedLifetime(resolve(parent).file) { folder in
      guard faccessat(folder.fileDescriptor, ".", W_OK, 0) == 0 else { throw Self.error() }
    }
    let original = try resolve(id, flags: O_RDONLY).file
    let before = try Self.status(original)
    let temporary = try TemporaryFile(for: node.url)
    let url = temporary.url
    var created: FileHandle?
    do {
      // A clone takes no space. Other file systems get an empty file with the same attributes.
      let file: FileHandle
      if fclonefileat(original.fileDescriptor, AT_FDCWD, url.path, UInt32(CLONE_ACL)) == 0 {
        file = try Self.file(Darwin.open(url.path, O_RDWR | Self.flags))
        created = file
      } else {
        file = try Self.file(
          Darwin.open(url.path, O_RDWR | O_CREAT | O_EXCL | Self.flags, 0o600))
        created = file
        guard
          fcopyfile(
            original.fileDescriptor, file.fileDescriptor, nil, copyfile_flags_t(COPYFILE_METADATA))
            == 0
        else { throw Self.error() }
      }
      guard ftruncate(file.fileDescriptor, 0) == 0 else { throw Self.error() }
      try FileManager.default.setAttributes(
        [
          .creationDate: Date(
            timeIntervalSince1970: Double(node.identity.created)
              + Double(node.identity.nanos) / 1_000_000_000)
        ], ofItemAtPath: url.path)
      try Self.quarantine(url, file: file)
      return Draft(owner: owner, original: before, file: file, temporary: temporary)
    } catch {
      if let created, temporary.verifiedFolder != nil,
        let owned = try? Self.status(created),
        let found = try? Self.status(at: AT_FDCWD, name: url.path),
        Identity(owned) == Identity(found)
      {
        unlink(url.path)
      }
      temporary.removeEmptyFolder()
      throw error
    }
  }

  private static func reopen(_ draft: Draft, _ flags: Int32) throws -> FileHandle {
    let file = try file(Darwin.open(draft.url.path, flags | Self.flags))
    guard try Identity(status(file)) == Identity(status(draft.file)) else {
      throw POSIXError(.ESTALE)
    }
    return file
  }

  /// Puts the complete contents in the place of the original, in one step.
  private func publish(_ id: String) throws -> Replacement? {
    guard let draft = drafts[id], let node = nodes[id], let parent = node.parent else { return nil }
    defer { drafts[id] = nil }
    // A crash must not leave the new name with contents that never reached the disk.
    _ = try Self.io { Int(fsync(draft.file.fileDescriptor)) }
    let (folder, _) = try resolve(parent)
    let (original, entry) = try resolve(id, flags: O_RDONLY)
    guard entry.writable else { throw POSIXError(.EACCES) }
    let name = node.url.lastPathComponent
    let writes = WriteWatch(original)
    guard try draft.canReplace(Self.status(at: folder.fileDescriptor, name: name)) else {
      throw POSIXError(.ESTALE)
    }
    let info = try Self.status(draft.file)
    func draftInPlace() -> Bool {
      guard draft.temporary.verifiedFolder != nil,
        let ready = try? Self.status(at: AT_FDCWD, name: draft.url.path)
      else { return false }
      return Draft.matches(ready, info)
    }
    guard draftInPlace() else {
      draft.canDiscard = false
      throw POSIXError(.ESTALE)
    }
    let draftWrites = WriteWatch(draft.file)
    guard swap(draft.url.path, folder.fileDescriptor, name) else {
      let failure = errno
      if failure == ENOTSUP || failure == EOPNOTSUPP || failure == EINVAL {
        throw SwapUnavailable(file: node.url)
      }
      throw Self.error()
    }
    // A Mac save just before the swap can leave a different file at the temporary name.
    guard draft.temporary.verifiedFolder != nil,
      let replaced = try? Self.status(at: AT_FDCWD, name: draft.url.path),
      draft.matches(replaced)
    else {
      // Either name can have changed during the swap. Only put back the
      // original, and only while the shared file still matches our draft.
      draft.canDiscard = false
      guard draft.temporary.verifiedFolder != nil,
        let previous = try? Self.status(at: AT_FDCWD, name: draft.url.path),
        Identity(previous) == node.identity,
        let current = try? Self.status(at: folder.fileDescriptor, name: name),
        Draft.matches(current, info), draftWrites?.unchanged == true,
        swap(draft.url.path, folder.fileDescriptor, name),
        let restored = try? Self.status(at: folder.fileDescriptor, name: name),
        Identity(restored) == node.identity,
        draftInPlace(), draftWrites?.unchanged == true
      else {
        throw SaveConflict(file: node.url, folder: draft.temporary.recoveryFolder)
      }
      draft.canDiscard = true
      throw POSIXError(.ESTALE)
    }
    let published = Node(parent: parent, url: node.url, identity: Identity(info), directory: false)
    ids[node] = nil
    ids[published] = id
    nodes[id] = published
    return Replacement(file: node.url) {
      draft.finish(
        $0, replaced: original, atPublication: replaced,
        writes: writes, destination: node.url)
    }
  }

  func size(_ handle: String) throws -> Int64 {
    // Android can ask for the initial size while creating the proxy.
    let (opened, entry) = try checked(handle, allowPending: true)
    return opened.state == .pendingTruncate ? 0 : entry.size
  }

  func read(_ handle: String, offset: Int64, size: Int) throws -> Data {
    guard offset >= 0, size >= 0 else { throw POSIXError(.EINVAL) }
    let (opened, entry) = try checked(handle)
    guard opened.flags & O_ACCMODE != O_WRONLY else { throw POSIXError(.EBADF) }
    guard size > 0, offset < entry.size else { return Data() }
    var data = Data(count: min(size, Int(entry.size - offset)))
    let count = try data.withUnsafeMutableBytes { bytes in
      try Self.io { pread(opened.file.fileDescriptor, bytes.baseAddress, bytes.count, offset) }
    }
    data.count = count
    return data
  }

  func write(_ handle: String, offset: Int64, data: Data) throws -> Int {
    guard let open = handles[handle], open.writes else { throw POSIXError(.EBADF) }
    guard !open.failed else { throw POSIXError(.EIO) }
    do {
      guard offset >= 0, offset <= Int64.max - Int64(data.count) else { throw POSIXError(.EINVAL) }
      let (opened, entry) = try checked(handle)
      if let draft = drafts[opened.id], draft.owner != handle { throw POSIXError(.EBUSY) }
      guard entry.writable else { throw POSIXError(.EACCES) }
      guard !data.isEmpty else { return 0 }
      let written = try write(opened, handle: handle, entry: entry, offset: offset, data: data)
      guard written > 0 else { throw POSIXError(.EIO) }
      return written
    } catch {
      handles[handle]?.failed = true
      throw error
    }
  }

  private func write(
    _ opened: Handle, handle: String, entry: Entry, offset: Int64, data: Data
  ) throws -> Int {
    let fd = opened.file.fileDescriptor
    if opened.flags & O_APPEND == 0 {
      try checkRoom(fd, id: opened.id, size: entry.size, end: offset + Int64(data.count))
    }
    if drafts[opened.id] == nil, opened.state != .quarantined || !Self.hasQuarantine(fd) {
      try quarantine(opened.file, id: opened.id)
      handles[handle]?.state = .quarantined
    }
    return try data.withUnsafeBytes { bytes in
      try Self.io {
        if opened.flags & O_APPEND != 0 { return Darwin.write(fd, bytes.baseAddress, bytes.count) }
        return pwrite(fd, bytes.baseAddress, bytes.count, offset)
      }
    }
  }

  /// A write far past the end leaves a gap that takes no space, so the disk being full never
  /// stops it. Refuse a file that the disk could not hold once its gaps were filled in.
  private func checkRoom(_ fd: Int32, id: String, size: Int64, end: Int64) throws {
    guard end > size else { return }
    var info = Darwin.stat()
    var volume = statfs()
    guard fstat(fd, &info) == 0, fstatfs(fd, &volume) == 0 else { throw Self.error() }
    let needed = end - min(end, Int64(info.st_blocks) * 512)
    let free = volume.f_bavail.multipliedReportingOverflow(by: UInt64(volume.f_bsize))
    if free.overflow || UInt64(needed) <= free.partialValue { return }
    // This figure adds space macOS can clear. It is slower, so only ask when it matters.
    if let folder = nodes[id]?.url.deletingLastPathComponent(),
      let free = FreeSpace.bytes(at: folder), UInt64(needed) <= free
    {
      return
    }
    throw POSIXError(.EFBIG)
  }

  /// An app that asks for its contents to be on the disk means the file, so they
  /// take the original's place now. Later writes go straight to it.
  @discardableResult
  func sync(_ handle: String) throws -> Replacement? {
    guard handles[handle]?.failed != true else { throw POSIXError(.EIO) }
    do {
      let (opened, _) = try checked(handle)
      if let draft = drafts[opened.id] {
        // Syncing the temporary file alone would lose acknowledged edits on disconnect.
        guard draft.owner == handle else { throw POSIXError(.EBUSY) }
        return try publish(opened.id)
      }
      _ = try Self.io { Int(fsync(opened.file.fileDescriptor)) }
      return nil
    } catch {
      handles[handle]?.failed = true
      throw error
    }
  }

  /// Also puts the contents that this handle wrote in the original's place, unless a write
  /// or a sync failed.
  @discardableResult
  func close(_ handle: String) throws -> Replacement? {
    let (opened, replaced) = try release(handle)
    defer { try? opened.file.close() }
    guard replaced else { return nil }
    guard !opened.failed else {
      drafts[opened.id] = nil
      throw POSIXError(.EIO)
    }
    return try publish(opened.id)
  }

  /// Closes without publishing. The original stays as it is, and new contents that this handle
  /// owns are dropped.
  func abandon(_ handle: String) throws {
    let (opened, replaced) = try release(handle)
    if replaced { drafts[opened.id] = nil }
    try? opened.file.close()
  }

  private func release(_ handle: String) throws -> (opened: Handle, replaced: Bool) {
    guard let opened = handles.removeValue(forKey: handle) else { throw POSIXError(.EBADF) }
    return (opened, drafts[opened.id]?.owner == handle)
  }

  private func checked(
    _ handle: String, allowPending: Bool = false
  ) throws -> (opened: Handle, entry: Entry) {
    guard let opened = handles[handle], allowPending || opened.state != .pendingTruncate else {
      throw POSIXError(.EBADF)
    }
    guard drafts[opened.id] == nil else { return (opened, try stat(opened.id)) }
    return (opened, try resolve(opened.id, existing: opened.file).entry)
  }

  private func register(
    _ name: String, parent: Node, id: String, fd: Int32, inode: ino_t? = nil
  ) throws -> Entry {
    let info = try Self.status(at: fd, name: name)
    guard info.st_dev == base.identity.device, inode == nil || inode == info.st_ino else {
      throw POSIXError(.ESTALE)
    }
    let directory = info.st_mode & S_IFMT == S_IFDIR
    let url = parent.url.appending(
      path: name, directoryHint: directory ? .isDirectory : .notDirectory)
    let node = Node(parent: id, url: url, identity: Identity(info), directory: directory)
    let known = ids[node]
    guard known != nil || nodes.count < maximumNodes else { throw POSIXError(.ENOMEM) }
    let key = known ?? UUID().uuidString
    let entry = try node.entry(key, info)
    ids[node] = key
    nodes[key] = node
    return entry
  }

  /// Rewalk the recorded chain from the pinned root, including for already-open files.
  /// A descriptor alone would keep granting access after a move out of the shared tree.
  private func resolve(
    _ id: String, flags: Int32 = O_EVTONLY, existing: FileHandle? = nil
  ) throws -> (file: FileHandle, entry: Entry) {
    var chain: [(String, Node)] = []
    var key = id
    while key != root.id {
      guard let node = nodes[key], let parent = node.parent else { throw POSIXError(.ENOENT) }
      chain.append((key, node))
      key = parent
    }
    var file = anchor
    var entry = try Self.verify(file, base, root.id)
    for (key, node) in chain.reversed() {
      let name = node.url.lastPathComponent
      let info = try Self.status(at: file.fileDescriptor, name: name)
      guard Identity(info) == node.identity, node.directory || info.st_mode & S_IFMT == S_IFREG
      else {
        throw POSIXError(.ESTALE)
      }
      if let existing, key == id {
        file = existing
      } else {
        let access = node.directory ? O_DIRECTORY : flags
        file = try Self.file(openat(file.fileDescriptor, name, access | Self.flags))
      }
      entry = try Self.verify(file, node, key)
    }
    return (file, entry)
  }

  private static func verify(_ file: FileHandle, _ node: Node, _ id: String) throws -> Entry {
    // Foundation may decompose accents in a file URL. String equality preserves case.
    guard try path(file) == node.url.path else { throw POSIXError(.ESTALE) }
    return try node.entry(id, status(file))
  }

  private func quarantine(_ file: FileHandle, id: String) throws {
    guard let node = nodes[id] else { throw POSIXError(.ESTALE) }
    try Self.quarantine(node.url, file: file) {
      guard try resolve(id, existing: file).entry.writable else { throw POSIXError(.EACCES) }
    }
  }

  /// `check` runs right before the change and right after it.
  private static func quarantine(
    _ url: URL, file: FileHandle, check: () throws -> Void = {}
  ) throws {
    let inode = try status(file).st_ino
    guard
      let reference = CFURLCreateFileReferenceURL(nil, url as CFURL, nil)?.takeRetainedValue(),
      CFURLIsFileReferenceURL(reference), (reference as URL).path == url.path,
      let values = try? (reference as NSURL).resourceValues(forKeys: [.fileIdentifierKey]),
      values[.fileIdentifierKey] as? UInt64 == inode
    else { throw POSIXError(.ESTALE) }
    try check()
    // Keep the file reference as a CFURL. Bridging to Swift URL for the setter
    // converts it back to a path that a replacement could occupy.
    let properties =
      [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String] as CFDictionary
    guard CFURLSetResourcePropertyForKey(reference, kCFURLQuarantinePropertiesKey, properties, nil),
      hasQuarantine(file.fileDescriptor)
    else { throw POSIXError(.EACCES) }
    try check()
  }

  private static func hasQuarantine(_ fd: Int32) -> Bool {
    fgetxattr(fd, "com.apple.quarantine", nil, 0, 0, 0) > 0
  }

  private static func checkName(_ name: String, directory: Bool) throws {
    guard !name.isEmpty, name.utf8.first != UInt8(ascii: "."),
      !name.unicodeScalars.contains(where: { scalar in
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return scalar == "/" || scalar == "\\" || scalar == ":"
        }
      })
    else { throw POSIXError(.EINVAL) }
    let ext = (name as NSString).pathExtension
    if !ext.isEmpty,
      let type = UTType(filenameExtension: ext, conformingTo: directory ? .directory : .data),
      type.conforms(to: .package) || type.conforms(to: .bundle) || type.conforms(to: .executable)
    {
      throw POSIXError(.EACCES)
    }
  }

  private static func path(_ file: FileHandle) throws -> String {
    var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
    guard fcntl(file.fileDescriptor, F_GETPATH, &buffer) == 0 else { throw error() }
    guard let path = String(validating: buffer.prefix(while: { $0 != 0 }), as: UTF8.self) else {
      throw POSIXError(.EINVAL)
    }
    return path
  }

  private static func file(_ fd: Int32) throws -> FileHandle {
    guard fd >= 0 else { throw error() }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  private static func status(_ file: FileHandle) throws -> Darwin.stat {
    try status(file.fileDescriptor)
  }

  private static func status(_ fd: Int32) throws -> Darwin.stat {
    var info = Darwin.stat()
    _ = try io { Int(fstat(fd, &info)) }
    return info
  }

  private static func status(at fd: Int32, name: String) throws -> Darwin.stat {
    var info = Darwin.stat()
    _ = try io { Int(fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW)) }
    return info
  }

  private static func io(_ operation: () -> Int) throws -> Int {
    var result: Int
    repeat { result = operation() } while result == -1 && errno == EINTR
    guard result >= 0 else { throw error() }
    return result
  }

  private static func error() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }
}
