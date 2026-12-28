import CoreML
import Vision
import ImageIO

struct DogDetection {
    var box: CGRect?
    var summary: String
    var failed = false
    var noAnimals = false
    var dogScore: Float?
    static let minimumDogScore: Float = 0.55
    var needsCloseUp: Bool { !failed && box == nil && (noAnimals || dogScore != nil) }

    struct Candidate {
        let isDog: Bool
        let label: Float
        let confidence: Float
        let bounds: CGRect
        var score: Float { label * confidence }
    }

    static func evaluate(_ animals: [Candidate]) -> Self {
        let dogs = animals.filter(\.isDog)
        let accepted = dogs.filter { $0.label >= minimumDogScore }.max { $0.score < $1.score }
        guard let best = accepted ?? dogs.max(by: { $0.label < $1.label }) else {
            return Self(box: nil, summary: animals.isEmpty ? "No animals returned" : "Other animal only",
                        noAnimals: animals.isEmpty)
        }
        var scores = String(format: "dog label %.1f%%", best.label * 100)
        if best.label != best.confidence { scores += String(format: " · object %.1f%%", best.confidence * 100) }
        guard accepted != nil else {
            return Self(box: nil, summary: "Below \(Int((minimumDogScore * 100).rounded()))% · " + scores, dogScore: best.label)
        }
        let rect = best.bounds
        return Self(box: CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height),
                    summary: scores, dogScore: best.label)
    }
}

// Confined to the capture queue. Photo tests use a separate instance.
final class DogDetector {
    private var request = VNRecognizeAnimalsRequest()
    private var onCPU = false
    private var triedCPU = false
    private var recent: (box: CGRect, time: ContinuousClock.Instant)?

    func check(_ image: CGImage, buffer: CVPixelBuffer? = nil, closeUps: Bool) -> DogDetection {
        let start = ContinuousClock.now
        let full = recognize {
            if let buffer { return VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up) }
            return VNImageRequestHandler(cgImage: image, orientation: .up)
        }
        var result = refine(image, full: full, closeUps: closeUps, at: start) { crop in
            recognize { VNImageRequestHandler(cgImage: crop, orientation: .up) }
        }
        if let box = result.box {
            result.summary += " · \(Int((box.width * 100).rounded()))% of frame width"
        }
        let elapsed = start.duration(to: .now).components
        let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        result.summary += " · \(onCPU ? "CPU · " : "")\(ms) ms"
        return result
    }

    // Remember coordinates only. Every positive result must come from the current frame.
    func refine(_ image: CGImage, full: DogDetection, closeUps: Bool, at now: ContinuousClock.Instant,
                detect: (CGImage) -> DogDetection) -> DogDetection {
        guard closeUps else {
            recent = nil
            return full
        }
        if let last = recent, last.time.duration(to: now) > .seconds(15) { recent = nil }
        var result = full
        if full.needsCloseUp {
            result = Self.searchCrops(image, after: full, previous: recent?.box, detect: detect)
        }
        if let box = result.box { recent = (box, now) }
        return result
    }

    // Center one tighter view on the last sighting, then search the whole
    // scene as usual so the dog can move between areas or leave them.
    static func searchCrops(_ image: CGImage, after full: DogDetection, previous: CGRect? = nil,
                            detect: (CGImage) -> DogDetection) -> DogDetection {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let horizontal = width >= height
        let length = max(width, height)
        var crops: [(name: String, rect: CGRect)] = []
        if let previous {
            let side = max(192, ceil(2.5 * max(previous.width * width, previous.height * height)))
            if side < min(width, height) * 0.85 {
                let x = min(width - side, max(0, (previous.midX * width - side / 2).rounded()))
                let y = min(height - side, max(0, (previous.midY * height - side / 2).rounded()))
                crops.append(("Last position", CGRect(x: x, y: y, width: side, height: side)))
            }
        }
        if length >= 1.25 * min(width, height) {
            let span = (length / 2).rounded(.up)
            for start in [((length - span) / 2).rounded(.down), 0, length - span] {
                let rect = horizontal ? CGRect(x: start, y: 0, width: span, height: height)
                                      : CGRect(x: 0, y: start, width: width, height: span)
                crops.append(("Close-up", rect))
            }
        }
        var miss = full
        var checked = 0
        for (name, rect) in crops {
            guard let crop = image.cropping(to: rect) else {
                miss.summary = "Could not crop frame"
                continue
            }
            checked += 1
            var detection = detect(crop)
            if detection.failed {
                detection.summary = name + " · " + detection.summary
                return detection
            }
            guard let box = detection.box else {
                if let score = detection.dogScore, score > (miss.dogScore ?? 0) {
                    miss = detection
                    miss.summary = name + " · " + miss.summary
                } else if miss.noAnimals && !detection.noAnimals {
                    miss = detection
                }
                continue
            }
            // An artificial crop edge can cut off the feet and change area classification.
            if (rect.minX > 0 && box.minX < 0.02) || (rect.maxX < width && box.maxX > 0.98)
                || (rect.minY > 0 && box.minY < 0.02) || (rect.maxY < height && box.maxY > 0.98) {
                if miss.noAnimals { miss.summary = "Partial dog at crop edge" }
                continue
            }
            detection.box = CGRect(x: (rect.minX + box.minX * rect.width) / width,
                                   y: (rect.minY + box.minY * rect.height) / height,
                                   width: box.width * rect.width / width,
                                   height: box.height * rect.height / height)
            detection.summary = name + " · " + detection.summary
            return detection
        }
        if checked > 0 {
            miss.summary += checked == 1 ? " · 1 close-up checked" : " · \(checked) close-ups checked"
        }
        return miss
    }

    private func recognize(_ handler: () -> VNImageRequestHandler) -> DogDetection {
        var result: DogDetection
        do {
            result = try perform(handler())
        } catch {
            // A failed request must never stop preview or reuse an earlier result.
            request = VNRecognizeAnimalsRequest()
            onCPU = false
            let failure = "Vision error \((error as NSError).code)"
            result = DogDetection(box: nil, summary: failure, failed: true)
            if !triedCPU {
                triedCPU = true
                if let devices = try? request.supportedComputeStageDevices[.main],
                   let cpu = devices.first(where: { if case .cpu = $0 { return true }; return false }) {
                    request.setComputeDevice(cpu, for: .main)
                    do {
                        result = try perform(handler())
                        result.summary = failure + " · recovered · " + result.summary
                        onCPU = true
                    } catch {
                        request = VNRecognizeAnimalsRequest()
                        result.summary += " · CPU retry failed (\((error as NSError).code))"
                    }
                }
            }
        }
        return result
    }

    private func perform(_ handler: VNImageRequestHandler) throws -> DogDetection {
        try handler.perform([request])
        return DogDetection.evaluate((request.results ?? []).compactMap { observation in
            guard let label = observation.labels.first else { return nil }
            return .init(isDog: label.identifier == VNAnimalIdentifier.dog.rawValue,
                         label: label.confidence, confidence: observation.confidence, bounds: observation.boundingBox)
        })
    }

    static func testPhoto(_ url: URL, closeUps: Bool = true) -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceThumbnailMaxPixelSize: 1280]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return "Could not read image"
        }
        let result = DogDetector().check(image, closeUps: closeUps)
        return (result.box == nil ? "" : "Dog detected · ") + result.summary
    }
}
