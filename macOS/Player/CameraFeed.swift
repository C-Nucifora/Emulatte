/*
 Integration requirements for Avo 8758854f and AOSP android-17.0.0_r2

 In engine/hvf/vmm/src/virtio/media.rs, split VIDIOC_QUERYCTRL (36) and
 VIDIOC_G_EXT_CTRLS (71) out of State::ioctl's EINVAL arm. Implement both
 on BOTH functions, even if !present. Android probes facing before formats.

 device/google/cuttlefish/guest/hals/virtio_media/src/common/V4l2Utils.cpp
 finds the exact name LENS_FACING by enumerating with NEXT_CTRL (0x80000000).
 No numeric ID is mandated. Use e.g. driver-private user ID 0x0098f001.
 Return the 68-byte v4l2_queryctrl for that ID or NEXT after a smaller ID.
 Clear NEXT in the reply. Return EINVAL at the end or for unknown IDs.
 Use READ_ONLY (4), INTEGER64 (5), min 0, max 2, step 1, default = current.
 The HAL reads value64 and does not check the advertised type. G_EXT_CTRLS
 must handle which=CUR_VAL (0), count=1, that ID, size=0. On arm64 echo the
 32-byte v4l2_ext_controls and packed 20-byte v4l2_ext_control, with the
 signed little-endian value at payload offset 44. Never follow the pointer.
 See external/virtio-media/driver/{virtio_media_ioctls,scatterlist_builder}.c
 and bionic/libc/kernel/uapi/linux/videodev2.h.

 Use BACK=1 on index 0 (/dev/video1), FRONT=0 on index 1 (/dev/video2).
 system/media/camera/include/system/camera_metadata_tags.h defines these.
 provider/ExternalCameraProvider.cpp skips EXTERNAL=2. With no matching
 control, LensFacingCtrl tests the outer Result, then calls value() on an
 empty optional. Expect a provider abort and restart until this is fixed.

 Install this as /vendor/etc/external_camera_config.xml in the phone product.

 <ExternalCamera>
   <Provider><ignore><id>0</id></ignore></Provider>
   <Device>
     <FpsList><Limit width="1920" height="1080" fpsBound="30.0"/></FpsList>
     <Orientation degree="270"/>
   </Device>
 </ExternalCamera>

 hardware/interfaces/camera/device/default/ExternalCameraUtils.cpp returns
 early without Provider/ignore. Node 0 is loopback (common/V4l2Utils.h).
 device/VirtioMediaCameraDevice.cpp picks the first bound covering the
 width or height, so one row covers VGA, 720p and 1080p. The defaults of
 7.5 and 5 fps discard both engine rates at HD sizes. The same device file
 recommends 270 degrees for a portrait phone instead of the default 0.
 shared/phone/device_vendor.mk inherits shared/camera/device_vendor.mk
 which already includes the .v4l2 provider APEX. Avo's cuttlefish.rs
 selects it at boot only when --cameras is present.
 */
import AVFoundation
import CoreGraphics
import CoreImage
import EngineClient
import Foundation
import ImageIO
import PlayerCore

@MainActor
final class CameraFeed: CameraCaptureSource {
  private let queue = DispatchQueue(label: "Emulatte.camera", qos: .userInitiated)
  private var stream: CameraStream?
  private var observation: NSKeyValueObservation?
  var devicesChanged: (@MainActor () -> Void)?

  private lazy var discovery: AVCaptureDevice.DiscoverySession = {
    let discovery = AVCaptureDevice.DiscoverySession(
      deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
      mediaType: .video, position: .unspecified)
    observation = discovery.observe(\.devices, options: [.new]) { [weak self] _, _ in
      Task { @MainActor in self?.devicesChanged?() }
    }
    return discovery
  }()

  var devices: [CameraDevice] {
    discovery.devices.filter(\.isConnected).map {
      CameraDevice(id: $0.uniqueID, name: $0.localizedName)
    }
  }

  var access: CameraAccess {
    guard let usage = Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") as? String,
      !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return .missingDescription }
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized: return .authorized
    case .notDetermined: return .undetermined
    default: return .denied
    }
  }

  func requestAccess() async -> Bool {
    guard access == .undetermined else { return access == .authorized }
    return await AVCaptureDevice.requestAccess(for: .video)
  }

  func start(_ request: CameraRequest, failed: @escaping @MainActor @Sendable () -> Void) {
    guard access == .authorized, let socket = CameraSocket() else { return failed() }
    let next = CameraStream(request: request, socket: socket, queue: queue) { [weak self] in
      guard let self else { return }
      if self.devices.contains(where: { $0.id == request.deviceID }) {
        failed()
      } else {
        self.devicesChanged?()
      }
    }
    stream = next
    queue.async { next.start() }
  }

  func stop() {
    stream?.cancel()
    stream = nil
  }
}

// The session, delegate and encoder run on one serial queue. Only socket
// cancellation crosses queues, so a blocked send cannot keep the camera on.
private final class CameraStream: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
  @unchecked Sendable
{
  private let request: CameraRequest
  private let socket: CameraSocket
  private let queue: DispatchQueue
  private let failed: @MainActor @Sendable () -> Void
  private var session: AVCaptureSession?
  private var observer: NSObjectProtocol?
  private lazy var context = CIContext()
  private var rate: CameraFrameRate
  // Keep fine edges legible for QR codes while leaving room in sizeimage.
  // The 0.85 is a guess.
  private static let jpegQuality = 0.85

  init(
    request: CameraRequest, socket: CameraSocket, queue: DispatchQueue,
    failed: @escaping @MainActor @Sendable () -> Void
  ) {
    self.request = request
    self.socket = socket
    self.queue = queue
    self.failed = failed
    rate = CameraFrameRate(format: request.format)
  }

  func start() {
    guard socket.connect(path: request.controlPath),
      AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
      let device = AVCaptureDevice(uniqueID: request.deviceID), device.isConnected,
      let input = try? AVCaptureDeviceInput(device: device)
    else { return fail() }
    let session = AVCaptureSession()
    let output = AVCaptureVideoDataOutput()
    // Live video: a late frame is worth less than the next one.
    output.alwaysDiscardsLateVideoFrames = true
    guard session.canAddInput(input) else { return fail() }
    session.addInput(input)
    // The engine takes 640x480, 1280x720 and 1920x1080. VGA is scaled and cropped from 720p.
    let preset: AVCaptureSession.Preset = request.format.height == 1080 ? .hd1920x1080 : .hd1280x720
    if session.canSetSessionPreset(preset) { session.sessionPreset = preset }
    guard session.canAddOutput(output) else { return fail() }
    session.addOutput(output)
    output.setSampleBufferDelegate(self, queue: queue)
    if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
      connection.automaticallyAdjustsVideoMirroring = false
      connection.isVideoMirrored = false
    }
    self.session = session
    observer = NotificationCenter.default.addObserver(
      forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
    ) { [weak self] _ in self?.fail() }
    guard !socket.cancelled else { return }
    session.startRunning()
    if !session.isRunning { fail() }
  }

  func cancel() {
    socket.cancel()
    queue.async {
      if let observer = self.observer { NotificationCenter.default.removeObserver(observer) }
      self.observer = nil
      self.session?.stopRunning()
      self.session = nil
    }
  }

  private func fail() {
    guard !socket.cancelled else { return }
    socket.cancel()
    Task { @MainActor [failed] in failed() }
  }

  func captureOutput(
    _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard !socket.cancelled,
      rate.accepts(seconds: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds),
      let pixels = CMSampleBufferGetImageBuffer(sampleBuffer)
    else { return }
    // Android rotates the sensor image 270 degrees clockwise for portrait.
    // Undo that rotation here. Leave selfie mirroring to the Android app.
    let image = CIImage(cvPixelBuffer: pixels).oriented(.right)
    let format = request.format
    let target = CGRect(x: 0, y: 0, width: format.width, height: format.height)
    let scale = max(target.width / image.extent.width, target.height / image.extent.height)
    let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let centered = scaled.transformed(by: CGAffineTransform(
      translationX: target.midX - scaled.extent.midX, y: target.midY - scaled.extent.midY))
    let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
    guard let jpeg = context.jpegRepresentation(
      of: centered.cropped(to: target), colorSpace: CGColorSpaceCreateDeviceRGB(),
      options: [quality: Self.jpegQuality])
    else { return fail() }
    guard jpeg.count <= format.maximumJPEGBytes else { return }
    guard let packet = try? EngineCommand.cameraFrame(request.facing, format: format, jpeg: jpeg),
      socket.write(packet)
    else { return fail() }
  }
}
