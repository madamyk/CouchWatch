import AVFoundation
import CoreImage
import Vision
import CouchWatch

struct Frame {
    let image: CGImage
    let time: Date
    var detection: DogDetection?
    let detectionID: UUID?
    let cameraID: String
    // Both are prepared on the capture queue, only on scheduled checks.
    var appearance: VisitImage?
    var trackedBox: CGRect?
}

// A new ID on each enable lets the UI discard results still in flight
// when tracking was switched off, even if it has since been switched on.
struct DetectionSchedule {
    let id: UUID?
    var interval: DetectionInterval
    private var last: ContinuousClock.Instant?

    init(id: UUID?, interval: DetectionInterval = .two) {
        self.id = id
        self.interval = interval
    }

    mutating func take(at now: ContinuousClock.Instant) -> UUID? {
        guard let id else { return nil }
        if let last, now < last + .seconds(interval.rawValue) { return nil }
        last = now
        return id
    }
}

protocol CameraSource {
    var authorized: Bool { get }
    func requestAccess() async -> Bool
    func start(tracking schedule: DetectionSchedule, _ receive: @escaping (Result<Frame, Error>) -> Void)
    func setTracking(_ schedule: DetectionSchedule)
    func restartChecks()
    func follow(_ frame: Frame?)
    func stream(to view: LiveCapture?)
    func stop()
}

// Device control must not queue behind a slow Vision pass. Only the device
// queue touches the session. Frame state belongs to the capture queue.
final class Camera: NSObject, CameraSource, AVCaptureVideoDataOutputSampleBufferDelegate {
    var authorized: Bool { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }

    func requestAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .video)
    }

    private let queue = DispatchQueue(label: "CouchWatch.capture", qos: .userInitiated)
    private let deviceQueue = DispatchQueue(label: "CouchWatch.device", qos: .userInitiated)
    private let state = NSLock()
    private var requested: UUID?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var detector: DogDetector?
    private var motion: DogMotion?
    private weak var live: LiveCapture?

    func stream(to view: LiveCapture?) {
        queue.async { self.live = view }
    }

    func follow(_ frame: Frame?) {
        queue.async { self.motion = frame.flatMap { DogMotion(frame: $0) } }
    }

    private var session: AVCaptureSession?
    private var clock: CMClock?
    private var output: AVCaptureVideoDataOutput?
    private var detection = DetectionSchedule(id: nil)
    private var nextFrame = ContinuousClock.now
    private var cameraID = ""
    private var deliver: ((Result<Frame, Error>) -> Void)?

    func setTracking(_ schedule: DetectionSchedule) {
        deviceQueue.async { self.configureTracking(schedule) }
    }

    private func configureTracking(_ schedule: DetectionSchedule) {
        queue.async {
            if self.detection.id == schedule.id {
                self.detection.interval = schedule.interval
            } else {
                self.detection = schedule
                self.detector = schedule.id == nil ? nil : DogDetector()
                self.motion = nil
            }
        }
    }

    func restartChecks() {
        queue.async {
            self.detection = DetectionSchedule(id: self.detection.id, interval: self.detection.interval)
        }
    }

    func start(tracking schedule: DetectionSchedule, _ receive: @escaping (Result<Frame, Error>) -> Void) {
        let token = UUID()
        state.withLock { requested = token }
        deviceQueue.async {
            do {
                guard self.state.withLock({ self.requested == token }) else { return }
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for:.video, position:.unspecified)
                else { throw CameraError.unavailable }
                let session = AVCaptureSession()
                let input = try AVCaptureDeviceInput(device: device)
                let output = AVCaptureVideoDataOutput()
                guard session.canAddInput(input) else { throw CameraError.unavailable }
                session.addInput(input)
                if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
                guard session.canAddOutput(output) else { throw CameraError.unavailable }
                session.addOutput(output)
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: self.queue)
                if let connection = output.connection(with:.video), connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
                guard self.state.withLock({ self.requested == token }) else { return }
                self.session = session
                self.configureTracking(schedule)
                self.queue.async {
                    self.cameraID = device.uniqueID
                    self.output = output
                    self.deliver = receive
                    self.nextFrame = .now
                }
                session.startRunning()
                if !session.isRunning { throw CameraError.unavailable }
                let clock = session.synchronizationClock
                self.queue.async { self.clock = clock }
            } catch { receive(.failure(error)) }
        }
    }

    func stop() {
        state.withLock { requested = nil }
        deviceQueue.async {
            for case let output as AVCaptureVideoDataOutput in self.session?.outputs ?? [] {
                output.setSampleBufferDelegate(nil, queue:nil)
            }
            self.session?.stopRunning()
            self.session = nil
            self.queue.async {
                self.live = nil
                self.detection = DetectionSchedule(id: nil)
                self.detector = nil
                self.motion = nil
                self.deliver = nil
                self.output = nil
                self.clock = nil
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = ContinuousClock.now
        guard output === self.output else { return }
        if let live, let clock { live.offer(sample, clock: clock) }
        guard now >= nextFrame,
              let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        nextFrame = now + .milliseconds(100)
        let timestamp = Date()
        let detectionID = detection.take(at: now)
        let source = CIImage(cvPixelBuffer: buffer)
        guard let image = context.createCGImage(source, from: source.extent) else {
            if detectionID != nil {
                Task { @MainActor in diagnostic(.camera, "Skipped check · Could not render frame") }
            }
            return
        }
        let result = detectionID.flatMap { _ in
            detector?.check(image, buffer: buffer)
        }
        var frame = Frame(image: image, time: timestamp, detection: result,
                          detectionID: detectionID, cameraID: cameraID)
        if let result, !result.failed {
            frame.appearance = VisitImage(image)
            if result.needsCloseUp, let motion {
                frame.trackedBox = motion.position(in: image)
                if frame.trackedBox == nil { self.motion = nil }
            }
        }
        deliver?(.success(frame))
    }

    enum CameraError: LocalizedError {
        case unavailable
        var errorDescription: String? { "The built-in camera is unavailable. Check camera access and try again." }
    }
}

/// A proposal for where to look after a missed recognition. Never a dog detection.
final class DogMotion {
    private let handler = VNSequenceRequestHandler()
    private let request: VNTrackObjectRequest
    private var seed: CGImage?

    init?(frame: Frame) {
        guard let box = frame.detection?.box else { return nil }
        let observation = VNDetectedObjectObservation(boundingBox: Self.flip(box))
        request = VNTrackObjectRequest(detectedObjectObservation: observation)
        seed = frame.image
    }

    private static func flip(_ box: CGRect) -> CGRect {
        CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
    }

    func position(in image: CGImage) -> CGRect? {
        // Defer both Vision calls until recognition actually misses.
        if let seed {
            self.seed = nil
            guard advance(seed) else { return nil }
        }
        guard advance(image) else { return nil }
        return Self.flip(request.inputObservation.boundingBox)
    }

    private func advance(_ image: CGImage) -> Bool {
        do { try handler.perform([request], on: image, orientation: .up) }
        catch { return false }
        guard let next = request.results?.first as? VNDetectedObjectObservation,
              next.confidence >= 0.6 else { return false }
        request.inputObservation = next
        return true
    }
}
