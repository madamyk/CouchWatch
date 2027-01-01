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
    // A visual proposal alone never counts as a recognition.
    var interval: DetectionInterval = .two
    var appearance: VisitImage?
    var trackedBox: CGRect?
    // Preview frames carry schedule changes without becoming recognition results.
    var checkRate: (id: UUID, rate: CheckRate)?
}

protocol CameraSource {
    var authorized: Bool { get }
    func requestAccess() async -> Bool
    func start(tracking schedule: DetectionSchedule, _ receive: @escaping (Result<Frame, Error>) -> Void)
    func setTracking(_ schedule: DetectionSchedule)
    func restartChecks()
    func follow(_ frame: Frame, mode: DetectionSchedule.Mode)
    func stream(to view: LiveCapture?)
    #if DEBUG
    func setDebugMovie(_ movie: DebugMovie?)
    #endif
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
    private var follower = DogFollower()
    private weak var live: LiveCapture?
    #if DEBUG
    private var debugMovie: DebugMovie?
    func setDebugMovie(_ movie: DebugMovie?) {
        queue.async {
            self.debugMovie?.finish()
            self.debugMovie = movie
        }
    }
    #endif

    func stream(to view: LiveCapture?) {
        queue.async { self.live = view }
    }

    func follow(_ frame: Frame, mode: DetectionSchedule.Mode) {
        queue.async {
            guard frame.detectionID == self.detection.id else { return }
            switch mode {
            case .track(let confirmed):
                self.follower.accept(frame, confirmed: confirmed, schedule: &self.detection)
            case .search, .recheck:
                self.follower = DogFollower()
                self.detection.update(mode)
            }
        }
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
            self.detection = schedule
            self.detector = schedule.id == nil ? nil : DogDetector(filter: schedule.petFilter)
            self.follower = DogFollower()
        }
    }

    func restartChecks() {
        queue.async {
            self.detection = DetectionSchedule(id: self.detection.id, petFilter: self.detection.petFilter)
            self.follower = DogFollower()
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
                self.follower = DogFollower()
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
        let source = CIImage(cvPixelBuffer: buffer)
        guard let image = context.createCGImage(source, from: source.extent) else {
            return
        }
        var frame = Frame(image: image, time: timestamp, detectionID: nil, cameraID: cameraID)
        if let detector {
            let appearance = follower.advance(image, at: now, schedule: &detection)
            if let id = detection.take(at: now) {
                let box = follower.position
                let result = detector.check(image, buffer: buffer, trackedBox: box)
                frame = Frame(image: image, time: timestamp, detection: result, detectionID: id,
                              cameraID: cameraID, interval: detection.interval,
                              appearance: appearance ?? VisitImage(image), trackedBox: box)
            }
            if let id = detection.id { frame.checkRate = (id, detection.rate) }
        }
        #if DEBUG
        debugMovie?.append(sample, schedule: detection, trackedBox: follower.position, detection: frame.detection)
        #endif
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
        request.trackingLevel = .fast
        seed = frame.image
    }

    private static func flip(_ box: CGRect) -> CGRect {
        CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
    }

    func position(in image: CGImage) -> CGRect? {
        // Initialize the sequence with the actual recognition frame.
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
              next.confidence >= 0.6, !next.boundingBox.isEmpty,
              CGRect(x: 0, y: 0, width: 1, height: 1).contains(next.boundingBox) else { return false }
        request.inputObservation = next
        return true
    }
}
