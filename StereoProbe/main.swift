import AVFoundation
import Foundation

struct ProbeError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private let usage = """
Usage:
  stereo-probe devices
  stereo-probe play   [signal options] [--volume 0.03] [--pairs N]
  stereo-probe listen [signal options] [--input DEVICE_ID] [--seconds N]
  stereo-probe both   [signal options] [--input DEVICE_ID] [--volume 0.03] [--pairs N]
  stereo-probe session pro|air

Signal options: --band audible|ultrasonic --mode sequential|simultaneous
Default: audible, sequential; current macOS input/output; run until Ctrl-C.
Match the signal options on both Macs. --swap-sweeps reverses the tags in sequential mode.
--volume is linear digital peak gain (0 < gain ≤ 1), separate from system volume.
Sequential: 1 s per pair; Δt = right peak − left peak − 200 ms (pair tolerance ±8 ms).
Simultaneous: 2 s per swapped pair; first L=A/R=B, then L=B/R=A; Δt = right peak − left peak.
The simultaneous listener confirms the 1 s alternating cadence before reporting rounds.
A positive Δt means the right matched-filter peak arrived later after subtracting the emission gap.
Levels/SNR use matched-filter peaks and a local noise baseline. Reflections can shift the strongest peak.
The verdict starts after 5 agreeing pairs and needs 80% agreement with |L−R| ≥ 3 dB.
"""

struct Options {
    enum Role: String { case play, listen, both }

    let role: Role
    var band: Band = .audible
    var mode: Mode = .sequential
    var volume: Float = 0.03
    var input: AudioDeviceID?
    var pairs: Int?
    var seconds: Double?
    var swapSweeps = false
    var plays: Bool { role != .listen }
    var listens: Bool { role != .play }

    init(_ arguments: [String]) throws {
        guard let first = arguments.first, let role = Role(rawValue: first) else {
            throw ProbeError("Choose play, listen, both, or devices.")
        }
        self.role = role
        var rest = arguments.dropFirst()
        while let option = rest.popFirst() {
            if option == "--swap-sweeps" {
                swapSweeps = true
                continue
            }
            guard let value = rest.popFirst() else { throw ProbeError("Missing value for \(option).") }
            switch option {
            case "--band":
                guard let band = Band(rawValue: value) else { throw ProbeError("Unknown band \(value).") }
                self.band = band
            case "--mode":
                guard let mode = Mode(rawValue: value) else { throw ProbeError("Unknown mode \(value).") }
                self.mode = mode
            case "--input" where listens:
                guard let id = AudioDeviceID(value), id != 0 else { throw ProbeError("Use an input ID from devices.") }
                input = id
            case "--volume" where plays:
                guard let gain = Float(value), gain > 0, gain <= 1 else {
                    throw ProbeError("Volume must be greater than 0 and at most 1.")
                }
                volume = gain
            case "--pairs" where plays:
                guard let count = Int(value), (1...300).contains(count) else {
                    throw ProbeError("Pairs must be an integer from 1 to 300.")
                }
                pairs = count
            case "--seconds" where role == .listen:
                guard let duration = Double(value), duration.isFinite, duration > 0 else {
                    throw ProbeError("Seconds must be a positive, finite number.")
                }
                seconds = duration
            default:
                throw ProbeError("Unknown option for \(role.rawValue): \(option).")
            }
        }
        if swapSweeps && mode == .simultaneous {
            throw ProbeError("Simultaneous mode swaps assignments automatically; omit --swap-sweeps.")
        }
    }
}

func requireMicrophone(guided: Bool = false, wait: (() throws -> Void)? = nil) throws {
    let instructions = "請在「系統設定 → 隱私權與安全性 → 麥克風」允許啟動探針的終端機（例如 Terminal／終端機），再重跑 Air 的指令。"
    if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
        print(guided ? "請在麥克風權限視窗按「允許」，讓這台 Mac 聽到測試聲。\n\(instructions)"
                     : "Waiting for microphone permission…")
        let permission = DispatchGroup()
        permission.enter()
        AVCaptureDevice.requestAccess(for: .audio) { _ in permission.leave() }
        while permission.wait(timeout: .now()) == .timedOut {
            if let wait {
                try wait()
            } else {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            }
        }
    }
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
        throw ProbeError(guided ? "Air 沒有麥克風權限。\(instructions)"
                               : "Microphone permission denied. Allow the terminal or runner in System Settings → Privacy & Security → Microphone, then rerun.")
    }
}

final class Listener {
    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "stereo-probe-detector")
    private let detector: Detector

    init(_ options: Options, log: @escaping (String) -> Void = { print($0) }) throws {
        let input = engine.inputNode
        let selected: Device
        if let id = options.input {
            guard let device = try Device.all().first(where: { $0.id == id }) else {
                throw ProbeError("Device \(id) is unavailable; run devices again.")
            }
            selected = device
        } else {
            selected = try Device.defaultInput()
        }
        guard selected.streamCount(scope: kAudioObjectPropertyScopeInput) > 0 else {
            throw ProbeError("\(selected.name) has no input streams; run devices again.")
        }
        try selected.select(on: input)
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { throw ProbeError("Input has no active format.") }
        try options.band.check(sampleRate: format.sampleRate)
        let detector = Detector(sampleRate: format.sampleRate, band: options.band, mode: options.mode,
                                swapSweeps: options.swapSweeps, log: log)
        self.detector = detector
        log("Input: \(selected.name) [\(selected.id)], \(Int(format.sampleRate)) Hz, channel 1 of \(format.channelCount)")
        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { [queue] buffer, time in
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { return }
            let count = Int(buffer.frameLength)
            let stride = buffer.stride
            let samples = stride == 1
                ? Array(UnsafeBufferPointer(start: channel, count: count))
                : (0..<count).map { channel[$0 * stride] }
            let frame = time.isSampleTimeValid ? time.sampleTime : nil
            queue.async { detector.receive(samples, startingAt: frame) }
        }
        do {
            try engine.start()
            let device = try Device.current(on: input)
            guard device.id == selected.id else {
                throw ProbeError("Requested input \(selected.id), but Core Audio opened \(device.id).")
            }
        } catch {
            engine.stop()
            input.removeTap(onBus: 0)
            throw error
        }
    }

    var isRunning: Bool { engine.isRunning }

    @discardableResult
    func stop() -> PairResult {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        return queue.sync { detector.finish() }
    }
}

final class Playback {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let pair: AVAudioPCMBuffer
    private(set) var finished = false

    init(_ options: Options, device: Device? = nil) throws {
        let output = engine.outputNode
        try device?.select(on: output)
        let hardware = output.outputFormat(forBus: 0)
        guard hardware.channelCount == 2, hardware.sampleRate > 0,
              let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Stereo) else {
            throw ProbeError("Select a two-channel output (e.g. built-in speakers) in System Settings → Sound.")
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channelLayout: layout)
        pair = try stereoPair(format: format, band: options.band, mode: options.mode, volume: options.volume,
                              swapSweeps: options.swapSweeps)
        engine.attach(player)
        engine.connect(player, to: output, format: format)
        try engine.start()
        do {
            let current = try Device.current(on: output)
            if let device, current.id != device.id {
                throw ProbeError("無法使用 Pro 的內建揚聲器。")
            }
            print("Output: \(current.name) [\(current.id)], \(Int(format.sampleRate)) Hz, stereo; HAL preferred channels: \(current.stereoChannels)")
        } catch {
            engine.stop()
            throw error
        }
    }

    var isRunning: Bool { engine.isRunning }

    func start(pairs: Int?) {
        if let pairs {
            for _ in 1..<pairs { player.scheduleBuffer(pair) }
            player.scheduleBuffer(pair, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                DispatchQueue.main.async { self?.finished = true }
            }
        } else {
            player.scheduleBuffer(pair, at: nil, options: .loops)
        }
        player.play()
    }

    func stop() {
        player.stop()
        engine.stop()
    }
}

private func run(_ options: Options) throws {
    let pairLabel: String
    switch options.mode {
    case .sequential:
        pairLabel = "pairs"
        let sweeps = options.swapSweeps ? "L down / R up" : "L up / R down"
        print("\(options.role.rawValue) sequential: \(options.band.description), \(sweeps), L then R (+200 ms).")
    case .simultaneous:
        pairLabel = "swapped pairs"
        let ranges = options.band.split.map { "\(Int($0.0))–\(Int($0.1)) Hz" }
        print("\(options.role.rawValue) simultaneous: A \(ranges[0]), B \(ranges[1]); L=A/R=B then L=B/R=A.")
    }
    if options.listens { try requireMicrophone() }
    let listener = try options.listens ? Listener(options) : nil
    defer { listener?.stop() }
    let playback = try options.plays ? Playback(options) : nil
    defer { playback?.stop() }
    var interrupted = false
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    interrupt.setEventHandler { interrupted = true }
    interrupt.resume()
    defer { interrupt.cancel() }
    if let playback {
        if listener != nil { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5)) }
        print("Playing \(options.pairs.map(String.init) ?? "repeating") \(pairLabel), gain \(options.volume).")
        playback.start(pairs: options.pairs)
    } else {
        print("Listening; start play on the sender. Ctrl-C prints the summary.")
    }
    let end = options.seconds.map { ProcessInfo.processInfo.systemUptime + $0 } ?? .infinity
    while !interrupted, playback?.finished != true, ProcessInfo.processInfo.systemUptime < end {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        guard playback?.isRunning != false, listener?.isRunning != false else {
            throw ProbeError("Audio stopped; check the devices and rerun.")
        }
    }
    if playback?.finished == true { print("Playback complete: \(options.pairs ?? 0) \(pairLabel).") }
}

setlinebuf(stdout)
let arguments = Array(CommandLine.arguments.dropFirst())
do {
    if arguments == ["--help"] || arguments == ["-h"] {
        print(usage)
    } else if arguments.first == "session" {
        guard arguments.count == 2, let role = SessionRole(rawValue: arguments[1]) else {
            throw ProbeError("請執行 stereo-probe session pro（發送）或 stereo-probe session air（接收）。")
        }
        try runSession(role)
    } else if arguments == ["devices"] {
        for device in try Device.all() {
            let input = device.streamCount(scope: kAudioObjectPropertyScopeInput) > 0
            let output = device.streamCount(scope: kAudioObjectPropertyScopeOutput) > 0
            let directions = [input ? "input" : nil, output ? "output" : nil].compactMap { $0 }.joined(separator: "/")
            if !directions.isEmpty { print("\(device.id) \(directions) \(device.name)") }
        }
    } else {
        try run(Options(arguments))
    }
} catch {
    fputs("stereo-probe: \(error.localizedDescription)\n", stderr)
    exit(EXIT_FAILURE)
}
