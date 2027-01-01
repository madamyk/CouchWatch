import CoreML
import Vision
import ImageIO
import CouchWatch

struct PetFilter: Equatable, Sendable {
    static let defaultPercent = 55
    var anyAnimal = false
    var minimumPercent = defaultPercent

    var summary: String {
        "\(anyAnimal ? "Any animal" : "Dogs only") · minimum \(minimumPercent)%"
    }
}

struct DogDetection {
    struct Hit {
        let box: CGRect
        let animalName: String?
        let label: Float?
        let summary: String
    }

    // One camera check can contain several dogs, but only one drives the visit.
    fileprivate(set) var dogs: [Hit]
    var box: CGRect? { dogs.first?.box }
    var animalName: String? { dogs.first?.animalName }
    var dogScore: Float? { dogs.first?.label ?? rejectedScore }
    let failed: Bool
    let noAnimals: Bool
    private let rejectedScore: Float?
    fileprivate var detail: String
    fileprivate var anyAnimal = false
    fileprivate var prefix = ""
    fileprivate var suffix = ""
    var summary: String {
        let count = dogs.count > 1 ? "\(dogs.count) \(anyAnimal ? "animal" : "dog") detections · " : ""
        return prefix + count + (dogs.first?.summary ?? detail) + suffix
    }

    var needsCloseUp: Bool { !failed && box == nil && (noAnimals || dogScore != nil) }

    struct Candidate {
        let animal: VNAnimalIdentifier
        let label: Float
        let confidence: Float
        let bounds: CGRect
        var score: Float { label * confidence }
        var summary: String {
            var text = String(format: "\(animal.rawValue.lowercased()) label %.1f%%", label * 100)
            if label != confidence { text += String(format: " · object %.1f%%", confidence * 100) }
            return text
        }
    }

    static func evaluate(_ animals: [Candidate], filter: PetFilter = PetFilter()) -> Self {
        let dogs = animals.filter { filter.anyAnimal || $0.animal == .dog }
        let accepted = dogs.filter { $0.label >= Float(filter.minimumPercent) / 100 }.sorted { $0.score > $1.score }
        if !accepted.isEmpty {
            let hits = accepted.map { dog in
                let rect = dog.bounds
                let box = CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
                return Hit(box: box, animalName: dog.animal.rawValue.capitalized, label: dog.label, summary: dog.summary)
            }
            return Self(dogs: hits, failed: false, noAnimals: false, rejectedScore: nil, detail: "", anyAnimal: filter.anyAnimal)
        }
        guard let best = dogs.max(by: { $0.label < $1.label }) else {
            return Self(box: nil, summary: animals.isEmpty ? "No animals returned" : "Other animal only",
                        noAnimals: animals.isEmpty)
        }
        return Self(box: nil, summary: "Below \(filter.minimumPercent)% · " + best.summary,
                    dogScore: best.label)
    }

    // Keep the visit/entry area first. Within that area prefer the dog at
    // the tracked position, falling back to recognition score on ties.
    mutating func selectDog(in areas: [WatchArea], tracker: AreaTracker?, trackedBox: CGRect? = nil) -> WatchArea.Location {
        guard dogs.count > 1 else { return WatchArea.location(box, in: areas) }
        let matches = dogs.map { WatchArea.location($0.box, in: areas) }
        func best(in area: WatchArea) -> Int? {
            var index: Int?
            var bestOverlap: CGFloat = 0
            for i in dogs.indices where matches[i].area?.id == area.id {
                if index == nil { index = i }
                guard let trackedBox else { break }
                let box = dogs[i].box
                let common = trackedBox.intersection(box)
                let shared = common.width * common.height
                let overlap = shared / (box.width * box.height + trackedBox.width * trackedBox.height - shared)
                if overlap > bestOverlap { index = i; bestOverlap = overlap }
            }
            return index
        }
        let current = tracker?.current.flatMap { best(in: $0.area) }
        let pending = tracker?.pendingEntry.flatMap { best(in: $0.area) }
        let index = current ?? pending ?? matches.firstIndex { $0.area != nil } ?? 0
        dogs.swapAt(0, index)
        return matches[index]
    }
}

extension DogDetection {
    init(box: CGRect?, summary: String, failed: Bool = false, noAnimals: Bool = false, dogScore: Float? = nil) {
        let hits = box.map { [Hit(box: $0, animalName: nil, label: dogScore, summary: summary)] } ?? []
        self.init(dogs: hits, failed: failed, noAnimals: noAnimals, rejectedScore: box == nil ? dogScore : nil,
                  detail: summary)
    }
}

// Confined to the capture queue. Photo tests use a separate instance.
final class DogDetector {
    private let filter: PetFilter

    init(filter: PetFilter = PetFilter()) { self.filter = filter }

    private var request = VNRecognizeAnimalsRequest()
    private var onCPU = false
    private var triedCPU = false
    private var recent: (box: CGRect, time: ContinuousClock.Instant)?

    func check(_ image: CGImage, buffer: CVPixelBuffer? = nil, trackedBox: CGRect? = nil) -> DogDetection {
        let start = ContinuousClock.now
        let full = recognize {
            if let buffer { return VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up) }
            return VNImageRequestHandler(cgImage: image, orientation: .up)
        }
        var result = refine(image, full: full, at: start, trackedBox: trackedBox) { crop in
            recognize { VNImageRequestHandler(cgImage: crop, orientation: .up) }
        }
        if result.dogs.count == 1, let box = result.box {
            result.suffix += " · \(Int((box.width * 100).rounded()))% of frame width"
        }
        let elapsed = start.duration(to: .now).components
        let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        result.suffix += " · \(onCPU ? "CPU · " : "")\(ms) ms"
        return result
    }

    // Remember coordinates only. Every positive result must come from the current frame.
    func refine(_ image: CGImage, full: DogDetection, at now: ContinuousClock.Instant,
                trackedBox: CGRect? = nil, detect: (CGImage) -> DogDetection) -> DogDetection {
        if let last = recent, last.time.duration(to: now) > .seconds(15) { recent = nil }
        var result = full
        if full.needsCloseUp {
            result = Self.searchCrops(image, after: full, previous: trackedBox ?? recent?.box, detect: detect)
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
            let span = max(previous.width * width, previous.height * height)
            // A dog stretched out across the couch can outgrow the usual
            // close-up. Reduce the margin before giving up the local search.
            let side = min(max(192, ceil(2.5 * span)), floor(min(width, height) * 0.85))
            if side >= 192, side >= 1.25 * span {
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
                miss.detail = "Could not crop frame"
                continue
            }
            checked += 1
            var detection = detect(crop)
            if detection.failed {
                detection.prefix = name + " · " + detection.prefix
                return detection
            }
            guard detection.box != nil else {
                if let score = detection.dogScore, score > (miss.dogScore ?? 0) {
                    miss = detection
                    miss.prefix = name + " · " + miss.prefix
                } else if miss.noAnimals && !detection.noAnimals {
                    miss = detection
                }
                continue
            }
            // An artificial crop edge can cut off the feet and change area classification.
            detection.dogs = detection.dogs.compactMap { dog in
                let box = dog.box
                if (rect.minX > 0 && box.minX < 0.02) || (rect.maxX < width && box.maxX > 0.98)
                    || (rect.minY > 0 && box.minY < 0.02) || (rect.maxY < height && box.maxY > 0.98) {
                    return nil
                }
                let mapped = CGRect(x: (rect.minX + box.minX * rect.width) / width,
                                    y: (rect.minY + box.minY * rect.height) / height,
                                    width: box.width * rect.width / width,
                                    height: box.height * rect.height / height)
                return DogDetection.Hit(box: mapped, animalName: dog.animalName, label: dog.label, summary: dog.summary)
            }
            guard detection.box != nil else {
                if miss.noAnimals { miss.detail = "Partial animal at crop edge" }
                continue
            }
            detection.prefix = name + " · " + detection.prefix
            return detection
        }
        if checked > 0 {
            miss.suffix += checked == 1 ? " · 1 close-up checked" : " · \(checked) close-ups checked"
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
                        result.prefix = failure + " · recovered · " + result.prefix
                        onCPU = true
                    } catch {
                        request = VNRecognizeAnimalsRequest()
                        result.suffix += " · CPU retry failed (\((error as NSError).code))"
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
            return .init(animal: VNAnimalIdentifier(rawValue: label.identifier),
                         label: label.confidence, confidence: observation.confidence, bounds: observation.boundingBox)
        }, filter: filter)
    }

    static func testPhoto(_ url: URL, filter: PetFilter = PetFilter()) -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceThumbnailMaxPixelSize: 1280]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return "Could not read image"
        }
        let result = DogDetector(filter: filter).check(image)
        return (result.animalName.map { "\($0) detected · " } ?? "") + result.summary
    }
}
