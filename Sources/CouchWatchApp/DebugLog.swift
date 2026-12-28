import SwiftUI
import UniformTypeIdentifiers

enum LogCategory: String, CaseIterable {
    case camera = "Camera"
    case tracking = "Tracking"
    case connection = "Connection"
    case energy = "Energy"
}

// Only pass controlled messages. Never log requests, identities, images or tokens.
@MainActor func diagnostic(_ category: LogCategory, _ message: @autoclosure () -> String) {
    DebugLog.shared.append(category, message())
}

@MainActor final class DebugLog: ObservableObject {
    static let shared = DebugLog()
    static let capacity = 300
    static let messageLimit = 512 // UTF-8 bytes

    struct Entry: Identifiable {
        let id = UUID()
        let date = Date()
        let category: LogCategory
        let message: String
        var line: String { "\(date.preciseTime)  \(category.rawValue)  \(message)" }
    }
    @Published private(set) var entries: [Entry] = []

    func append(_ category: LogCategory, _ message: String) {
        let limit = Self.messageLimit
        var text = message
        if message.utf8.count > limit {
            // Trim only at a UTF-8 scalar boundary, even for long emoji sequences.
            var bytes = message.utf8.prefix(limit - "…".utf8.count)
            while String(bytes: bytes, encoding: .utf8) == nil { bytes = bytes.dropLast() }
            text = String(decoding: bytes, as: UTF8.self) + "…"
        }
        if entries.count >= Self.capacity { entries.removeFirst() }
        entries.append(Entry(category: category, message: text))
    }

    func clear() { entries.removeAll() }
}

struct DebugLogView: View {
    var closeUps = true
    @ObservedObject var log = DebugLog.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dogPalette) private var palette
    @State private var filter: LogCategory?
    @State private var copied = false
    @State private var choosingPhoto = false
    @State private var testing = false

    var body: some View {
        let entries = log.entries.filter { filter == nil || $0.category == filter }
        VStack(spacing: 14) {
            HStack {
                Label("Activity logs", systemImage: "terminal").font(.title3.bold())
                Spacer()
                Picker("Category", selection: $filter) {
                    Text("All").tag(LogCategory?.none)
                    ForEach(LogCategory.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(Optional(item))
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 402)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries.reversed()) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            Text(entry.date.preciseTime).monospacedDigit().foregroundStyle(.secondary)
                            Text(entry.category.rawValue).fontWeight(.medium).foregroundStyle(palette.accent)
                                .frame(width: 82, alignment: .leading)
                            Text(entry.message).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }.padding(.horizontal, 12).padding(.vertical, 9)
                        Divider()
                    }
                }
            }
            .background(palette.inset, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if entries.isEmpty { ContentUnavailableView("No events yet", systemImage: "terminal") }
            }
            HStack {
                Text("Last \(DebugLog.capacity) · Warsaw time · Cleared on quit").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(testing ? "Testing…" : "Test photo…") { choosingPhoto = true }
                    .disabled(testing)
                    .help("Check a photo locally without saving it or adding a visit.")
                Button("Clear all") { log.clear() }.disabled(log.entries.isEmpty)
                Button(copied ? "Copied" : "Copy visible logs") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entries.map(\.line).joined(separator: "\n"), forType: .string)
                    copied = true
                }.disabled(entries.isEmpty)
            }
        }
        .fileImporter(isPresented: $choosingPhoto, allowedContentTypes: [.image]) { selection in
            guard case .success(let url) = selection else { return }
            testing = true
            filter = .tracking
            Task { @MainActor in
                let zoom = closeUps
                let summary = await Task.detached(priority: .userInitiated) { DogDetector.testPhoto(url, closeUps: zoom) }.value
                log.append(.tracking, "Photo test · " + summary)
                testing = false
            }
        }
        .onChange(of: filter) { copied = false }
        .onChange(of: log.entries.last?.id) { copied = false }
        .padding(20).frame(width: 724, height: 465).background(palette.surface)
    }
}
