import AVFoundation

/// The tap and classifier share the same sample clock. Keep enough mono
/// samples for a five-second clip and two seconds of scheduling delay.
final class SoundClipBuffer {
    private let lock = NSLock()
    private var samples = [Float]()
    private var rate = 0
    private var first = 0
    private var end = 0
    private var enabled = false

    func configure(rate: Int) {
        lock.withLock {
            self.rate = (8000...192000).contains(rate) ? rate : 0
            reset()
        }
    }

    func setEnabled(_ value: Bool) {
        lock.withLock {
            guard enabled != value else { return }
            enabled = value
            reset()
        }
    }

    private func reset() {
        first = 0
        end = 0
        samples = Array(repeating: 0, count: enabled ? rate * 7 : 0)
    }

    // Never block the audio tap on playback, encoding or a settings change.
    func append(_ buffer: AVAudioPCMBuffer, at position: Int) {
        guard lock.try() else { return }
        defer { lock.unlock() }
        let count = Int(buffer.frameLength)
        guard !samples.isEmpty, position >= 0, count > 0, count <= samples.count,
              let input = buffer.floatChannelData?[0] else { return }
        if position != end { first = position }
        let offset = position % samples.count
        let capacity = samples.count
        samples.withUnsafeMutableBufferPointer { output in
            let dst = output.baseAddress!
            if buffer.stride == 1 {
                let n = min(count, capacity - offset)
                (dst + offset).update(from: input, count: n)
                if n < count { dst.update(from: input + n, count: count - n) }
            } else {
                for i in 0..<count { dst[(offset + i) % capacity] = input[i * buffer.stride] }
            }
        }
        end = position + count
        first = max(first, end - capacity)
    }

    var through: TimeInterval {
        lock.withLock { rate > 0 ? Double(end) / Double(rate) : 0 }
    }

    func clip(midpoint: TimeInterval) -> Data? {
        let captured = lock.withLock { () -> ([Float], Int)? in
            guard !samples.isEmpty, midpoint.isFinite, midpoint >= 0 else { return nil }
            let center = Int((midpoint * Double(rate)).rounded())
            guard first <= center, center < end else { return nil }
            let start = max(first, center - rate)
            let count = min(end, center + 4 * rate) - start
            let offset = start % samples.count
            let n = min(count, samples.count - offset)
            var audio = Array(samples[offset..<(offset + n)])
            if count > n { audio.append(contentsOf: samples.prefix(count - n)) }
            return (audio, rate)
        }
        guard let (audio, rate) = captured else { return nil }
        return Self.wave(audio, rate: rate)
    }

    // Mono PCM WAV plays in Safari and AVAudioPlayer without creating temp files.
    private static func wave(_ samples: [Float], rate: Int) -> Data? {
        let hz = min(rate, 16000)
        guard let input = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(hz), channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: input, to: output),
              let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)),
              let destination = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(5 * hz)),
              let src = source.floatChannelData?[0], let dst = destination.int16ChannelData?[0] else { return nil }
        source.frameLength = source.frameCapacity
        src.update(from: samples, count: samples.count)
        var sent = false
        let status = converter.convert(to: destination, error: nil) { _, flag in
            if sent { flag.pointee = .endOfStream; return nil }
            sent = true
            flag.pointee = .haveData
            return source
        }
        guard status != .error, destination.frameLength > 0 else { return nil }
        return monoWave(Data(bytes: dst, count: Int(destination.frameLength) * 2), rate: hz)
    }

    static func monoWave(_ pcm: Data, rate hz: Int) -> Data {
        let bytes = pcm.count
        var data = Data()
        func word(_ n: Int) {
            var value = UInt32(n).littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        word(36 + bytes)
        data.append(contentsOf: "WAVEfmt ".utf8)
        word(16)
        word(0x00010001) // PCM, mono
        word(hz)
        word(hz * 2)
        word(0x00100002) // Two bytes per frame, 16 bits per sample
        data.append(contentsOf: "data".utf8)
        word(bytes)
        data.append(pcm)
        return data
    }
}
