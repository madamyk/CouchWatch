import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// Serve just this clip to AVFoundation without putting it on disk.
final class VideoMessage: NSObject, AVAssetResourceLoaderDelegate {
    static let maxBytes = 4 * 1024 * 1024
    private let bytes: Data
    private let url = URL(string: "couchwatch-video://message/clip.mp4")!
    private let queue = DispatchQueue(label: "CouchWatch.videoMessage")

    init(_ bytes: Data) { self.bytes = bytes }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard request.request.url == url else { return false }
        if let info = request.contentInformationRequest {
            info.contentType = UTType.mpeg4Movie.identifier
            info.contentLength = Int64(bytes.count)
            info.isByteRangeAccessSupported = true
        }
        if let data = request.dataRequest {
            let start = Int(data.currentOffset)
            guard (0...bytes.count).contains(start), data.requestedLength >= 0 else { return false }
            let count = data.requestsAllDataToEndOfResource ? bytes.count - start :
                min(data.requestedLength, bytes.count - start)
            data.respond(with: bytes.subdata(in: start..<(start + count)))
        }
        request.finishLoading()
        return true
    }

    func validatedAsset() async throws -> (AVURLAsset, Double) {
        guard (12...Self.maxBytes).contains(bytes.count), bytes.dropFirst(4).starts(with: "ftyp".utf8)
        else { throw CocoaError(.fileReadCorruptFile) }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetOverrideMIMETypeKey: "video/mp4"
        ])
        asset.resourceLoader.setDelegate(self, queue: queue)
        let (duration, tracks, playable) = try await asset.load(.duration, .tracks, .isPlayable)
        // Allow encoder padding at the ten-second boundary. Playback is clipped below.
        guard playable, (0.1...10.75).contains(duration.seconds),
              tracks.count == 2, let video = tracks.first(where: { $0.mediaType == .video }),
              let audio = tracks.first(where: { $0.mediaType == .audio }) else { throw CocoaError(.fileReadCorruptFile) }
        let pictures = try await video.load(.formatDescriptions)
        let sounds = try await audio.load(.formatDescriptions)
        guard !pictures.isEmpty, !sounds.isEmpty,
              sounds.allSatisfy({ $0.mediaSubType.rawValue == kAudioFormatMPEG4AAC }),
              pictures.allSatisfy({ format in
                  let size = CMVideoFormatDescriptionGetDimensions(format)
                  return format.mediaSubType.rawValue == kCMVideoCodecType_H264 &&
                      (1...1280).contains(max(size.width, size.height)) && (1...720).contains(min(size.width, size.height))
              }) else { throw CocoaError(.fileReadCorruptFile) }
        return (asset, min(10, duration.seconds))
    }
}

// Swallow the first click even when CouchWatch is in the background.
// Let the user dismiss playback without triggering an obscured control.
final class VideoSurface: NSView {
    var dismiss: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { dismiss?() }
    override func rightMouseDown(with event: NSEvent) { dismiss?() }
    override func otherMouseDown(with event: NSEvent) { dismiss?() }
}

@MainActor final class VideoPlayer: TalkPlayer {
    private let message: VideoMessage // resourceLoader's delegate is weak
    private let player: AVPlayer
    private let item: AVPlayerItem
    private var window: NSWindow?
    var makeWindow: (CGRect) -> NSWindow = {
        NSWindow(contentRect: $0, styleMask: .borderless, backing: .buffered, defer: false)
    }
    let duration: TimeInterval

    init(_ bytes: Data) async throws {
        let source = VideoMessage(bytes)
        message = source
        let (asset, seconds) = try await source.validatedAsset()
        duration = seconds
        item = AVPlayerItem(asset: asset)
        item.forwardPlaybackEndTime = CMTime(seconds: seconds, preferredTimescale: 600)
        player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = false
        let deadline = ContinuousClock.now + .seconds(3)
        while item.status == .unknown && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard item.status == .readyToPlay else { throw CocoaError(.fileReadCorruptFile) }
    }

    var currentDevice: String? {
        get { player.audioOutputDeviceUniqueID }
        set { player.audioOutputDeviceUniqueID = newValue }
    }
    var emergencyPause: () -> Void { { [player] in player.pause() } }
    var playbackConfirmed: Bool {
        guard isPlaying, let layer = window?.contentView?.layer as? AVPlayerLayer else { return false }
        return layer.isReadyForDisplay && player.timeControlStatus == .playing && player.currentTime().seconds > 0
    }

    var isPlaying: Bool { player.rate > 0 && item.status == .readyToPlay && window?.isVisible == true }
    func prepareToPlay() -> Bool { item.status == .readyToPlay }

    func play() -> Bool {
        guard let screen = NSScreen.screens.first else { return false }
        let overlay = makeWindow(screen.frame)
        overlay.isReleasedWhenClosed = false
        overlay.backgroundColor = .black
        overlay.level = .popUpMenu
        overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let surface = VideoSurface(frame: CGRect(origin: .zero, size: screen.frame.size))
        surface.dismiss = { [weak self] in self?.stop() }
        overlay.contentView = surface
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        overlay.contentView?.layer = layer
        overlay.contentView?.wantsLayer = true
        window = overlay
        overlay.orderFrontRegardless()
        player.playImmediately(atRate: 1)
        return isPlaying
    }

    func stop() {
        player.pause()
        window?.orderOut(nil)
        window?.close()
        window = nil
        player.replaceCurrentItem(with: nil)
    }
}
