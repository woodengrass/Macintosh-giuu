import Foundation
import simd

// Detect a push followed by braking in the plane of the base. Peak g alone also detects knocks.
struct Flick {
  static let defaultThreshold = 0.22
  var threshold = defaultThreshold {
    didSet {
      pulse = nil
      candidate = nil
    }
  }
  var onEvent: ((Bool, Double, String) -> Void)?
  private(set) var level = 0.0

  private struct Pulse {
    var axis: SIMD2<Double>
    let start: Double
    var peak: Double
    var peakTime: Double
    var vertical: Double
  }

  private struct Candidate {
    let push: Pulse
    var vertical: Double
    var brake = 0.0
    var brakeTime = 0.0
    var longestBrake = 0.0
  }

  private var gravity = SIMD3<Double>.zero, filtered = SIMD3<Double>.zero
  private var last = -1.0, cooldown = 0.0
  private var pulse: Pulse?
  private var candidate: Candidate?
  // A fixed floor separates directional pulses. The sensitivity only changes
  // how much acceleration a completed push and its brake must have.
  private let pulseFloor = 0.06
  private let minBrakeTime = 0.016
  // See Giuu/flick-brake-window-starts-at-push-peak.adr.md.
  private let brakeWindow = 0.24

  mutating func sample(_ s: Accelerometer.Sample, armed: Bool) {
    let v = SIMD3(s.x, s.y, s.z)
    let dt = s.time - last
    last = s.time
    if dt <= 0 || dt > 0.08 {
      gravity = v
      filtered = .zero
      pulse = nil
      candidate = nil
      return
    }
    filtered += ((v - gravity) - filtered) * (1 - exp(-dt / 0.015))
    gravity += (v - gravity) * (1 - exp(-dt / 0.55))
    let planar = SIMD2(filtered.x, filtered.y)
    level = simd_length(planar)
    guard armed, s.time >= cooldown else {
      pulse = nil
      candidate = nil
      return
    }

    let vertical = abs(filtered.z)
    if let push = pulse, simd_dot(push.axis, planar) < pulseFloor {
      pulse = nil
      if s.time - push.start >= 0.024 {
        if let candidate { report(candidate, at: s.time, hit: false) }
        candidate = Candidate(push: push, vertical: push.vertical)
      }
    }
    if var push = pulse {
      if level > push.peak {
        push.axis = planar / level
        push.peak = level
        push.peakTime = s.time
      }
      push.vertical = max(push.vertical, vertical)
      pulse = push
    } else if level >= pulseFloor {
      pulse = Pulse(axis: planar / level, start: s.time, peak: level, peakTime: s.time,
                    vertical: vertical)
    }

    guard var attempt = candidate else { return }
    if s.time - attempt.push.peakTime > brakeWindow {
      report(attempt, at: s.time, hit: false)
      candidate = nil
      return
    }
    let reverse = -simd_dot(attempt.push.axis, planar)
    attempt.brake = max(attempt.brake, reverse)
    attempt.brakeTime = reverse >= brakeThreshold(for: attempt.push) ? attempt.brakeTime + dt : 0
    attempt.longestBrake = max(attempt.longestBrake, attempt.brakeTime)
    attempt.vertical = max(attempt.vertical, vertical)
    let hit = attempt.push.peak >= threshold && attempt.brakeTime >= minBrakeTime
      && attempt.vertical < attempt.push.peak
    if hit {
      report(attempt, at: s.time, hit: true)
      candidate = nil
      pulse = nil
      cooldown = s.time + 1
    } else {
      candidate = attempt
    }
  }

  private func brakeThreshold(for push: Pulse) -> Double {
    max(threshold * 0.55, push.peak * 0.45)
  }

  private func report(_ attempt: Candidate, at time: Double, hit: Bool) {
    guard hit || attempt.push.peak >= threshold * 0.45 else { return }
    let numbers = String(
      format: "推出 %.3f g（門檻 %.3f g）｜反向 %.3f g / %.0f ms｜垂直 %.3f g",
      attempt.push.peak, threshold, attempt.brake, attempt.longestBrake * 1000, attempt.vertical)
    guard !hit else {
      onEvent?(true, time, numbers)
      return
    }
    var reasons: [String] = []
    if attempt.push.peak < threshold { reasons.append("推出力道不足") }
    if attempt.brake < brakeThreshold(for: attempt.push) {
      reasons.append("限時內反向煞停力道不足")
    } else if attempt.longestBrake < minBrakeTime {
      reasons.append("反向煞停太短")
    }
    if attempt.vertical >= attempt.push.peak { reasons.append("垂直動作過大") }
    onEvent?(false, time, reasons.joined(separator: "、") + "｜" + numbers)
  }
}
