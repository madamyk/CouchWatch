import SwiftUI
import CouchWatch

extension Monitor {
    func removeArea(_ id: UUID) {
        guard phase == .preparing, areas.count > 1 else { return }
        areas.removeAll { $0.id == id }
        if selectedArea == id { selectedArea = areas[0].id }
    }

    func addArea(_ seat: Seat) {
        guard seat.valid, phase == .preparing else { return }
        let colors = [0x82EBC4, 0xFFA769, 0x83B5FF, 0xE69DEE, 0xF5D867, 0x7CE4F3]
        let color = colors.first { color in !areas.contains { $0.color == color } } ?? colors[areas.count % colors.count]
        let names = Set(areas.map { $0.name.lowercased() })
        var name = "Bed"
        var index = areas.count + 1
        while names.contains(name.lowercased()) { name = "Area \(index)"; index += 1 }
        let area = WatchArea(name: name, color: color, seat: seat)
        areas.append(area)
        selectedArea = area.id
        drawing = false
    }
}

struct AreaEditor: View {
    @ObservedObject var monitor: Monitor
    @Environment(\.dogPalette) private var palette
    @FocusState private var editing: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Watch areas").font(.headline)
                    .help("At least 50% of the dog’s box must be inside one area. The largest overlap wins.")
                Spacer()
                if !monitor.drawing {
                    Button {
                        editing = nil
                        monitor.drawing = true
                    } label: {
                        Label("Draw", systemImage: "square.dashed")
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8).frame(height: 26)
                            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain).disabled(monitor.image == nil)
                    .accessibilityLabel("Draw area").help("Draw a custom rectangle")
                }
                Button {
                    editing = nil
                    if monitor.drawing {
                        monitor.drawing = false
                    } else {
                        monitor.addArea(.suggested(in: monitor.areas))
                    }
                } label: {
                    Label(monitor.drawing ? "Cancel" : "Add area", systemImage: monitor.drawing ? "xmark" : "plus")
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 8).frame(height: 26)
                        .background(palette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).disabled(monitor.image == nil)
            }
            .font(.callout.weight(.semibold))
            if !WatchArea.valid(monitor.areas) {
                Text("Give every area a unique name.").foregroundStyle(.orange)
            } else if monitor.drawing {
                Text("Drag a rectangle in the camera view.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 9) {
                ForEach($monitor.areas) { $area in
                    let id = area.id
                    let selected = id == monitor.selectedArea && !monitor.drawing
                    let highlight = Accent(area.color).readable(dark: palette.dark).color
                    HStack(spacing: 8) {
                        ColorPicker("Area color", selection: Binding(
                            get: { Accent(area.color).color },
                            set: { if let color = Accent($0) { area.color = color.value } }
                        ), supportsOpacity: false)
                        .labelsHidden()
                        .frame(width: 16, height: 16).clipShape(Circle())
                        .overlay(Circle().strokeBorder(.primary.opacity(0.18)).allowsHitTesting(false))
                        .frame(width: 20, height: 20).contentShape(Rectangle())
                        .help("Choose area color")
                        TextField("Area name", text: Binding(get: { area.name },
                            set: { area.name = String($0.prefix(24)) }))
                            .textFieldStyle(.plain).fontWeight(.medium)
                            .focused($editing, equals: area.id)
                            .onSubmit { editing = nil }
                        if monitor.areas.count > 1 {
                            Button {
                                editing = nil
                                monitor.removeArea(id)
                            } label: { Image(systemName: "trash").frame(width: 20, height: 20) }
                            .buttonStyle(.borderless).foregroundStyle(.secondary)
                            .accessibilityLabel("Remove " + area.name)
                        }
                    }
                    .padding(.horizontal, 12).frame(height: 40)
                    .background(selected ? highlight.opacity(0.12) : palette.subtle, in: RoundedRectangle(cornerRadius: 11))
                    .overlay {
                        RoundedRectangle(cornerRadius: 11).strokeBorder(selected ? highlight.opacity(0.55) : .clear)
                            .allowsHitTesting(false)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { select(id) }
                    .id(id)
                }
            }
        }
        .onChange(of: editing) { _, id in if let id { select(id) } }
    }

    private func select(_ id: UUID) {
        guard monitor.areas.contains(where: { $0.id == id }) else { return }
        monitor.selectedArea = id
        monitor.drawing = false
    }
}

// Reflection is its own inverse. Keep all stored geometry in camera coordinates,
// mapping only the displayed shapes and the incoming pointer gestures.
struct PreviewTransform {
    let mirrored: Bool

    func point(_ point: CGPoint, width: CGFloat = 1) -> CGPoint {
        mirrored ? CGPoint(x: width - point.x, y: point.y) : point
    }

    func translation(_ delta: CGSize) -> CGSize {
        mirrored ? CGSize(width: -delta.width, height: delta.height) : delta
    }

    func box(_ rect: CGRect) -> CGRect {
        mirrored ? CGRect(x: 1 - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
    }
}

struct AreaOverlay: View {
    @ObservedObject var monitor: Monitor
    let transform: PreviewTransform
    @State private var draft: CGRect?
    @State private var moving: Seat?
    @Environment(\.dogPalette) private var palette
    private var editing: Bool { monitor.phase == .preparing && !monitor.startingApprovedWatch }
    private let space = "areaCanvas"

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack(alignment: .topLeading) {
                ForEach($monitor.areas) { $area in
                    region($area, size: size)
                        .zIndex(monitor.selectedArea == area.id ? 1 : 0)
                }
                if monitor.fresh {
                    if let dog = monitor.latest.previewBox(at: Date()) {
                        dogBox(transform.box(dog), size: size).allowsHitTesting(false).zIndex(2)
                    } else if monitor.phase == .armed {
                        Label(monitor.latest.assessment == .unavailable ? "Retrying detection" :
                                "Scanning for a dog", systemImage: "viewfinder")
                            .font(.caption.bold()).foregroundStyle(.white)
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .background(.black.opacity(0.75), in: Capsule())
                            .padding(12).allowsHitTesting(false).zIndex(2)
                    }
                }
                if editing && monitor.drawing {
                    Rectangle().fill(.black.opacity(0.12)).contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named(space))
                            .onChanged { drag in draft = rect(drag, size) }
                            .onEnded { drag in
                                draft = nil
                                let start = transform.point(drag.startLocation, width: size.width)
                                let end = transform.point(drag.location, width: size.width)
                                monitor.addArea(Seat.drawing(from: start, to: end, in: size))
                            })
                        .zIndex(3)
                    if let draft {
                        let shape = RoundedRectangle(cornerRadius: 6)
                        shape.fill(palette.fill.opacity(0.13))
                            .overlay {
                                shape.stroke(palette.fill, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [6, 7]))
                                    .shadow(color: palette.onFill.opacity(0.6), radius: 1)
                            }
                            .frame(width: draft.width, height: draft.height).position(x: draft.midX, y: draft.midY)
                            .allowsHitTesting(false).zIndex(4)
                    }
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .coordinateSpace(name: space)
            .onChange(of: monitor.drawing) { _, _ in draft = nil }
        }
    }

    private func rect(_ drag: DragGesture.Value, _ size: CGSize) -> CGRect {
        let x = min(size.width, max(0, drag.location.x)), y = min(size.height, max(0, drag.location.y))
        return CGRect(x: min(x, drag.startLocation.x), y: min(y, drag.startLocation.y),
                      width: abs(x - drag.startLocation.x), height: abs(y - drag.startLocation.y))
    }

    @ViewBuilder private func region(_ binding: Binding<WatchArea>, size: CGSize) -> some View {
        let area = binding.wrappedValue
        let color = Accent(area.color)
        let points = area.seat.corners.map { point in
            let displayed = transform.point(point)
            return CGPoint(x: displayed.x * size.width, y: displayed.y * size.height)
        }
        let path = Path { p in p.addLines(points); p.closeSubpath() }
        let active = editing && !monitor.drawing && area.id == monitor.selectedArea
        path.fill(color.color.opacity(editing ? (active ? 0.13 : 0.06) : 0.04))
            .contentShape(path)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(space))
                .onChanged { drag in
                    if moving == nil { moving = area.seat; monitor.selectedArea = area.id }
                    if let moving {
                        let delta = transform.translation(drag.translation)
                        binding.wrappedValue.seat = moving.moved(x: delta.width / size.width,
                                                               y: delta.height / size.height)
                    }
                }.onEnded { _ in moving = nil })
            .allowsHitTesting(editing)
        let lineWidth: CGFloat = active ? 2 : 1.25
        path.stroke(color.foreground.opacity(0.45), lineWidth: lineWidth + 1.5)
            .allowsHitTesting(false)
        path.stroke(color.color, lineWidth: lineWidth)
            .allowsHitTesting(false)

        // Anchor to the displayed left end of the top edge, including in mirrored previews.
        let bounds = path.boundingRect
        let left = min(points[0].x, points[1].x)
        let x = min(left + 15, max(0, size.width - 80))
        let width = min(140, size.width - x)
        let y = bounds.minY >= 33 ? bounds.minY - 19
            : bounds.maxY + 33 <= size.height ? bounds.maxY + 19 : bounds.minY + 19
        Text(area.name).font(.caption.bold()).lineLimit(1).foregroundStyle(color.foreground)
            .padding(.horizontal, editing ? 8 : 9).padding(.vertical, 4)
            .background(color.color, in: Capsule())
            .shadow(color: .black.opacity(0.24), radius: 3, y: 1)
            .frame(width: width, alignment: .leading)
            .position(x: x + width / 2,
                      y: min(size.height - 14, max(14, y)))
            .allowsHitTesting(false)
        if active {
            ForEach(points.indices, id: \.self) { i in
                let a = points[i], b = points[(i + 1) % points.count]
                let length = hypot(b.x - a.x, b.y - a.y)
                Capsule().fill(.white).overlay(Capsule().stroke(.black.opacity(0.42), lineWidth: 1))
                    .shadow(radius: 1).frame(width: min(19, length * 0.4), height: 5)
                    .frame(width: length, height: 22).contentShape(Rectangle())
                    .rotationEffect(.radians(atan2(b.y - a.y, b.x - a.x)))
                    .position(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(space))
                        .onChanged { drag in
                            if moving == nil { moving = area.seat }
                            let delta = transform.translation(drag.translation)
                            if let seat = moving?.resizing(edge: i, by: delta, in: size) {
                                binding.wrappedValue.seat = seat
                            }
                        }.onEnded { _ in moving = nil })
                    .accessibilityLabel("\(area.name) edge \(i + 1)")
            }
            ForEach(points.indices, id: \.self) { i in
                Circle().fill(color.color).overlay(Circle().stroke(.white, lineWidth: 2))
                    .frame(width: 11, height: 11)
                    .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                    .frame(width: 30, height: 30).contentShape(Rectangle()).position(points[i])
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(space)).onChanged { drag in
                        if moving == nil { moving = area.seat }
                        let target = transform.point(drag.location, width: size.width)
                        binding.wrappedValue.seat = binding.wrappedValue.seat.resizing(corner: i, to: target, in: size)
                    }.onEnded { _ in moving = nil }).accessibilityLabel("\(area.name) corner \(i+1)")
            }
        }
    }

    @ViewBuilder private func dogBox(_ dog: CGRect, size: CGSize) -> some View {
        let match = monitor.areaMatch
        let tracking = monitor.latest.trackedBox != nil
        let tint: Color = tracking ? Color(red: 0.29, green: 0.85, blue: 1) : match.area == nil ? .yellow : .green
        AnimalOutline(tint: tint)
            .frame(width: dog.width * size.width, height: dog.height * size.height)
            .position(x: dog.midX * size.width, y: dog.midY * size.height)
        let top = dog.minY * size.height
        let y = top > 28 ? top - 14 : min(size.height - 13, dog.maxY * size.height + 14)
        let width = min(size.width, 240)
        HStack(spacing: 5) {
            if tracking {
                Label("Tracking shape", systemImage: "viewfinder").foregroundStyle(tint)
            } else {
                if let score = monitor.dogScore {
                    Text("\(monitor.animalName ?? "Pet") \(score.formatted(.percent.precision(.fractionLength(1))))").fixedSize()
                    Text("·")
                }
                if let best = match.best {
                    Text("\(match.percent)% in \(best.name)").foregroundStyle(tint).lineLimit(1)
                } else {
                    Text("0% overlap").foregroundStyle(tint)
                }
            }
        }
        .font(.caption.bold().monospacedDigit()).foregroundStyle(.white)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(.black.opacity(0.82), in: Capsule())
        .frame(maxWidth: width)
        .position(x: min(size.width - width / 2, max(width / 2, dog.midX * size.width)), y: y)
    }
}

private struct AnimalOutline: View {
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            let path = Self.outline(in: proxy.size)
            path.stroke(.black.opacity(0.52), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .overlay {
                    path.stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                }
        }
    }

    private static func outline(in size: CGSize) -> Path {
        let w = size.width, h = size.height
        let arm = min(19, min(w, h) * 0.3)
        let radius = arm * 0.6
        var path = Path()
        for x in [CGFloat.zero, w] {
            for y in [CGFloat.zero, h] {
                let end = CGPoint(x: x, y: y == 0 ? arm : h - arm)
                path.move(to: CGPoint(x: x == 0 ? arm : w - arm, y: y))
                path.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: end, radius: radius)
                path.addLine(to: end)
            }
        }

        // Fit whole dashes between the corners, leaving equal gaps at both ends.
        func edge(length: CGFloat, point: (CGFloat) -> CGPoint) {
            let span = length - 2 * arm
            let count = max(0, Int((span - 7) / 13))
            let gap = (span - CGFloat(count) * 6) / CGFloat(count + 1)
            for i in 0..<count {
                let start = arm + gap + CGFloat(i) * (6 + gap)
                path.move(to: point(start))
                path.addLine(to: point(start + 6))
            }
        }
        for y in [CGFloat.zero, h] { edge(length: w) { CGPoint(x: $0, y: y) } }
        for x in [CGFloat.zero, w] { edge(length: h) { CGPoint(x: x, y: $0) } }
        return path
    }
}
