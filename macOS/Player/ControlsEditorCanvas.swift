import AppKit
import CoreGraphics
import GameControls
import SwiftUI

/// The editor and the live window share the same controls and outlines.
struct ControlsEditorCanvas: View {
  let model: ControlsEditorModel
  var live = false

  private static let space = "controls-picture"

  var body: some View {
    GeometryReader { proxy in
      let size = live ? proxy.size : model.canvas.fitted(in: proxy.size)
      let warned = Set(model.warnings.flatMap(\.controls))
      ZStack(alignment: .topLeading) {
        if live { Color.clear } else { picture(size) }
        if !model.guides.isEmpty {
          alignmentGuides
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        // Mouse-look covers a large area, so it goes under everything else.
        ForEach(model.draft.stackedControls) { control in
          let fit = model.fit(control)
          let hasWarning = warned.contains(control.id)
          let tint: Color = hasWarning ? .red : (model.selection == control.id ? .accentColor : .white)
          outline(of: fit, in: size, tint: tint)
          handles(of: fit, in: size, tint: tint, warned: hasWarning)
        }
      }
      .frame(width: size.width, height: size.height)
      .overlay {
        if let problem = model.alignmentProblem {
          Text(problem)
            .font(.callout)
            .padding(8)
            .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 6))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        } else if live, let selected = model.selected {
          let fit = model.fit(selected)
          if let note = ControlsEditorNames.adjustment(fit), let position = fit.handles.first?.1 {
            Text(note)
              .font(.callout)
              .padding(6)
              .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 6))
              .padding(.vertical, 48)
              .frame(maxHeight: .infinity, alignment: position.y < 0.5 ? .bottom : .top)
              .allowsHitTesting(false)
              .accessibilityHidden(true)
          }
        }
      }
      .coordinateSpace(.named(Self.space))
      .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
    }
    .padding(live ? 0 : 12)
    .background(live ? Color.clear : Color.black)
    .environment(\.colorScheme, .dark)
  }

  private var alignmentGuides: some View {
    let guides = model.guides.compactMap { guide -> (ControlAxis, ControlPoint, String)? in
      guard let other = model.draft.controls.first(where: { $0.id == guide.reference }),
        let center = other.alignmentCenter(aspect: model.aspect)
      else { return nil }
      return (guide.axis, center, ControlsEditorNames.handle(.body, of: other))
    }
    return Canvas { context, size in
      let picture = ControlPlacement(size: size)
      for (axis, center, name) in guides {
        let p = picture.position(center)
        let row = axis == .row
        var line = Path()
        line.move(to: row ? CGPoint(x: 0, y: p.y) : CGPoint(x: p.x, y: 0))
        line.addLine(to: row ? CGPoint(x: size.width, y: p.y) : CGPoint(x: p.x, y: size.height))
        context.stroke(line, with: .color(.black), style: StrokeStyle(lineWidth: 3, dash: [6, 4]))
        context.stroke(line, with: .color(.white), style: StrokeStyle(lineWidth: 1, dash: [6, 4]))

        // Put the tick and label on the side with more room, clear of the marker.
        let dx: CGFloat = p.x < size.width / 2 ? 1 : -1
        let dy: CGFloat = p.y < size.height / 2 ? 1 : -1
        let tick = row ? CGPoint(x: p.x + dx * 54, y: p.y) : CGPoint(x: p.x, y: p.y + dy * 28)
        var mark = Path()
        mark.move(to: row ? CGPoint(x: tick.x, y: tick.y - 5) : CGPoint(x: tick.x - 5, y: tick.y))
        mark.addLine(to: row ? CGPoint(x: tick.x, y: tick.y + 5) : CGPoint(x: tick.x + 5, y: tick.y))
        context.stroke(mark, with: .color(.black), lineWidth: 3)
        context.stroke(mark, with: .color(.white), lineWidth: 1)

        var label = context.resolve(Text(name).font(.caption.bold()))
        label.shading = .color(.white)
        let extent = label.measure(in: size)
        let width = min(size.width, extent.width + 12)
        let height = min(size.height, extent.height + 6)
        let x = tick.x + (row ? 0 : dx * (width / 2 + 8))
        let y = tick.y + (row ? dy * (height / 2 + 8) : 0)
        let box = CGRect(
          x: min(max(0, x - width / 2), size.width - width),
          y: min(max(0, y - height / 2), size.height - height), width: width, height: height)
        context.fill(Path(roundedRect: box, cornerRadius: 5), with: .color(.black))
        context.draw(label, in: box.insetBy(dx: 6, dy: 3))
      }
    }
  }

  private func picture(_ size: CGSize) -> some View {
    Rectangle()
      .fill(Color(white: 0.16))
      .frame(width: size.width, height: size.height)
      .contentShape(Rectangle())
      .onTapGesture { model.selection = nil }
      .accessibilityLabel("Game controls canvas")
  }

  private func place(_ point: ControlPoint, in size: CGSize) -> CGPoint {
    ControlPlacement(size: size).position(point)
  }

  /// The parts of a control that show its reach.
  @ViewBuilder
  private func outline(of fit: ControlFit, in size: CGSize, tint: Color) -> some View {
    let control = fit.control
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
      let points = fit.handles.map { place($0.1, in: size) }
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

  private func handles(
    of fit: ControlFit, in size: CGSize, tint: Color, warned: Bool
  ) -> some View {
    let control = fit.control
    let handles = fit.handles
    let note = ControlsEditorNames.adjustment(fit)
    return ForEach(handles.indices, id: \.self) { index in
      let (handle, point) = handles[index]
      let target = PlacementTarget(control.id, handle)
      let active = live && model.placementTarget == target
      marker(for: control, handle: handle, tint: tint)
        .overlay {
          if active { RoundedRectangle(cornerRadius: 6).stroke(.yellow, lineWidth: 2).padding(-3) }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { extent in
          if live { model.markerSizes[target] = extent }
        }
        .overlay(alignment: .topTrailing) {
          // Macros have numbered steps instead of a body. Mark the first handle of either.
          if index == 0 && (warned || note != nil) {
            Image(systemName: warned ? "exclamationmark.triangle.fill" : "info.circle.fill")
              .foregroundStyle(warned ? Color.yellow : Color.white)
              .padding(3).background(.black, in: Circle())
              .offset(x: 9, y: -9)
              .allowsHitTesting(false)
          }
        }
        .contentShape(Rectangle())
        .gesture(dragging(control, handle, in: size))
        .accessibilityElement()
        .accessibilityLabel(ControlsEditorNames.handle(handle, of: control))
        .accessibilityValue(value(at: point, warned: warned, note: live ? nil : note))
        .accessibilityHint(live ? (note ?? "") : "")
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
          if live { model.select(target) } else { model.selection = control.id }
        }
        .position(live ? ControlPlacement(size: size).grip(point) : place(point, in: size))
    }
  }

  private func dragging(_ control: Control, _ handle: ControlHandle, in size: CGSize) -> some Gesture
  {
    DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
      .onChanged { value in
        model.drag(
          control.id, handle, by: value.translation, in: size,
          option: NSEvent.modifierFlags.contains(.option))
      }
      .onEnded { _ in model.endDrag() }
  }

  private func value(at point: ControlPoint, warned: Bool, note: String?) -> String {
    var parts: [String] = []
    if warned { parts.append("Warning") }
    if live || note != nil { parts.append(ControlsEditorNames.position(point)) }
    if let note { parts.append(note) }
    return parts.joined(separator: ". ")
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
