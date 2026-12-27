import Darwin
import Foundation
import MachO
import Security

/// Signs bundles and reads signatures back.
enum CodeSignature {
  /// Ad hoc, with the hardened runtime. Without the runtime, anyone who starts
  /// the genuine program with DYLD_INSERT_LIBRARIES gets their code inside it.
  private static let flags: UInt32 = 0x2 | 0x10000

  static func signAdHoc(_ bundle: URL) throws {
    let process = Process()
    let errors = Pipe()
    process.executableURL = URL(filePath: "/usr/bin/codesign")
    process.arguments = [
      "--force", "--sign", "-", "--options", "runtime", "--timestamp=none", bundle.path,
    ]
    // Keeps variables such as CODESIGN_ALLOCATE from changing what runs.
    process.environment = [:]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = errors
    try process.run()
    // Drained before waiting, so a long message cannot stall the child.
    let message = try errors.fileHandleForReading.readToEnd() ?? Data()
    process.waitUntilExit()
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
      throw AppLauncherError.signingFailed(String(decoding: message, as: UTF8.self))
    }
  }

  /// The hash that names the bundle's code, plist and resources, or nil unless
  /// the bundle is intact and signed the way `signAdHoc` signs it. An ad hoc
  /// signature says nothing about who made it, so compare the contents too.
  static func hash(of bundle: URL, identifier: String) -> Data? {
    var created: SecStaticCode?
    guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &created) == errSecSuccess,
      let code = created
    else { return nil }
    let strict = SecCSFlags(
      rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
    var copied: CFDictionary?
    guard SecStaticCodeCheckValidity(code, strict, nil) == errSecSuccess,
      SecCodeCopySigningInformation(
        code, SecCSFlags(rawValue: kSecCSSigningInformation), &copied) == errSecSuccess,
      let info = copied as? [CFString: Any],
      info[kSecCodeInfoIdentifier] as? String == identifier,
      info[kSecCodeInfoFlags] as? UInt32 == flags,
      // An entitlement could switch the hardened runtime's protections off again.
      info[kSecCodeInfoEntitlementsDict] == nil, info[kSecCodeInfoEntitlements] == nil
    else { return nil }
    return info[kSecCodeInfoUnique] as? Data
  }

  /// The requirement that a running copy of the program at `url` meets and other
  /// code doesn't. A Developer ID signature names its team, and an update still
  /// meets it. An ad hoc one names nobody, so then only this exact build will do.
  static func requirement(for url: URL) -> String? {
    var created: SecStaticCode?
    var copied: CFDictionary?
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &created) == errSecSuccess,
      let code = created,
      SecCodeCopySigningInformation(
        code, SecCSFlags(rawValue: kSecCSSigningInformation), &copied) == errSecSuccess,
      let info = copied as? [CFString: Any]
    else { return nil }
    if let team = info[kSecCodeInfoTeamIdentifier] as? String,
      let identifier = info[kSecCodeInfoIdentifier] as? String,
      // Both go into the requirement's text.
      (team + identifier).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) })
    {
      return "identifier \"\(identifier)\" and anchor apple generic"
        + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        + " and certificate leaf[subject.OU] = \"\(team)\""
    }
    return (info[kSecCodeInfoUnique] as? Data).map { "cdhash H\"\($0.hex)\"" }
  }

  /// Whether the kernel started `process` from the code with this hash. Putting
  /// a genuine file back after the launch does not change the answer.
  static func isRunning(_ process: pid_t, hash: Data) -> Bool {
    isRunning(process, requirement: "cdhash H\"\(hash.hex)\"")
  }

  /// The token names one process for good, while a process ID can be reused.
  static func isRunning(_ process: audit_token_t, hash: Data) -> Bool {
    isRunning(process, requirement: "cdhash H\"\(hash.hex)\"")
  }

  static func isRunning(_ process: audit_token_t, requirement: String) -> Bool {
    let token = withUnsafeBytes(of: process) { Data($0) }
    return isRunning([kSecGuestAttributeAudit: token] as CFDictionary, requirement)
  }

  /// Where the code of a process lies, as the kernel started it. For the program of a
  /// bundle that is the bundle. It says nothing about whose code it is.
  static func place(of process: audit_token_t) -> URL? {
    place([kSecGuestAttributeAudit: withUnsafeBytes(of: process) { Data($0) }] as CFDictionary)
  }

  static func place(of process: pid_t) -> URL? {
    place([kSecGuestAttributePid: process] as CFDictionary)
  }

  private static func place(_ attributes: CFDictionary) -> URL? {
    var running: SecCode?
    var stored: SecStaticCode?
    var url: CFURL?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &running) == errSecSuccess,
      let running, SecCodeCopyStaticCode(running, [], &stored) == errSecSuccess,
      let stored, SecCodeCopyPath(stored, [], &url) == errSecSuccess
    else { return nil }
    return url as URL?
  }

  static func isRunning(_ process: pid_t, requirement: String) -> Bool {
    isRunning([kSecGuestAttributePid: process] as CFDictionary, requirement)
  }

  private static func isRunning(_ attributes: CFDictionary, _ text: String) -> Bool {
    var running: SecCode?
    var requirement: SecRequirement?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &running) == errSecSuccess,
      let running,
      SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess
    else { return false }
    return SecCodeCheckValidity(running, [], requirement) == errSecSuccess
  }
}

/// A thin arm64 Mach-O file, split into its program and its signature.
///
/// Signing changes the signature and the two sizes that make room for it.
/// `code` is everything else, so it is equal for two files that run the same
/// instructions, whoever signed them.
struct LauncherProgram {
  let data: Data
  let code: Data
  private let sizes: [Range<Int>]
  private let signatureSize: Int

  var limit: Int { LauncherReader.executableLimit(sourceBytes: data.count) }

  func matches(_ url: URL) throws -> Bool {
    try LauncherReader.matches(url, limit: limit, code: code, sizes: sizes, signatureSize: signatureSize)
  }

  /// What the manager has to be, for the launchers it makes. Nil if the program
  /// didn't come from a file.
  var manager: String?

  /// Returns nil if the file is anything other than a signed arm64 program.
  init?(_ data: Data) {
    // A slice of a larger Data keeps its indices, so start again from zero.
    let data = Data(data)
    func value<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T? {
      guard offset >= 0, offset <= data.count - MemoryLayout<T>.size else { return nil }
      return data.withUnsafeBytes {
        T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self))
      }
    }
    guard value(UInt32.self, at: 0) == MH_MAGIC_64,
      value(cpu_type_t.self, at: 4) == CPU_TYPE_ARM64,
      let count = value(UInt32.self, at: 16)
    else { return nil }

    var code = data
    var signature: Range<Int>?
    var sizes: [Range<Int>] = []
    var signatureSize: Int?
    var command = MemoryLayout<mach_header_64>.size
    for _ in 0..<count {
      guard let kind = value(UInt32.self, at: command),
        let size = value(UInt32.self, at: command + 4), size >= 8,
        command + Int(size) <= data.count
      else { return nil }
      if kind == LC_SEGMENT_64, size >= 72,
        data[(command + 8)..<(command + 24)].prefix(while: { $0 != 0 }) == Data("__LINKEDIT".utf8)
      {
        // vmsize, then filesize after the eight bytes of fileoff.
        sizes.append((command + 32)..<(command + 40))
        sizes.append((command + 48)..<(command + 56))
      } else if kind == LC_CODE_SIGNATURE {
        guard signature == nil, size >= 16, let start = value(UInt32.self, at: command + 8),
          let length = value(UInt32.self, at: command + 12),
          Int(start) + Int(length) == data.count
        else { return nil }
        signatureSize = command + 12
        signature = Int(start)..<data.count
        code.resetBytes(in: (command + 12)..<(command + 16))
      }
      command += Int(size)
    }
    guard let signature, let signatureSize, signature.lowerBound >= command else { return nil }
    self.sizes = sizes
    self.signatureSize = signatureSize
    for range in sizes { code.resetBytes(in: range) }
    self.data = data
    self.code = code.prefix(signature.lowerBound)
  }
}

extension Sequence<UInt8> {
  var hex: String {
    map { byte in (byte < 16 ? "0" : "") + String(byte, radix: 16) }.joined()
  }
}

/// Why a launcher could not be made.
public enum AppLauncherError: LocalizedError, Equatable {
  case invalidPackage(String)
  case invalidActivity(String)
  /// Not a regular, signed arm64 Mach-O file. A symbolic link is refused too.
  case invalidExecutable(URL)
  case invalidIcon
  /// A link, not a folder, or owned by another user.
  case unsafeDirectory(URL)
  /// Another app is where the bundle belongs. It is left untouched.
  case occupied(URL)
  /// Only for a launcher that nobody asked for.
  case noRoom
  /// What the person agreed to no longer fits.
  case changed
  case signingFailed(String)
  case system(String, Int32)

  public var errorDescription: String? {
    switch self {
    case .invalidPackage: "The Android package name is not valid."
    case .invalidActivity: "The Android activity name is not valid."
    case .invalidExecutable(let url): "\(url.path) is not a launcher program."
    case .invalidIcon: "The app icon is not a usable PNG image."
    case .unsafeDirectory(let url): "\(url.path) is not a folder that can safely hold launchers."
    case .occupied(let url): "Another app is already at this path. Move it, then try again.\n\n\(url.path)"
    case .noRoom: "There are already as many launchers as Emulatte makes by itself."
    case .changed:
      "The launcher or its Android instance changed in the meantime. Nothing was moved. Open the launcher again."
    case .signingFailed(let message): "The launcher could not be signed. \(message)"
    case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
    }
  }
}
