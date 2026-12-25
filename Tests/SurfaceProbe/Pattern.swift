import EngineClient
import FrameDisplay
import IOSurface
import Metal

/// Match the reference workload, including the private RGBA intermediate.
struct Pattern {
  let device: any MTLDevice
  let queue: any MTLCommandQueue
  let fill: any MTLComputePipelineState
  let convert: any MTLComputePipelineState

  init() throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
      throw FrameDisplayError.metalUnavailable
    }
    self.device = device
    self.queue = queue
    let library = try device.makeLibrary(
      source: """
        #include <metal_stdlib>
        using namespace metal;
        kernel void fill(texture2d<float, access::write> dst [[texture(0)]],
                         constant uint &seq [[buffer(0)]], constant uint &generation [[buffer(1)]],
                         uint2 p [[thread_position_in_grid]]) {
          uint v = (p.x + 3*p.y + seq) & 255;
          // A scaled copy of the first pool must not pass the resize check.
          float4 colour = generation == 2 ? float4(v, 205, 55, 13) : float4(v, 47, 181, 13);
          dst.write(colour / 255.f, p);
        }
        kernel void convert(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            uint2 p [[thread_position_in_grid]]) {
          dst.write(float4(src.read(p).rgb, 1), p);
        }
        """, options: nil)
    fill = try device.makeComputePipelineState(function: library.makeFunction(name: "fill")!)
    convert = try device.makeComputePipelineState(function: library.makeFunction(name: "convert")!)
  }

  struct Pool {
    let offer: EngineSurfacePool
    let surfaces: [IOSurface]
    let source: any MTLTexture
    let slots: [any MTLTexture]

    init(
      device: any MTLDevice, window: UInt64, generation: UInt32 = 1,
      width: Int = 2560, height: Int = 1440
    ) {
      let stride = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4)
      offer = EngineSurfacePool(
        id: SurfaceGeneration(window: window, generation: generation, pool: UUID()),
        producer: getpid(),
        width: width, height: height, bytesPerRow: stride)
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
      descriptor.usage = [.shaderRead, .shaderWrite]
      descriptor.storageMode = .private
      source = device.makeTexture(descriptor: descriptor)!
      descriptor.storageMode = .shared
      descriptor.pixelFormat = .bgra8Unorm
      surfaces = (0..<3).map { _ in
        IOSurface(properties: [
          .width: width, .height: height, .bytesPerRow: stride,
          .bytesPerElement: 4, .pixelFormat: 0x4247_5241,
        ])!
      }
      slots = surfaces.map { device.makeTexture(descriptor: descriptor, iosurface: $0, plane: 0)! }
    }
  }

  func render(_ frame: EngineSurfaceFrame, in pool: Pool) {
    let commands = queue.makeCommandBuffer()!
    for (index, pipeline) in [fill, convert].enumerated() {
      let encoder = commands.makeComputeCommandEncoder()!
      encoder.setComputePipelineState(pipeline)
      encoder.setTexture(pool.source, index: 0)
      if index == 0 {
        var sequence = UInt32(frame.sequence)
        var generation = frame.id.generation
        encoder.setBytes(&sequence, length: 4, index: 0)
        encoder.setBytes(&generation, length: 4, index: 1)
      } else {
        encoder.setTexture(pool.slots[frame.slot], index: 1)
      }
      encoder.dispatchThreads(
        MTLSize(width: pool.offer.width, height: pool.offer.height, depth: 1),
        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
      encoder.endEncoding()
    }
    commands.commit()
    commands.waitUntilCompleted()
    precondition(commands.status == .completed)
  }
}
