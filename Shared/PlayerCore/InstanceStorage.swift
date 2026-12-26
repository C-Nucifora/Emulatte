#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation

/// A point-in-time measurement. The engine can change the disks during the walk.
/// Only its state reply identifies the two versions of a pending update.
public struct InstanceStorage: Equatable, Sendable {
  public struct Size: Equatable, Sendable {
    public private(set) var allocated: Int64 = 0
    public private(set) var apparent: Int64 = 0

    fileprivate mutating func add(_ size: Size) throws {
      guard allocated <= Int64.max - size.allocated, apparent <= Int64.max - size.apparent
      else { throw POSIXError(.EOVERFLOW) }
      allocated += size.allocated
      apparent += size.apparent
    }
  }

  public struct Disks: Equatable, Sendable {
    public fileprivate(set) var total = Size()
    public fileprivate(set) var dataDisk = Size()
  }

  // Each folder on its own, before accounting for sharing between versions.
  public private(set) var disks: [Int: Disks] = [:]
  public private(set) var outsideDisks = Size()

  // Charge shared blocks to the current disks first. These four rows add up to total.
  public private(set) var data = Size()
  public private(set) var system = Size()
  public private(set) var kept = Size()
  public private(set) var other = Size()
  public private(set) var total = Size()
  public private(set) var mayOverlap = false
  public private(set) var countedSharedSpace = false

  public static func measure(_ entry: InstanceEntry, state: InstanceState?) -> Self? {
    try? scan(entry, state: state, sharing: Sharing.read)
  }

  private enum Row: CaseIterable { case data, system, kept, other }

  private struct File {
    let folder: Int?
    let diskName: String?
    let inode: Identity
    let size: Size
    let sharing: Sharing?
  }

  private struct Identity: Hashable {
    let volume: dev_t
    let number: UInt64
  }

  private struct Account {
    var files: Set<Identity> = []
    var streams: Set<Identity> = []
    var possibleSharing: [dev_t: [String: Int]] = [:]
    var mayOverlap = false
    var countedSharedSpace = false

    mutating func charge(_ file: File) -> Size {
      guard files.insert(file.inode).inserted else {
        countedSharedSpace = true
        return Size()
      }
      guard let sharing = file.sharing else { return file.size }
      let volume = file.inode.volume
      if let id = sharing.cloneID, id != 0,
        !streams.insert(Identity(volume: volume, number: id)).inserted
      {
        countedSharedSpace = true
        return Size(allocated: 0, apparent: file.size.apparent)
      }
      // At first start every image may share with the download store. Only
      // matching names across versions can share within the instance.
      if sharing.mayShare, let number = file.folder, let name = file.diskName,
        let previous = possibleSharing[volume, default: [:]].updateValue(number, forKey: name),
        previous != number
      {
        mayOverlap = true
      }
      return file.size
    }
  }

  static func scan(
    _ entry: InstanceEntry, state: InstanceState?, sharing: (Int32, String, stat) -> Sharing
  ) throws -> Self? {
    guard entry.stillPresent() else { return nil }
    var files: [Row: [File]] = [:]
    let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    func walk(_ fd: Int32, depth: Int, folder: Int?) throws {
      guard let stream = fdopendir(fd) else {
        let missing = errno == ENOENT
        close(fd)
        if missing { return }
        throw POSIXError(.EIO)
      }
      defer { closedir(stream) }
      while true {
        try Task.checkCancellation()
        errno = 0
        guard let item = readdir(stream) else {
          // Confirmation can remove the directory we are enumerating.
          if errno != 0 && errno != ENOENT { throw POSIXError(.EIO) }
          return
        }
        let name = withUnsafeBytes(of: &item.pointee.d_name) {
          String(validating: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard let name else { throw POSIXError(.EILSEQ) }
        if name == "." || name == ".." { continue }
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
          if errno == ENOENT { continue }
          throw POSIXError(.EIO)
        }
        let kind = info.st_mode & S_IFMT
        var number = folder
        if depth == 0, kind == S_IFDIR, let match = name.wholeMatch(of: /disks-([1-9][0-9]*)/) {
          number = Int(match.1)
        }
        let image = kind == S_IFREG && (depth == 0 || (depth == 1 && number != nil))
        let dataDisk = image && name == "userdata.img"
        let row: Row
        if let number, number == state?.previous?.number {
          row = .kept
        } else if let current = state?.current?.number, number != current {
          row = .other
        } else if dataDisk {
          row = .data
        } else if image && InstanceEngine.systemImages.contains(name) {
          row = .system
        } else {
          row = .other
        }
        guard info.st_blocks >= 0, info.st_blocks <= Int64.max / 512, info.st_size >= 0
        else { throw POSIXError(.EOVERFLOW) }
        let inode = Identity(volume: info.st_dev, number: UInt64(info.st_ino))
        let size = Size(allocated: Int64(info.st_blocks) * 512, apparent: Int64(info.st_size))
        let checkSharing = kind == S_IFREG && size.allocated > 0 && state?.canClone != false
        files[row, default: []].append(
          File(folder: number, diskName: image ? name : nil, inode: inode, size: size,
            sharing: checkSharing ? sharing(fd, name, info) : nil))
        if kind == S_IFDIR {
          let child = openat(fd, name, flags)
          guard child >= 0 else {
            if errno == ENOENT { continue }
            throw POSIXError(.EIO)
          }
          try walk(child, depth: depth + 1, folder: number)
        }
      }
    }

    let root = open(entry.folder.path, flags)
    guard root >= 0 else { return nil }
    try walk(root, depth: 0, folder: nil)
    guard entry.stillPresent() else { return nil }
    var result = Self()
    var all = Account()
    var folders: [Int?: Account] = [:]
    for row in Row.allCases {
      for file in files[row] ?? [] {
        let local = folders[file.folder, default: Account()].charge(file)
        if let number = file.folder {
          try result.disks[number, default: Disks()].total.add(local)
          if file.diskName == "userdata.img" { result.disks[number]?.dataDisk = file.size }
        } else {
          try result.outsideDisks.add(local)
        }
        let size = all.charge(file)
        try result.total.add(size)
        switch row {
        case .data: try result.data.add(size)
        case .system: try result.system.add(size)
        case .kept: try result.kept.add(size)
        case .other: try result.other.add(size)
        }
      }
    }
    result.mayOverlap = all.mayOverlap
    result.countedSharedSpace = all.countedSharedSpace
    return result
  }

  struct Sharing {
    var cloneID: UInt64?
    var mayShare = true

    static func read(_ parent: Int32, _ name: String, _ info: stat) -> Self {
      #if canImport(Darwin)
        // Read identity and clone information together without opening the disk.
        // getattrlistat packs attributes in bit order on four-byte boundaries.
        // Including the object type keeps the 64-bit fields aligned.
        struct Reply {
          var length: UInt32 = 0
          var returned = attribute_set_t()
          var device: dev_t = 0
          var objectType: UInt32 = 0
          var inode: UInt64 = 0
          var cloneID: UInt64 = 0
          var flags: UInt64 = 0
        }
        let identity = attrgroup_t(ATTR_CMN_DEVID | ATTR_CMN_FILEID)
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_OBJTYPE) | identity
        request.forkattr = attrgroup_t(ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS)
        var reply = Reply()
        let options = UInt(FSOPT_ATTR_CMN_EXTENDED | FSOPT_PACK_INVAL_ATTRS | FSOPT_NOFOLLOW)
        guard getattrlistat(parent, name, &request, &reply, MemoryLayout<Reply>.size, options) == 0,
          reply.length == MemoryLayout<Reply>.size, reply.returned.commonattr & identity == identity,
          reply.device == info.st_dev, reply.inode == info.st_ino
        else { return Self() }
        let returned = reply.returned.forkattr
        return Self(
          cloneID: returned & attrgroup_t(ATTR_CMNEXT_CLONEID) == 0 ? nil : reply.cloneID,
          mayShare: returned & attrgroup_t(ATTR_CMNEXT_EXT_FLAGS) == 0
            || reply.flags & UInt64(EF_MAY_SHARE_BLOCKS) != 0)
      #else
        return Self()
      #endif
    }
  }
}

extension InstanceStorage.Size {
  public var onDisk: String {
    InstanceStorage.formatted(allocated)
  }
}

extension InstanceStorage {
  /// Match the Finder for both capacity and allocated space.
  public static func formatted(_ bytes: Int64) -> String {
    bytes.formatted(.byteCount(style: .file, spellsOutZero: false))
  }

  public static func capacity(_ bytes: Int64) -> String {
    // Foundation labels binary units GB as well. Keep its localized number
    // and spell the setup unit explicitly.
    let binary = bytes.formatted(.byteCount(style: .binary, allowedUnits: .gb, spellsOutZero: false).attributed)
    let number = binary.runs[\.byteCount].compactMap { part, range in
      part == .value ? String(binary.characters[range]) : nil
    }.joined()
    return "\(formatted(bytes)) (\(number) GiB)"
  }

  public static func diskFullMessage(stopping: Bool) -> String {
    if stopping {
      return "Free up space on the Mac disk that holds this Android instance so Android can finish stopping."
    }
    return "Free up space on the Mac disk that holds this Android instance. Android will continue on its own when there's room. Don't force quit Emulatte. You could lose any changes Android hasn't written to disk."
  }

  public var summary: String {
    mayOverlap ? "Uses up to \(total.onDisk) on this Mac" : "Uses \(total.onDisk) on this Mac"
  }

  public var sharingNote: String? {
    if mayOverlap {
      return "Files can share space. Emulatte can’t tell how much they share, so the actual total may be lower."
    }
    if countedSharedSpace { return "Shared space counts once in the total." }
    return nil
  }
}
