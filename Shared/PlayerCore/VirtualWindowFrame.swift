import Foundation

/// A private copy of a CPU frame. The guest can reuse its image while the Mac displays this one.
public struct VirtualWindowFrame: Sendable {
  public let id: VirtualWindowID
  public let sequence: Int64
  public let width: Int
  public let height: Int
  public let bytesPerRow: Int
  /// Opaque BGRA8, top row first. Row padding is zero.
  public let bgra: Data
}

public enum VirtualWindowFrameError: Error, Equatable, Sendable {
  case invalidLayout
  case invalidReply
  /// Lost the connection while waiting for the next header. The control stream
  /// can still be delivering the resize or close that retired this generation.
  case ended
  case locked
  case refused
  case acquisitionFailed(Int64)
  case alreadyRunning
  case retired
}

/// Only the Mac chooses the allocation sizes. Android must confirm the same dimensions.
struct VirtualFrameLayout: Sendable {
  let id: VirtualWindowID
  let width: Int
  let height: Int
  let bytesPerRow: Int
  let payloadBytes: Int
  private let outputBytes: Int

  init(id: VirtualWindowID, width: Int, height: Int, bytesPerRow: Int? = nil) throws {
    guard id.generation > 0, width > 0, height > 0,
      Int32(exactly: width) != nil, Int32(exactly: height) != nil
    else { throw VirtualWindowFrameError.invalidLayout }
    let (row, rowOverflow) = width.multipliedReportingOverflow(by: 4)
    let pitch = bytesPerRow ?? row
    let (source, sourceOverflow) = row.multipliedReportingOverflow(by: height)
    let (destination, destinationOverflow) = pitch.multipliedReportingOverflow(by: height)
    // A single picture, including any padding, must fit in the host's physical memory.
    guard !rowOverflow, !sourceOverflow, pitch >= row, !destinationOverflow,
      UInt64(destination) <= ProcessInfo.processInfo.physicalMemory
    else { throw VirtualWindowFrameError.invalidLayout }
    self.id = id
    self.width = width
    self.height = height
    self.bytesPerRow = pitch
    payloadBytes = source
    outputBytes = destination
  }

  func frame(sequence: Int64, rgba: consuming Data) throws -> VirtualWindowFrame {
    guard sequence > 0, rgba.count == payloadBytes else {
      throw VirtualWindowFrameError.invalidReply
    }
    var pixels: Data
    if outputBytes == payloadBytes {
      // GuestSocket.read returns owned storage. Reuse it for tightly packed rows.
      pixels = consume rgba
      pixels.withUnsafeMutableBytes { swizzle(UnsafeRawBufferPointer($0), into: $0) }
    } else {
      pixels = Data(count: outputBytes)
      rgba.withUnsafeBytes { source in
        pixels.withUnsafeMutableBytes { swizzle(source, into: $0) }
      }
    }
    return VirtualWindowFrame(
      id: id, sequence: sequence, width: width, height: height, bytesPerRow: bytesPerRow,
      bgra: pixels)
  }

  private func swizzle(
    _ source: UnsafeRawBufferPointer, into target: UnsafeMutableRawBufferPointer
  ) {
    for row in 0..<height {
      let input = source.baseAddress! + row * width * 4
      let output = target.baseAddress! + row * bytesPerRow
      for pixel in 0..<width {
        // Read RGBA as a big-endian word, replace alpha and store ARGB little-endian as BGRA.
        let rgba = input.loadUnaligned(fromByteOffset: pixel * 4, as: UInt32.self)
        let opaque = (UInt32(bigEndian: rgba) >> 8) | 0xff00_0000
        output.storeBytes(of: opaque.littleEndian, toByteOffset: pixel * 4, as: UInt32.self)
      }
    }
  }
}
