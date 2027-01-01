#if DEBUG
import AVFoundation

/// Owned by the serial camera queue. Skip frames when the encoder falls behind.
final class DebugMovie {
    static let directory = URL.moviesDirectory.appending(path: "CouchWatch Debug")
    private let url: URL
    private let complete: @MainActor (Result<URL, Error>) -> Void
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var finished = false
    private var wroteFrame = false
    private var startTime = CMTime.invalid
    private var log: FileHandle?
    private var logURL: URL { url.deletingPathExtension().appendingPathExtension("jsonl") }

    private struct Observation: Encodable {
        struct Hit: Encodable {
            let animal: String?
            let confidence: Float?
            let box: CGRect
        }
        let seconds: Double
        let encoded: Bool
        let trackingEnabled: Bool
        let trackedBox: CGRect?
        let filter: String
        let checked: Bool
        let summary: String?
        let score: Float?
        let hits: [Hit]
    }

    init(directory: URL = DebugMovie.directory, complete: @escaping @MainActor (Result<URL, Error>) -> Void) {
        url = directory.appending(path: "Session-\(UUID()).mov")
        self.complete = complete
    }

    private func start(_ sample: CMSampleBuffer) throws {
        guard let format = sample.formatDescription, format.mediaType == .video else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        self.writer = writer
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: format.dimensions.width, AVVideoHeightKey: format.dimensions.height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 1_600_000]
        ], sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        self.input = input
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        try Data().write(to: logURL, options: .withoutOverwriting)
        log = try FileHandle(forWritingTo: logURL)
        startTime = sample.presentationTimeStamp
        writer.startSession(atSourceTime: startTime)
    }

    func append(_ sample: CMSampleBuffer, schedule: DetectionSchedule,
                trackedBox: CGRect?, detection: DogDetection?) {
        guard !finished, sample.presentationTimeStamp.isNumeric else { return }
        do {
            if writer == nil { try start(sample) }
            guard let writer, let input else { return }
            guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            let encoded = input.isReadyForMoreMediaData
            if encoded {
                guard input.append(sample) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                wroteFrame = true
            }
            let row = Observation(seconds: (sample.presentationTimeStamp - startTime).seconds,
                                  encoded: encoded, trackingEnabled: schedule.id != nil,
                                  trackedBox: trackedBox, filter: schedule.petFilter.summary,
                                  checked: detection != nil, summary: detection?.summary,
                                  score: detection?.dogScore, hits: detection?.dogs.map {
                Observation.Hit(animal: $0.animalName, confidence: $0.label, box: $0.box)
            } ?? [])
            var line = try JSONEncoder().encode(row)
            line.append(10)
            try log?.write(contentsOf: line)
        } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        finished = true
        if writer?.status == .writing { writer?.cancelWriting() }
        if let log {
            try? log.close()
            try? FileManager.default.removeItem(at: logURL)
        }
        if writer != nil { try? FileManager.default.removeItem(at: url) }
        DispatchQueue.main.async { self.complete(.failure(error)) }
    }

    func finish() {
        guard !finished else { return }
        guard let writer, writer.status == .writing, wroteFrame else {
            fail(writer?.error ?? CocoaError(.fileWriteUnknown))
            return
        }
        finished = true
        do { try log?.close() } catch { fail(error); return }
        input?.markAsFinished()
        writer.finishWriting {
            guard writer.status == .completed else {
                self.fail(writer.error ?? CocoaError(.fileWriteUnknown))
                return
            }
            DispatchQueue.main.async { self.complete(.success(self.url)) }
        }
    }
}
#endif
