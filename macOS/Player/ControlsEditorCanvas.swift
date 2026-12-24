import GameControls
import SwiftUI

/// The last picture of the app with the controls on it.
struct ControlsEditorCanvas: View {
  let model: ControlsEditorModel

  private static let space = "controls-picture"

  var body: some View {
    GeometryReader { proxy in
      let size = fitted(in: proxy.size)
      let warned = Set(model.warnings.flatMap(\.controls))
      ZStack(alignment: .topLeading) {
        picture(size)
        // Mouse-look covers a large area, so it goes under everything else.
        ForEach(stacked) { control in
          let tint = tint(of: control, warned: warned)
          outline(of: control, in: size, tint: tint)
          handles(of: control, in: size, tint: tint)
        }
      }
      .frame(width: size.width, height: size.height)
      .coordinateSpace(.named(Self.space))
      .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
    }
    .padding(12)
    .background(Color.black)
    .environment(\.colorScheme, .dark)
  }

  private var stacked: [Control] {
    let controls = model.draft.controls
    return controls.filter { $0.type == .mouseLook } + controls.filter { $0.type != .mouseLook }
  }

  private func fitted(in space: CGSize) -> CGSize {
    let width = max(0, min(space.width, space.height * model.aspect))
    return CGSize(width: width, height: width / model.aspect)
  }

  @ViewBuilder
  private func picture(_ size: CGSize) -> some View {
    Group {
      if let preview = model.preview {
        Image(nsImage: preview).resizable()
      } else {
        Rectangle()
          .fill(Color(white: 0.16))
          .overlay(alignment: .top) {
            Text("No picture of the app yet")
              .font(.caption)
              .foregroundStyle(.secondary)
              .padding(8)
          }
      }
    }
    .frame(width: size.width, height: size.height)
    .contentShape(Rectangle())
    .onTapGesture { model.selection = nil }
    .accessibilityLabel("Picture of the app")
  }

  private func tint(of control: Control, warned: Set<String>) -> Color {
    if warned.contains(control.id) { return .red }
    return model.selection == control.id ? .accentColor : .white
  }

  private func place(_ point: ControlPoint, in size: CGSize) -> CGPoint {
    CGPoint(x: point.x * size.width, y: point.y * size.height)
  }

  /// The parts of a control that show its reach.
  @ViewBuilder
  private func outline(of control: Control, in size: CGSize, tint: Color) -> some View {
    switch control.kind {
    case .joystick(let body):
      circle(at: body.center, radius: body.radius, in: size, tint: tint)
    case .pinchRotate(let body):
      circle(at: body.center, radius: body.radius, in: size, tint: tint, dash: [6, 4])
    case .mouseLook(let body):
      let region = body.region
      Rectangle()
        .fill(tint.opacity(0.08))
        .strokeBorder(tint.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
        .frame(width: region.width * size.width, height: region.height * size.height)
        .contentShape(Rectangle())
        .gesture(dragging(control, .body, in: size))
        .position(
          x: (region.x + region.width / 2) * size.width,
          y: (region.y + region.height / 2) * size.height)
    case .swipe:
      let points = control.handles(aspect: model.aspect).map { place($0.1, in: size) }
      if points.count == 2 { arrow(from: points[0], to: points[1], tint: tint) }
    case .macro(let body):
      ForEach(body.steps.indices, id: \.self) { index in
        if case .swipe(let from, let to, _) = body.steps[index] {
          arrow(from: place(from, in: size), to: place(to, in: size), tint: tint)
        }
      }
    case .tap, .toggle, .turbo, .fire, .tilt, .shake:
      EmptyView()
    }
  }

  private func circle(
    at center: ControlPoint, radius: Double, in size: CGSize, tint: Color, dash: [CGFloat] = []
  ) -> some View {
    Circle()
      .stroke(tint.opacity(0.85), style: StrokeStyle(lineWidth: 2, dash: dash))
      .frame(width: radius * size.height * 2, height: radius * size.height * 2)
      .position(place(center, in: size))
      .allowsHitTesting(false)
  }

  private func arrow(from start: CGPoint, to end: CGPoint, tint: Color) -> some View {
    Path { path in
      path.move(to: start)
      path.addLine(to: end)
      let angle = atan2(end.y - start.y, end.x - start.x)
      for side in [-0.5, 0.5] {
        path.move(to: end)
        path.addLine(
          to: CGPoint(x: end.x - 14 * cos(angle + side), y: end.y - 14 * sin(angle + side)))
      }
    }
    .stroke(tint, lineWidth: 2)
    .allowsHitTesting(false)
  }

  private func handles(of control: Control, in size: CGSize, tint: Color) -> some View {
    let handles = control.handles(aspect: model.aspect)
    return ForEach(handles.indices, id: \.self) { index in
      let (handle, point) = handles[index]
      marker(for: control, handle: handle, tint: tint)
        .contentShape(Rectangle())
        .gesture(dragging(control, handle, in: size))
        .accessibilityElement()
        .accessibilityLabel(accessibilityName(of: control, handle: handle))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.selection = control.id }
        .position(place(point, in: size))
    }
  }

  private func dragging(_ control: Control, _ handle: ControlHandle, in size: CGSize) -> some Gesture
  {
    DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
      .onChanged { value in
        model.drag(control.id, handle, by: value.translation, in: size)
      }
      .onEnded { _ in model.endDrag() }
  }

  private func accessibilityName(of control: Control, handle: ControlHandle) -> String {
    switch handle {
    case .body: control.label
    case .radius, .corner: "Resize \(control.label)"
    case .end: "End of \(control.label)"
    case .step(let index): "\(control.label) step \(index + 1)"
    case .stepEnd(let index): "End of \(control.label) step \(index + 1)"
    }
  }

  @ViewBuilder
  private func marker(for control: Control, handle: ControlHandle, tint: Color) -> some View {
    switch handle {
    case .body:
      VStack(spacing: 1) {
        Text(control.label.isEmpty ? ControlsEditorNames.type(control.type) : control.label)
          .font(.system(size: 12, weight: .semibold))
        let inputs = summary(of: control)
        if !inputs.isEmpty {
          Text(inputs).font(.system(size: 10)).foregroundStyle(.secondary)
        }
      }
      .lineLimit(1)
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background(.black.opacity(0.65), in: Capsule())
      .overlay(Capsule().strokeBorder(tint, lineWidth: model.selection == control.id ? 2.5 : 1.5))
      .fixedSize()
    case .step(let index), .stepEnd(let index):
      Text("\(index + 1)")
        .font(.system(size: 11, weight: .bold))
        .frame(width: 22, height: 22)
        .background(.black.opacity(0.65), in: Circle())
        .overlay(Circle().strokeBorder(tint, lineWidth: 1.5))
    case .radius, .corner, .end:
      Circle()
        .fill(tint)
        .overlay(Circle().strokeBorder(.black.opacity(0.6), lineWidth: 1))
        .frame(width: 14, height: 14)
        .padding(5)
    }
  }

  private func summary(of control: Control) -> String {
    control.bindingRoles.flatMap { control.bindings(for: $0) }
      .map(ControlsEditorNames.binding)
      .joined(separator: " ")
  }
}
