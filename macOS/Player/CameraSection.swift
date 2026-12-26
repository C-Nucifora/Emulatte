import EngineClient
import PlayerCore
import SwiftUI

struct CameraSection: View {
  @ObservedObject var session: RuntimeManager
  @ObservedObject var camera: CameraSharing

  var body: some View {
    Section {
      Toggle("Share Mac camera", isOn: Binding(
        get: { camera.isOn || camera.requesting },
        set: { camera.setEnabled($0) }
      ))
      .disabled(!session.ownsEngine || (!session.ready && session.phase != .paused)
        || (session.phase == .paused && !camera.isOn))

      Picker("Mac camera", selection: Binding(
        get: { camera.settings.deviceID ?? "" },
        set: { camera.select(deviceID: $0) }
      )) {
        if let id = camera.settings.deviceID {
          if !camera.devices.contains(where: { $0.id == id }) {
            Text("Disconnected").tag(id)
          }
        } else {
          Text("No camera selected").tag("")
        }
        ForEach(camera.devices) { device in
          Text(device.name).tag(device.id)
        }
      }
      .disabled(!session.ready || !session.ownsEngine || camera.devices.isEmpty)

      Picker("Android camera", selection: Binding(
        get: { camera.settings.facing },
        set: { camera.select(facing: $0) }
      )) {
        Text("Front").tag(EngineCamera.front)
        Text("Back").tag(EngineCamera.back)
      }
      .disabled(!session.ready || !session.ownsEngine)
      Text(session.settings.mode == .attach ? "Available with the local engine only." : camera.status)
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if let error = camera.saveError {
        Text(error).foregroundStyle(.red)
        if camera.needsDisableSave {
          Button("Retry Save") { camera.setEnabled(false) }
        }
      }
    } header: {
      Text("Camera")
    } footer: {
      Text("Restart Android after enabling sharing or changing sides. The Mac camera turns on only when Android opens it. Pausing or stopping Android stops capture.")
    }
  }
}
