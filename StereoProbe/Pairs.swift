import Foundation

protocol Pairer: AnyObject {
    func accept(_ match: Match)
    func flush()
    var summary: String { get }
    var result: PairResult { get }
}

struct PairResult: Codable {
    let pairs: Int
    let side: Side?
}

private let pairTolerance = 0.008

private struct Reading {
    let left: Match
    let right: Match
    let delta: Double

    var difference: Float { left.level - right.level }
    var line: String {
        String(format: "L %.1f R %.1f dBFS | L−R %+.1f dB | Δt(R−L) %+.3f ms | SNR L %.1f R %.1f dB",
               left.level, right.level, difference, delta * 1_000, left.snr, right.snr)
    }
}

private struct Verdict {
    private(set) var count = 0
    private var left = 0
    private var right = 0
    private var consistency: Double { count == 0 ? 0 : Double(max(left, right)) / Double(count) }
    var result: PairResult {
        let side: Side? = max(left, right) >= 5 && consistency >= 0.8
            ? (left >= right ? .left : .right) : nil
        return PairResult(pairs: count, side: side)
    }

    mutating func record(_ difference: Float) -> String {
        count += 1
        if difference >= 3 { left += 1 }
        if difference <= -3 { right += 1 }
        let verdict = result.side.map { $0 == .left ? "左" : "右" } ?? "無法判斷"
        return String(format: "%@ (%.0f%%; 左 %d / 右 %d / 中立 %d)",
                      verdict, 100 * consistency, left, right, count - left - right)
    }
}

final class SequentialPairs: Pairer {
    private let sampleRate: Double
    private let log: (String) -> Void
    private var leftCandidates: [Match] = []
    private var singleCount = 0
    private var verdict = Verdict()

    init(sampleRate: Double, log: @escaping (String) -> Void) {
        self.sampleRate = sampleRate
        self.log = log
    }

    func accept(_ match: Match) {
        while let left = leftCandidates.first,
              Double(match.frame - left.frame) / sampleRate > Chirp.spacing + pairTolerance {
            leftCandidates.removeFirst()
            singleCount += 1
        }
        if match.tag == Side.left.rawValue {
            leftCandidates.append(match)
        } else if let left = leftCandidates.first,
                  Double(match.frame - left.frame) / sampleRate >= Chirp.spacing - pairTolerance {
            let delta = Double(match.frame - left.frame) / sampleRate - Chirp.spacing
            let reading = Reading(left: left, right: match, delta: delta)
            let result = verdict.record(reading.difference)
            log(String(format: "#%02d %@ | %@", verdict.count, reading.line, result))
            leftCandidates.removeFirst()
        } else {
            singleCount += 1
        }
    }

    func flush() {
        singleCount += leftCandidates.count
        leftCandidates.removeAll()
    }

    var summary: String { "Received \(verdict.count) pairs, \(singleCount) unpaired candidates" }
    var result: PairResult { verdict.result }
}

final class SimultaneousPairs: Pairer {
    private struct Round {
        let reading: Reading
        let swapped: Bool
        let frame: Int64
    }

    private let sampleRate: Double
    private let log: (String) -> Void
    private let cadenceTolerance = 0.025
    private var candidates: [Match] = []
    private var pendingRounds: [Round] = []
    private var lastRound: Round?
    private var rounds = 0
    private var singleCount = 0
    private var verdict = Verdict()

    init(sampleRate: Double, log: @escaping (String) -> Void) {
        self.sampleRate = sampleRate
        self.log = log
    }

    func accept(_ match: Match) {
        // A and B peak windows finish independently, so hits can be emitted out of frame order.
        let previousCount = candidates.count
        candidates.removeAll { Double(match.frame - $0.frame) / sampleRate > 0.120 }
        singleCount += previousCount - candidates.count
        let otherBand = (match.tag + 2) % 4
        guard let index = candidates.firstIndex(where: {
            $0.tag == otherBand && abs(Double(match.frame - $0.frame) / sampleRate) <= pairTolerance
        }) else {
            candidates.append(match)
            return
        }
        let other = candidates.remove(at: index)
        let a = match.tag < 2 ? match : other
        let b = match.tag < 2 ? other : match
        let swapped = a.tag == 1
        let left = swapped ? b : a
        let right = swapped ? a : b
        let reading = Reading(left: left, right: right, delta: Double(right.frame - left.frame) / sampleRate)
        confirm(Round(reading: reading, swapped: swapped, frame: a.frame))
    }

    private func confirm(_ round: Round) {
        // A transient can excite both bands. Confirm the timed alternation before
        // reporting rounds, and allow up to two missed rounds while tracking it.
        if let lastRound {
            let elapsed = Double(round.frame - lastRound.frame) / sampleRate
            if elapsed <= 3 * Chirp.period + cadenceTolerance {
                let steps = Int((elapsed / Chirp.period).rounded())
                let alternates = round.swapped != lastRound.swapped
                guard steps >= 1, alternates == (steps % 2 == 1),
                      abs(elapsed - Double(steps) * Chirp.period) <= cadenceTolerance else {
                    singleCount += 2
                    return
                }
                report(round, previous: steps == 1 ? lastRound : nil)
                return
            }
            self.lastRound = nil
        }
        let previousCount = pendingRounds.count
        pendingRounds.removeAll {
            Double(round.frame - $0.frame) / sampleRate > Chirp.period + cadenceTolerance
        }
        singleCount += 2 * (previousCount - pendingRounds.count)
        if let previous = pendingRounds.first(where: {
            $0.swapped != round.swapped &&
                abs(Double(round.frame - $0.frame) / sampleRate - Chirp.period) <= cadenceTolerance
        }) {
            singleCount += 2 * (pendingRounds.count - 1)
            pendingRounds.removeAll()
            report(previous, previous: nil)
            report(round, previous: previous)
        } else {
            pendingRounds.append(round)
        }
    }

    private func report(_ round: Round, previous: Round?) {
        rounds += 1
        log(String(format: "Round %02d %@ | %@", rounds, round.swapped ? "L=B R=A" : "L=A R=B", round.reading.line))
        if round.swapped, let previous, !previous.swapped {
            report(previous.reading, round.reading)
        }
        lastRound = round
    }

    private func report(_ first: Reading, _ swapped: Reading) {
        // Averaging the reversed assignments cancels a shared band-level bias in dB.
        let difference = (first.difference + swapped.difference) / 2
        let delta = (first.delta + swapped.delta) / 2
        let aDifference = first.left.level - swapped.right.level
        let bDifference = swapped.left.level - first.right.level
        let result = verdict.record(difference)
        log(String(format: "Swap %02d mean L−R %+.1f dB | mean Δt(R−L) %+.3f ms | same-band L−R A %+.1f B %+.1f dB | %@",
                   verdict.count, difference, delta * 1_000, aDifference, bDifference, result))
    }

    func flush() {
        singleCount += candidates.count + 2 * pendingRounds.count
        candidates.removeAll()
        pendingRounds.removeAll()
        lastRound = nil
    }

    var summary: String { "Received \(rounds) rounds, \(verdict.count) swapped pairs, \(singleCount) unpaired candidates" }
    var result: PairResult { verdict.result }
}
