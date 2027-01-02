import SwiftUI
import AVFoundation
import CouchWatch

extension DogSound.Kind {
    var symbol: String {
        switch self {
        case .bark: "waveform"
        case .whimper: "wave.3.right"
        case .howl: "moon.stars.fill"
        case .talk: "mic.fill"
        case .video: "video.fill"
        }
    }

    func tint(_ palette: DogPalette) -> Color {
        switch self {
        case .bark, .talk, .video: palette.accent
        case .whimper: Accent(palette.dark ? 0x78DBEC : 0x08798D).color
        case .howl: Accent(palette.dark ? 0xBDAAFF : 0x7044C8).color
        }
    }
}

/// Adjacent sounds share a target only when there isn't space to show both.
/// The playhead always uses the original time, including at the edges of the track.
struct SoundMarker: Identifiable {
    let x: CGFloat
    let sounds: ArraySlice<DogSound>
    var id: Date { sounds[sounds.startIndex].time }

    static func layout(_ sounds: [DogSound], chart: VisitTimeline, width: CGFloat) -> [Self] {
        func center(_ sound: DogSound) -> CGFloat {
            let ideal = width * chart.fraction(at: sound.time)
            let inset = min(18, width / 2)
            return min(width - inset, max(inset, ideal))
        }
        var markers: [Self] = []
        var i = 0
        while i < sounds.count {
            let x = center(sounds[i])
            var end = i + 1
            while end < sounds.count && center(sounds[end]) - x < 36 { end += 1 }
            markers.append(Self(x: x, sounds: sounds[i..<end]))
            i = end
        }
        return markers
    }

    func firstPhoto(at time: Date) -> DogSound.Photo? {
        sounds.first(where: { $0.time == time })?.photo
    }

    func next(after selection: TimelineSelection?) -> Date {
        if case .time(let date) = selection, let index = sounds.firstIndex(where: { $0.time == date }),
           index + 1 < sounds.endIndex { return sounds[index + 1].time }
        return id
    }
}

struct TimelineBadge: View {
    static let diameter: CGFloat = 24
    let symbol: String
    let tint: Color
    var active = false
    @Environment(\.dogPalette) private var palette

    var body: some View {
        ZStack {
            let shape = Circle()
            shape.fill(palette.surface)
            shape.fill(tint.opacity(active ? 0.32 : 0.15))
            shape.strokeBorder(tint.opacity(active ? 1 : 0.42), lineWidth: active ? 1.5 : 1)
            Image(systemName: symbol).font(.system(size: 12, weight: .bold))
        }
        .foregroundStyle(tint)
        .frame(width: Self.diameter, height: Self.diameter)
    }
}

struct SoundBadge: View {
    let marker: SoundMarker
    let active: Bool
    @Environment(\.dogPalette) private var palette
    var body: some View {
        let first = marker.sounds[marker.sounds.startIndex].kind
        let kind: DogSound.Kind = marker.sounds.first { $0.kind.isMessage }?.kind ?? first
        let tint = marker.sounds.allSatisfy { $0.kind == kind } ? kind.tint(palette) : palette.accent
        TimelineBadge(symbol: kind.symbol, tint: tint, active: active)
        .overlay(alignment: .topTrailing) {
            if marker.sounds.count > 1 {
                Text(marker.sounds.count > 99 ? "99+" : String(marker.sounds.count))
                    .font(.system(size: 9, weight: .heavy, design: .rounded)).monospacedDigit()
                    .foregroundStyle(palette.surface)
                    .padding(.horizontal, 3).frame(minWidth: 14, minHeight: 14)
                    .background(tint, in: Capsule())
                    .overlay(Capsule().stroke(palette.surface, lineWidth: 1.5))
                    .offset(x: 6, y: -4)
            }
        }
        .accessibilityHidden(true)
    }
}

@MainActor private final class ClipPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playing: UUID?
    @Published var failed = false
    private var audio: AVAudioPlayer?
    private var loading: Task<Void, Never>?

    func stop() {
        loading?.cancel()
        audio?.stop()
        audio = nil
        playing = nil
    }

    func toggle(_ id: UUID, monitor: Monitor) {
        let wasPlaying = playing == id
        stop()
        guard !wasPlaying else { return }
        loading = Task { [weak self, db = monitor.history] in
            let data = try? await monitor.worker.read { try db?.soundClip(id, includeArchived: true) }
            guard let self, !Task.isCancelled else { return }
            guard let data, let player = try? AVAudioPlayer(data: data) else { self.failed = true; return }
            player.delegate = self
            guard player.play() else { self.failed = true; return }
            self.audio = player
            self.playing = id
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.audio === player else { return }
            self.stop()
            self.failed = !flag
        }
    }
}

struct SoundList: View {
    let sounds: [DogSound]
    let monitor: Monitor
    @StateObject private var player = ClipPlayer()
    @Binding var pinned: TimelineSelection?
    @Environment(\.dogPalette) private var palette

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(sounds.reversed()) { sound in
                        let selected = pinned == .time(sound.time)
                        HStack(spacing: 8) {
                            Button { pinned = .time(sound.time) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: sound.kind.symbol).frame(width: 20)
                                        .foregroundStyle(sound.kind.tint(palette))
                                    Text(sound.kind.title).fontWeight(.medium)
                                    Spacer()
                                    if sound.photo != nil {
                                        Image(systemName: "camera.fill").foregroundStyle(palette.accent)
                                            .accessibilityLabel("Dog photo available")
                                    }
                                    Text(sound.time.preciseTime).monospacedDigit().foregroundStyle(.secondary)
                                }.contentShape(Rectangle()).frame(minHeight: 32)
                            }
                            if let clip = sound.clipID {
                                let active = player.playing == clip
                                let action = active ? "Stop clip" : "Play clip"
                                Button {
                                    pinned = .time(sound.time)
                                    player.toggle(clip, monitor: monitor)
                                } label: {
                                    Image(systemName: active ? "stop.fill" : "play.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                        .frame(width: 30, height: 30)
                                        .foregroundStyle(palette.accent)
                                        .background(palette.accent.opacity(0.16), in: Circle())
                                }
                                .accessibilityLabel(action + " · " + sound.kind.title + " · " + sound.time.preciseTime)
                                .help(action)
                            } else {
                                Button { pinned = .time(sound.time) } label: {
                                    Image(systemName: "chevron.right").font(.caption).frame(width: 30, height: 30)
                                        .contentShape(Rectangle())
                                }.accessibilityLabel("Show episode")
                            }
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 12).padding(.trailing, 7).padding(.vertical, 6)
                        .background(selected ? palette.accent.opacity(0.16) : palette.subtle,
                                    in: RoundedRectangle(cornerRadius: 10))
                        .id(sound.time)
                    }
                }
            }
            .onDisappear { player.stop() }
            .alert("Couldn’t play this clip", isPresented: $player.failed) {
                Button("OK", role: .cancel) {}
            }
            .onChange(of: pinned, initial: true) { _, value in
                if let clip = player.playing, !sounds.contains(where: { $0.clipID == clip && value == .time($0.time) }) {
                    player.stop()
                }
                if case .time(let time) = value, sounds.contains(where: { $0.time == time }) {
                    reader.scrollTo(time, anchor: .center)
                }
            }
        }
    }
}

struct BarkImage: View {
    let photo: DogSound.Photo
    let monitor: Monitor
    @State private var cached: (UUID, NSImage)?

    var body: some View {
        ZStack {
            Color.black.opacity(0.15)
            if let cached, cached.0 == photo.id {
                Image(nsImage: cached.1).resizable().scaledToFit()
            } else {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
            }
        }
        .aspectRatio(16/9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: photo.id) {
            let id = photo.id
            let data = try? await monitor.worker.read { [db = monitor.history] in try db?.barkPhoto(id, includeArchived: true) }
            guard !Task.isCancelled else { return }
            cached = data.flatMap { NSImage(data: $0) }.map { (id, $0) }
        }
    }
}
