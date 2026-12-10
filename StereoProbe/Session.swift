import AudioToolbox
import Foundation

enum SessionRole: String {
    case pro, air
}

struct ProbeStage: Codable {
    static let pairs = 10
    let mode: Mode
    let band: Band
    let retry: Bool

    var gain: Float { retry ? 0.08 : 0.03 }
    var name: String {
        let timing = mode == .simultaneous ? "同時交錯" : "依序"
        let frequency = band == .ultrasonic ? "超音波" : "可聽音"
        return "\(timing)・\(frequency)"
    }
    var progress: String {
        let attempt = retry ? "　零組偵測：提高音量重試一次" : ""
        return "\(name)｜\(Self.pairs) 組｜訊號增益 \(gain)\(attempt)"
    }

    func options(for role: SessionRole, input: Device? = nil) throws -> Options {
        var options = try Options([role == .pro ? "play" : "listen"])
        options.mode = mode
        options.band = band
        options.volume = gain
        options.pairs = Self.pairs
        options.input = input?.id
        return options
    }
}

enum SessionMessage: Codable {
    case available
    case position(Side)
    case placed
    case stage(ProbeStage)
    case listening
    case played
    case reading(PairResult, [String])
    case summary(String)
    case finished
    case acknowledged
    case failure(String)
}

private let plan: [(Mode, Band)] = [
    (.simultaneous, .ultrasonic), (.sequential, .ultrasonic),
    (.simultaneous, .audible), (.sequential, .audible)
]

private extension Side {
    var chinese: String { self == .left ? "左" : "右" }
    var fileLabel: String { self == .left ? "left" : "right" }
}

private extension PairResult {
    var verdict: String { side?.chinese ?? "無法判斷" }
}

private func banner(_ title: String) {
    let tty = isatty(STDOUT_FILENO) == 1
    let bold = tty ? "\u{1b}[1m" : ""
    let reset = tty ? "\u{1b}[0m" : ""
    print("\n\(bold)━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n\(title)\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\(reset)")
}

private func showPlacement(_ position: Side) {
    banner("移動 MacBook Air → Pro 的\(position.chinese)側")
    print("相隔約 30 公分，兩台的前緣對齊，朝同一方向。\n放好後，只在 MacBook Air 按一次 Return。")
}

private func confirmPlacement(on link: SessionLink) throws {
    // The terminal delivers a line only after Return; keep pumping network and signals while waiting.
    var confirmation: Bool?
    let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
    input.setEventHandler {
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        if count <= 0 {
            confirmation = false
        } else if buffer.prefix(count).contains(10) {
            confirmation = true
        }
    }
    input.resume()
    defer { input.cancel() }
    try link.wait { confirmation != nil }
    guard confirmation == true else { throw ProbeError("無法讀取 Return。請在 Air 的終端機執行指令。") }
}

private func unexpectedMessage() -> ProbeError {
    ProbeError("兩台 Mac 的測試步驟不同步，請重新執行。")
}

func runSession(_ role: SessionRole) throws {
    let loop = SessionRunLoop()
    banner(role == .pro ? "MacBook Pro｜發送端　等待 Air" : "MacBook Air｜接收端　等待 Pro")
    let link = SessionLink(try findSessionPeer(role, loop: loop), loop: loop)
    defer { link.close() }
    try link.connect()
    print("已找到另一台 Mac，連線成功。")

    do {
        switch role {
        case .pro: try runSender(link)
        case .air: try runReceiver(link)
        }
    } catch {
        try? link.send(.failure(error.localizedDescription))
        throw error
    }
}

private func runSender(_ link: SessionLink) throws {
    print("等待 Air 開啟麥克風…")
    guard case .available = try link.next() else { throw unexpectedMessage() }
    let speaker = try SpeakerVolume(device: Device.builtIn(scope: kAudioObjectPropertyScopeOutput))
    let path = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent("stereo-probe-results", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    print("量測紀錄：\(path.path)")

    // Restore even if changing the test level itself only partially succeeds.
    do {
        try speaker.useTestLevel()
        print("Pro 內建揚聲器：測試音量 \(Int(SpeakerVolume.testLevel * 100))%，測試結束後會恢復。")
        try runPlan(link, speaker: speaker.device, path: path)
    } catch let sessionError {
        do {
            try speaker.restore()
            print("已恢復 Pro 原本的揚聲器音量和靜音狀態。")
        } catch {
            throw ProbeError("\(sessionError.localizedDescription)\n恢復 Pro 音量失敗：\(error.localizedDescription)")
        }
        throw sessionError
    }
    try speaker.restore()
    print("已恢復 Pro 原本的揚聲器音量和靜音狀態。")
    try link.send(.finished)
    guard case .acknowledged = try link.next(seconds: 10) else { throw unexpectedMessage() }
    banner("測試完成｜量測紀錄已存到 Pro")
    print(path.path)
}

private func runPlan(_ link: SessionLink, speaker: Device, path: URL) throws {
    var leftResults: [PairResult] = []
    var summaries: [String] = []
    for position in Side.allCases {
        showPlacement(position)
        try link.send(.position(position))
        guard case .placed = try link.next() else { throw unexpectedMessage() }
        print("位置已確認，量測期間請不要移動兩台 Mac。")
        var results: [PairResult] = []
        var summary = ["Air 在 Pro \(position.chinese)側｜結果"]
        for (index, setting) in plan.enumerated() {
            let (mode, band) = setting
            let stage = ProbeStage(mode: mode, band: band, retry: false)
            let initialResult = try playStage(stage, position: position, link: link, speaker: speaker, path: path)
            let retried = initialResult.pairs == 0
            let result = try retried
                ? playStage(ProbeStage(mode: mode, band: band, retry: true), position: position, link: link,
                            speaker: speaker, path: path)
                : initialResult
            results.append(result)

            var line = "\(stage.name)：判定\(result.verdict)（\(result.pairs) 組\(retried ? "，已提高音量重試" : "")）"
            if position == .left {
                line += "；換邊後比較"
            } else if let left = leftResults[index].side, let right = result.side {
                if left != right {
                    line += left == .left ? "；已翻轉（左 → 右）" : "；已翻轉，但與實際位置相反（右 → 左）"
                } else {
                    line += "；未翻轉（兩側都判定\(right.chinese)）"
                }
            } else {
                line += "；至少一側無法判斷，無法比較"
            }
            summary.append(line)
        }
        if position == .left { leftResults = results }
        let text = summary.joined(separator: "\n")
        summaries.append(text)
        try (summaries.joined(separator: "\n\n") + "\n").write(
            to: path.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        banner("本側量測完成")
        print(text)
        try link.send(.summary(text))
    }
}

private func playStage(_ stage: ProbeStage, position: Side, link: SessionLink, speaker: Device, path: URL) throws -> PairResult {
    print("\(position.chinese)側｜\(stage.progress)")
    let playback = try Playback(stage.options(for: .pro), device: speaker)
    defer { playback.stop() }
    try link.send(.stage(stage))
    guard case .listening = try link.next(seconds: 15) else { throw unexpectedMessage() }
    playback.start(pairs: ProbeStage.pairs)
    let duration = Double(ProbeStage.pairs) * Chirp.period * (stage.mode == .simultaneous ? 2 : 1)
    try link.wait(seconds: duration + 8) { playback.finished || !playback.isRunning }
    guard playback.finished else { throw ProbeError("Pro 的音訊播放中斷。") }
    try link.send(.played)
    guard case .reading(let result, let lines) = try link.next(seconds: 10) else { throw unexpectedMessage() }

    let attempt = stage.retry ? 2 : 1
    let file = "\(position.fileLabel)-\(stage.mode.rawValue)-\(stage.band.rawValue)-attempt-\(attempt).txt"
    let header = [
        "position=\(position.fileLabel) mode=\(stage.mode.rawValue) band=\(stage.band.rawValue)",
        "digital_gain=\(stage.gain) system_volume_target=\(SpeakerVolume.testLevel) pairs_sent=\(ProbeStage.pairs)",
        "attempt=\(attempt) retry=\(stage.retry) pairs_detected=\(result.pairs) verdict=\(result.verdict)"
    ]
    try ((header + lines).joined(separator: "\n") + "\n")
        .write(to: path.appendingPathComponent(file), atomically: true, encoding: .utf8)
    print("偵測到 \(result.pairs) 組｜判定：\(result.verdict)")
    return result
}

private func runReceiver(_ link: SessionLink) throws {
    try requireMicrophone(guided: true, wait: link.tick)
    let microphone = try Device.builtIn(scope: kAudioObjectPropertyScopeInput)
    try link.send(.available)
    var position: Side?
    while true {
        switch try link.next() {
        case .position(let side):
            showPlacement(side)
            try confirmPlacement(on: link)
            try link.send(.placed)
            position = side
            print("位置已確認，量測期間請不要移動兩台 Mac。")
        case .stage(let stage):
            guard let position else { throw unexpectedMessage() }
            print("\(position.chinese)側｜\(stage.progress)")
            try listenToStage(stage, input: microphone, link: link)
        case .summary(let text):
            banner("本側量測完成")
            print(text)
        case .finished:
            try link.send(.acknowledged)
            banner("測試完成｜量測紀錄已存到 Pro")
            return
        default:
            throw unexpectedMessage()
        }
    }
}

private func listenToStage(_ stage: ProbeStage, input: Device, link: SessionLink) throws {
    var lines: [String] = []
    let listener = try Listener(stage.options(for: .air, input: input), log: { lines.append($0) })
    do {
        // The detector needs quiet samples for its initial noise baseline.
        let warmup = ProcessInfo.processInfo.systemUptime + 0.5
        try link.wait(seconds: 2) { ProcessInfo.processInfo.systemUptime >= warmup }
        try link.send(.listening)
        guard case .played = try link.next(seconds: 30) else { throw unexpectedMessage() }
        guard listener.isRunning else { throw ProbeError("Air 的麥克風收音中斷。") }
    } catch {
        listener.stop()
        throw error
    }
    let result = listener.stop()
    try link.send(.reading(result, lines))
    print("偵測到 \(result.pairs) 組｜判定：\(result.verdict)")
}
