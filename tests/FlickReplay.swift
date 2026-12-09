import AVFoundation
import Foundation

// Accelerometer's hardware path uses these clocks; replay supplies recorded times directly.
func hostSeconds(_ ticks: UInt64) -> TimeInterval { AVAudioTime.seconds(forHostTime: ticks) }
func uptime() -> TimeInterval { hostSeconds(mach_absolute_time()) }

@main struct FlickReplay {
  static func main() {
    // Times are seconds from the recording's first accelerometer sample.
    let motions: [(name: String, during: Range<Double>, expected: Int?)] = [
      ("8.55 s  這是甩", 8.45..<10.4, 1),
      ("13.34 s  這是甩", 13.2..<14.6, 1),
      ("28.63 s  這是甩 (knock)", 28.5..<29.3, 0),
      ("32.40 s  這不是甩", 32.3..<33.8, 0),
      ("40.24 s  這是甩", 40.1..<41.7, 1),
      ("43.67 s  這是甩", 43.5..<45.3, 1),
      ("47.31 s  這是甩", 46.8..<49.1, 1),
      ("54.93 s  這是甩 (lift)", 54.8..<58.6, 0),
      ("59.67 s  這不是甩", 59.5..<62.4, 0),
      ("63.78 s  這不是甩", 63.5..<66.8, 0),
      ("67.43 s  這不是甩", 67.2..<69.3, 0),
      ("80.94 s  這不是甩 (unresolved)", 80.8..<83.0, nil),
    ]
    var detector = Flick()
    var hits: [Double] = []
    let verbose = CommandLine.arguments.contains("--verbose")
    detector.onEvent = { hit, time, detail in
      if hit { hits.append(time) }
      if verbose {
        print(String(format: "%.3f", time), hit ? "accept" : "near miss", detail)
      }
    }

    // Fixture contains only original accelerometer values and relative timestamps.
    guard readLine() == "time_s,x_g,y_g,z_g" else { exit(2) }
    var counts = Array(repeating: 0, count: motions.count)
    var restSamples = 0
    while let line = readLine() {
      let values = line.split(separator: ",").compactMap { Double($0) }
      guard values.count == 4 else { exit(2) }
      let time = values[0]
      if let index = motions.firstIndex(where: { $0.during.contains(time) }) {
        counts[index] += 1
      } else {
        restSamples += 1
      }
      detector.sample(Accelerometer.Sample(
        time: time, x: values[1], y: values[2], z: values[3], magnitude: 0, spike: 0),
        armed: true)
    }

    guard restSamples > 0, counts.allSatisfy({ $0 > 0 }) else { exit(2) }
    var passed = true
    for motion in motions {
      let count = hits.filter { motion.during.contains($0) }.count
      let matches = motion.expected.map { $0 == count } ?? true
      passed = passed && matches
      let outcome = count == 0 ? "reject" : "accept ×\(count)"
      let note = matches ? "" : " — FAIL (expected \(motion.expected ?? 0) trigger)"
      print("\(motion.name): \(outcome)\(note)")
    }
    let restHits = hits.filter { time in !motions.contains { $0.during.contains(time) } }
    print("Rest / lead-in: \(restHits.isEmpty ? "no triggers" : "FAIL — triggers at \(restHits)")")
    exit(passed && restHits.isEmpty ? 0 : 1)
  }
}
