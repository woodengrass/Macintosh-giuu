import Accelerate
import Foundation

struct Match {
    let tag: Int
    let frame: Int64
    let power: Float
    let noise: Float

    var level: Float { decibels(power) }
    var snr: Float { decibels(power / noise) }
}

final class Detector {
    private struct PeakWindow {
        var strongest: Match?
        var finishAt: Int64 = 0
    }

    private let pairer: Pairer
    private let log: (String) -> Void
    private let sampleRate: Double
    private let chirps: [Chirp]
    private let window: Int
    private let hop: Int
    private let hold: Int64
    private var samples: [Float] = []
    private var firstFrame: Int64 = 0
    private var expectedFrame: Int64?
    private var noiseHistory: [[Float]]
    private var peakWindows: [PeakWindow]
    private var highestLevels: [Float]
    private var inputFrames = 0
    private var inputPeak: Float = 0

    init(sampleRate: Double, band: Band, mode: Mode, swapSweeps: Bool, log: @escaping (String) -> Void) {
        self.sampleRate = sampleRate
        self.log = log
        switch mode {
        case .sequential: pairer = SequentialPairs(sampleRate: sampleRate, log: log)
        case .simultaneous: pairer = SimultaneousPairs(sampleRate: sampleRate, log: log)
        }
        chirps = mode.chirps(sampleRate: sampleRate, band: band, swapSweeps: swapSweeps)
        window = chirps[0].sine.count
        hop = Int((sampleRate * 0.005).rounded())
        hold = Int64((sampleRate * 0.080).rounded())
        noiseHistory = Array(repeating: [], count: chirps.count)
        peakWindows = Array(repeating: PeakWindow(), count: chirps.count / 2)
        highestLevels = Array(repeating: -140, count: chirps.count)
    }

    func receive(_ frames: [Float], startingAt sampleTime: Int64?) {
        inputFrames += frames.count
        var peak: Float = 0
        vDSP_maxmgv(frames, 1, &peak, vDSP_Length(frames.count))
        inputPeak = max(inputPeak, peak)
        let start = sampleTime ?? expectedFrame ?? 0
        if start != expectedFrame {
            if expectedFrame != nil {
                log("Input clock discontinuity; resynchronizing.")
                flush()
            }
            samples.removeAll(keepingCapacity: true)
            noiseHistory = Array(repeating: [], count: chirps.count)
            firstFrame = start
        }
        expectedFrame = start + Int64(frames.count)
        samples.append(contentsOf: frames)
        var offset = 0
        while offset + hop + window - 1 <= samples.count {
            process(offset: offset, frame: firstFrame + Int64(offset))
            offset += hop
        }
        samples.removeFirst(offset)
        firstFrame += Int64(offset)
    }

    private func process(offset: Int, frame: Int64) {
        for group in peakWindows.indices {
            if frame >= peakWindows[group].finishAt, let hit = peakWindows[group].strongest {
                pairer.accept(hit)
                peakWindows[group].strongest = nil
            }
            let first = match(tag: group * 2, offset: offset, frame: frame)
            let second = match(tag: group * 2 + 1, offset: offset, frame: frame)
            guard let first, let second else { continue }
            let (winner, other) = first.power > second.power ? (first, second) : (second, first)
            guard winner.level >= -105, winner.snr >= 14, winner.power >= 4 * other.power else { continue }
            if let strongest = peakWindows[group].strongest {
                if winner.power > strongest.power { peakWindows[group].strongest = winner }
            } else {
                peakWindows[group] = PeakWindow(strongest: winner, finishAt: frame + hold)
            }
        }
    }

    private func match(tag: Int, offset: Int, frame: Int64) -> Match? {
        let chirp = chirps[tag]
        var real = [Float](repeating: 0, count: hop)
        var imag = real
        // Positive filter stride makes vDSP_conv a sliding correlation.
        samples.withUnsafeBufferPointer { input in
            let start = input.baseAddress! + offset
            vDSP_conv(start, 1, chirp.sine, 1, &real, 1, vDSP_Length(hop), vDSP_Length(window))
            vDSP_conv(start, 1, chirp.cosine, 1, &imag, 1, vDSP_Length(hop), vDSP_Length(window))
        }
        let scale = 1 / (chirp.normalization * chirp.normalization)
        var peak: Float = 0
        var sum: Float = 0
        var peakIndex = 0
        for index in 0..<hop {
            let power = scale * (real[index] * real[index] + imag[index] * imag[index])
            sum += power
            if power > peak {
                peak = power
                peakIndex = index
            }
        }
        highestLevels[tag] = max(highestLevels[tag], decibels(peak))
        let history = noiseHistory[tag].sorted()
        noiseHistory[tag].append(sum / Float(hop))
        if noiseHistory[tag].count > 40 { noiseHistory[tag].removeFirst() }
        guard history.count >= 20 else { return nil }
        return Match(tag: tag, frame: frame + Int64(peakIndex), power: peak,
                     noise: max(1e-14, history[history.count / 2]))
    }

    private func flush() {
        for hit in peakWindows.compactMap(\.strongest).sorted(by: { $0.frame < $1.frame }) {
            pairer.accept(hit)
        }
        peakWindows = Array(repeating: PeakWindow(), count: chirps.count / 2)
        pairer.flush()
    }

    func finish() -> PairResult {
        flush()
        let peaks = highestLevels.map { String(format: "%.1f", $0) }.joined(separator: " / ")
        log(String(format: "%@ | Mic %.1f s, peak %.1f dBFS | Template peaks %@ dBFS",
                   pairer.summary, Double(inputFrames) / sampleRate, decibels(inputPeak * inputPeak), peaks))
        return pairer.result
    }
}

private func decibels(_ power: Float) -> Float { 10 * log10(max(1e-14, power)) }
