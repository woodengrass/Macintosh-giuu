import AVFoundation

enum Band: String, Codable {
    case audible, ultrasonic

    var frequencies: (Double, Double) {
        switch self {
        case .audible: return (2_000, 4_000)
        case .ultrasonic: return (18_000, 20_000)
        }
    }

    var description: String {
        let (low, high) = frequencies
        return "\(Int(low))–\(Int(high)) Hz"
    }

    var split: [(Double, Double)] {
        let (low, high) = frequencies
        let middle = (low + high) / 2
        return [(low, middle - 100), (middle + 100, high)]
    }

    func check(sampleRate: Double) throws {
        guard sampleRate > 2 * frequencies.1 else {
            throw ProbeError("The \(description) chirp is above Nyquist at \(Int(sampleRate)) Hz.")
        }
    }
}

enum Side: Int, CaseIterable, Codable {
    case left, right
}

enum Mode: String, Codable {
    case sequential, simultaneous

    func chirps(sampleRate: Double, band: Band, swapSweeps: Bool) -> [Chirp] {
        switch self {
        case .sequential:
            return Side.allCases.map {
                Chirp(sampleRate: sampleRate, frequencies: band.frequencies, ascending: ($0 == .left) != swapSweeps)
            }
        case .simultaneous:
            // Both bands sweep up in the first round and down after the swap. The
            // direction identifies the assignment even if listening starts mid-run.
            return band.split.flatMap { range in
                [true, false].map { Chirp(sampleRate: sampleRate, frequencies: range, ascending: $0) }
            }
        }
    }
}

struct Chirp {
    static let length = 0.024
    static let spacing = 0.200
    static let period = 1.0

    let sine: [Float]
    let cosine: [Float]
    let normalization: Float

    init(sampleRate: Double, frequencies: (Double, Double), ascending: Bool) {
        let count = Int((sampleRate * Self.length).rounded())
        let (low, high) = frequencies
        var sine = [Float]()
        var cosine = [Float]()
        var energy: Double = 0
        for frame in 0..<count {
            // The two tags are time reversals, with identical magnitude spectra.
            let index = ascending ? frame : count - 1 - frame
            let time = Double(index) / sampleRate
            let fraction = Double(index) / Double(count - 1)
            let envelope = 0.5 * (1 - cos(2 * .pi * fraction))
            let phase = 2 * .pi * (low * time + (high - low) * fraction * time / 2)
            sine.append(Float(envelope * sin(phase)))
            cosine.append(Float(envelope * cos(phase)))
            energy += envelope * envelope / 2
        }
        self.sine = sine
        self.cosine = cosine
        normalization = Float(energy)
    }
}

func stereoPair(format: AVAudioFormat, band: Band, mode: Mode, volume: Float, swapSweeps: Bool) throws -> AVAudioPCMBuffer {
    let rate = format.sampleRate
    try band.check(sampleRate: rate)
    let rounds = mode == .sequential ? 1 : 2
    let count = AVAudioFrameCount((rate * Chirp.period * Double(rounds)).rounded())
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
          let channels = buffer.floatChannelData else {
        throw ProbeError("Cannot allocate the stereo playback buffer.")
    }
    buffer.frameLength = count
    let chirps = mode.chirps(sampleRate: rate, band: band, swapSweeps: swapSweeps)
    for side in Side.allCases {
        let samples = channels[side.rawValue]
        samples.update(repeating: 0, count: Int(count))
        for round in 0..<rounds {
            let tag: Int
            let offset: Double
            switch mode {
            case .sequential:
                tag = side.rawValue
                offset = side == .left ? 0 : Chirp.spacing
            case .simultaneous:
                let bandIndex = round == 0 ? side.rawValue : 1 - side.rawValue
                tag = bandIndex * 2 + round
                offset = Double(round) * Chirp.period
            }
            let start = Int((rate * offset).rounded())
            for frame in chirps[tag].sine.indices {
                samples[start + frame] = volume * chirps[tag].sine[frame]
            }
        }
    }
    return buffer
}
