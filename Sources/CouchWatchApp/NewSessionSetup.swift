import SwiftUI

struct NewSessionSetup: View {
    @Environment(\.dogPalette) private var palette
    @ObservedObject var monitor: Monitor
    let chooseStopTime: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            if monitor.canTrack {
                HStack(spacing: 22) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Duration").font(.headline)
                        WatchDurationMenu(monitor: monitor, expanded: true, chooseStopTime: chooseStopTime)
                    }
                    .frame(width: 158)
                    Divider()
                    VisitTrackingSettings(monitor: monitor, mode: .live)
                    Divider()
                    VStack(spacing: 10) {
                        SoundDetectionRows(monitor: monitor)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24).padding(.vertical, 20)
                .background(palette.sidebar, in: RoundedRectangle(cornerRadius: 20))
                .overlay {
                    RoundedRectangle(cornerRadius: 20).strokeBorder(Color.primary.opacity(0.08))
                }
                if let issue = monitor.soundIssue {
                    Text(issue).font(.callout).foregroundStyle(.orange)
                }
                HStack(spacing: 12) {
                    if monitor.hasSavedView {
                        Button {
                            Task { await monitor.startOnMac() }
                        } label: {
                            Label("Start monitoring", systemImage: "play.fill").frame(width: 180)
                        }
                        .buttonStyle(PrimaryButtonStyle(.primary))
                        .disabled(!monitor.canPrepare || monitor.watchLength(at: Date()) == nil)
                        Button(action: monitor.prepare) {
                            Label("Edit camera view", systemImage: "viewfinder").frame(width: 160)
                        }
                        .buttonStyle(PrimaryButtonStyle(.secondary))
                        .disabled(!monitor.canPrepare)
                        .help("Preview the camera and adjust your saved areas.")
                    } else {
                        Button(action: monitor.prepare) {
                            Label("Prepare camera", systemImage: "video").frame(width: 200)
                        }
                        .buttonStyle(PrimaryButtonStyle(.primary))
                        .disabled(!monitor.canPrepare)
                        .help("Preview the camera and mark the areas to watch.")
                    }
                }
            } else {
                Label("CouchWatch needs access to Activity to save your session.", systemImage: "exclamationmark.triangle")
                Button(action: monitor.retryHistory) {
                    Label("Retry opening Activity", systemImage: "arrow.clockwise")
                }
                .buttonStyle(PrimaryButtonStyle(.primary))
            }
        }
        .frame(maxWidth: 820)
    }
}
