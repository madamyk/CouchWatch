import SwiftUI
import CouchWatch

struct HomeVisitTracking: View {
    @ObservedObject var monitor: Monitor
    @Environment(\.dogPalette) private var palette
    @State private var hovering = false
    @State private var reading = false
    @State private var presented = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VisitTrackingSettings(monitor: monitor)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .accessibilityAction(named: "Show area visit tracking details") { presented = true }
                .popover(isPresented: $presented, arrowEdge: .bottom) {
                    SavedAreaDetails(areas: monitor.savedAreas, tracking: monitor.trackingEnabled)
                        .contentShape(Rectangle())
                        .onHover { reading = $0 }
                        .onDisappear { reading = false }
                }
                // Give the pointer time to cross the gap into the popover.
                .task(id: hovering || reading) {
                    let show = hovering || reading
                    guard show != presented else { return }
                    try? await Task.sleep(for: .milliseconds(show ? 300 : 200))
                    if !Task.isCancelled { presented = show }
                }

            if monitor.hasSavedView {
                areaCount
            }
        }
    }

    private var areaCount: some View {
        let areas = monitor.savedAreas
        return HStack(spacing: 8) {
            HStack(spacing: -3) {
                ForEach(areas.prefix(3)) { area in
                    Circle().fill(Accent(area.color).color)
                        .overlay(Circle().strokeBorder(palette.surface, lineWidth: 1))
                        .frame(width: 11, height: 11)
                }
            }
            .frame(width: 20)
            .accessibilityHidden(true)
            Text(areas.count == 1 ? "1 area defined" : "\(areas.count) areas defined")
                .font(.callout).foregroundStyle(.primary.opacity(0.74))
        }
        .frame(height: 24)
    }
}

struct SavedAreaDetails: View {
    let areas: [WatchArea]
    let tracking: Bool
    @AppStorage("mirrorPreview") private var mirrored = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(areas.isEmpty ? "Track area visits" : "Watch areas").font(.headline)
            if !areas.isEmpty {
                HStack(spacing: 14) {
                    layout
                    ViewThatFits(in: .vertical) {
                        names
                        ScrollView { names }.frame(height: 116)
                    }
                    .frame(maxHeight: 116)
                }
                Divider()
            }
            Text(tracking
                 ? "Two consecutive sightings in an area start a visit. Checks speed up with movement and slow down when your dog rests."
                 : "Area visit tracking is off. Turn on Track area visits to record when your dog enters or leaves a marked area.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.leading)
        .padding(16).frame(width: 310)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var names: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(areas) { area in
                HStack(spacing: 7) {
                    Circle().fill(Accent(area.color).color)
                        .overlay(Circle().strokeBorder(.primary.opacity(0.18)))
                        .frame(width: 9, height: 9)
                    Text(area.name).font(.callout.weight(.medium)).lineLimit(1).help(area.name)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // Only stored geometry is drawn here. Standby never needs a camera frame.
    private var layout: some View {
        Canvas { context, size in
            let transform = PreviewTransform(mirrored: mirrored)
            for area in areas {
                var outline = Path()
                outline.addLines(area.seat.corners.map {
                    let p = transform.point($0)
                    return CGPoint(x: p.x * size.width, y: p.y * size.height)
                })
                outline.closeSubpath()
                let tint = Accent(area.color).color
                context.fill(outline, with: .color(tint.opacity(0.35)))
                context.stroke(outline, with: .color(tint), lineWidth: 1.5)
            }
        }
        .padding(5)
        .frame(width: 122, height: 73)
        .background(Color(red: 0.1, green: 0.12, blue: 0.15), in: RoundedRectangle(cornerRadius: 9))
        .accessibilityHidden(true)
    }
}
