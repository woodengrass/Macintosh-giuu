import Foundation
import simd

// Detect a push followed by braking in the plane of the base. Peak g alone also detects knocks.
struct Flick {
  var threshold = 0.22
  var onEvent: ((Bool, Double, String) -> Void)?
  private(set) var level = 0.0
  private var gravity = SIMD3<Double>.zero, filtered = SIMD3<Double>.zero
  private var last = -1.0, quiet = 0.0, since = 0.0, cooldown = 0.0
  private var direction: SIMD2<Double>?, peak = 0.0, brake = 0.0, vertical = 0.0
  private var pushTime = 0.0, brakeTime = 0.0
  mutating func sample(_ s: Accelerometer.Sample, armed: Bool) {
    let v = SIMD3(s.x, s.y, s.z)
    let dt = s.time - last
    last = s.time
    if dt <= 0 || dt > 0.08 {
      gravity = v
      filtered = .zero
      direction = nil
      quiet = 0
      return
    }
    filtered += ((v - gravity) - filtered) * (1 - exp(-dt / 0.015))
    gravity += (v - gravity) * (1 - exp(-dt / 0.55))
    let planar = SIMD2(filtered.x, filtered.y)
    level = simd_length(planar)
    if !armed {
      direction = nil
      quiet = 0
      return
    }
    let onset = threshold * 0.45
    if direction == nil {
      if level < onset {
        quiet += dt
        return
      }
      defer { quiet = 0 }
      guard quiet >= 0.18, s.time >= cooldown else { return }
      direction = planar / level
      since = s.time
      peak = 0
      brake = 0
      vertical = 0
      pushTime = 0
      brakeTime = 0
    }
    guard let axis = direction else { return }
    let forward = simd_dot(axis, planar)
    let duration = s.time - since
    peak = max(peak, forward)
    brake = max(brake, -forward)
    vertical = max(vertical, abs(filtered.z))
    if forward >= threshold * 0.65 { pushTime += dt }
    if forward <= -threshold * 0.4 && pushTime >= 0.024 { brakeTime += dt }
    let hit =
      peak >= threshold && brake >= threshold * 0.55 && pushTime >= 0.024 && brakeTime >= 0.016
      && vertical < peak * 1.25 && duration >= 0.055
    if hit || duration >= 0.36 {
      let detail = String(
        format: "門檻 %.3f g｜推出 %.3f g / %.0f ms｜反向 %.3f g / %.0f ms｜垂直 %.3f g｜總長 %.0f ms", threshold,
        peak, pushTime * 1000, brake, brakeTime * 1000, vertical, duration * 1000)
      direction = nil
      quiet = 0
      cooldown = s.time + (hit ? 1 : 0.20)
      onEvent?(hit, s.time, detail)
    }
  }
}
