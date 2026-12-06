import Foundation

// One monotonic timebase for both asynchronous HID streams, labels and decisions.
final class MotionLog {
  struct Row {
    let t: Double
    let line: String
  }
  private let url = FileManager.default.temporaryDirectory.appendingPathComponent(
    "giuu-\(UUID()).csv")
  private var file: FileHandle?
  private var buffer = Data()
  private var ring: [Row] = [], start = 0, until = -Double.infinity
  var practice = false
  var label = "未標記"
  var error: ((String) -> Void)?
  init() {
    do {
      try Data("uptime_s,type,label,x,y,z,detail\n".utf8).write(to: url)
      file = try FileHandle(forWritingTo: url)
      try file?.seekToEnd()
    } catch { file = nil }
  }
  func close() {
    try? file?.close()
    file = nil
    try? FileManager.default.removeItem(at: url)
  }
  func sample(_ s: Accelerometer.Sample, gyro: Bool) {
    let row = Row(
      t: s.time,
      line: "\(s.time),\(gyro ? "gyro_deg_s" : "accel_g"),\(label),\(s.x),\(s.y),\(s.z),\n")
    if practice || s.time <= until {
      append(row.line)
      return
    }
    ring.append(row)
    while start < ring.count && ring[start].t < s.time - 0.6 { start += 1 }
    if start > 1600 {
      ring.removeFirst(start)
      start = 0
    }
  }
  func event(_ t: Double, _ detail: String) {
    for row in ring[start...] where row.t >= t - 0.6 { append(row.line) }
    ring.removeAll(keepingCapacity: true)
    start = 0
    until = t + 0.5
    append("\(t),event,\(label),,,,\(detail)\n")
  }
  private func append(_ line: String) {
    buffer.append(contentsOf: line.utf8)
    if buffer.count >= 65536 {
      do { try flush() } catch {
        self.error?(error.localizedDescription)
        buffer.removeAll()
      }
    }
  }
  private func flush() throws {
    guard let file else { throw Problem("無法開啟動作紀錄") }
    try file.write(contentsOf: buffer)
    buffer.removeAll(keepingCapacity: true)
  }
  func export(to target: URL) throws {
    try flush()
    try file?.synchronize()
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    try data.write(to: target, options: .atomic)
  }
}
