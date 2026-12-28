import AVFoundation
import CoreImage
import Vision
import CouchWatch

struct Frame {
    let image: CGImage
    let time: Date
    let detection: DogDetection?
    let detectionID: UUID?
    let cameraID: String
}

// A new ID on each enable lets the UI discard results still in flight
// when tracking was switched off, even if it has since been switched on.
struct DetectionSchedule {
    let id: UUID?
    var interval: DetectionInterval
    var closeUps: Bool
    private var last: ContinuousClock.Instant?

    init(id: UUID?, interval: DetectionInterval = .two, closeUps: Bool = true) {
        self.id = id
        self.interval = interval
        self.closeUps = closeUps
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
    func stream(to view: LiveCapture?)
    func stop()
}

// Session operations and sample delivery run on a serial queue. Only Vision
// uses the detection interval. Preview and streaming keep their own rates.
final class Camera: NSObject, CameraSource, AVCaptureVideoDataOutputSampleBufferDelegate {
    var authorized: Bool { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }

    func requestAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .video)
    }

    private let queue = DispatchQueue(label: "CouchWatch.capture", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var detector: DogDetector?
    private weak var live: LiveCapture?

    func stream(to view: LiveCapture?) {
        queue.async { self.live = view }
    }

    private var session: AVCaptureSession?
    private var output: AVCaptureVideoDataOutput?
    private var detection = DetectionSchedule(id: nil)
    private var nextFrame = ContinuousClock.now
    private var cameraID = ""
    private var deliver: ((Result<Frame, Error>) -> Void)?

    func setTracking(_ schedule: DetectionSchedule) {
        queue.async {
            if self.detection.id == schedule.id {
                self.detection.interval = schedule.interval
                self.detection.closeUps = schedule.closeUps
            } else {
                self.detection = schedule
                self.detector = schedule.id == nil ? nil : DogDetector()
            }
        }
    }

    func start(tracking schedule: DetectionSchedule, _ receive: @escaping (Result<Frame, Error>) -> Void) {
        setTracking(schedule)
        queue.async {
            do {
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
                self.cameraID = device.uniqueID
                self.session = session
                self.output = output
                self.deliver = receive
                self.nextFrame = .now
                session.startRunning()
                if !session.isRunning { throw CameraError.unavailable }
            } catch { receive(.failure(error)) }
        }
    }

    func stop() {
        queue.async {
            self.live = nil
            self.detection = DetectionSchedule(id: nil)
            self.detector = nil
            self.deliver = nil
            self.output?.setSampleBufferDelegate(nil, queue:nil)
            self.session?.stopRunning()
            self.output = nil
            self.session = nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = ContinuousClock.now
        guard output === self.output else { return }
        if let live, let clock = session?.synchronizationClock { live.offer(sample, clock: clock) }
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
            detector?.check(image, buffer: buffer, closeUps: detection.closeUps)
        }
        deliver?(.success(Frame(image: image, time: timestamp, detection: result,
                                detectionID: detectionID, cameraID: cameraID)))
    }

    enum CameraError: LocalizedError {
        case unavailable
        var errorDescription: String? { "The built-in camera is unavailable. Check camera access and try again." }
    }
}
