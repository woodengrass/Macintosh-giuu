import AVFoundation
import Foundation
import os

private enum TokenSignal {
    static let tones = [18_400.0, 19_200.0]
    static let bins = tones + [18_000.0, 19_600.0]
    static let preamble = [1, 0, 1, 1, 0, 0, 1, 0]
    static let subdivisions = 4
    static let frameSize = preamble.count + 24

    static func framesPerHop(_ sampleRate: Double) -> Int { Int((sampleRate * 0.005).rounded()) }

    static func checksum(_ token: UInt16) -> UInt8 {
        var crc: UInt8 = 0
        for byte in [UInt8(token >> 8), UInt8(truncatingIfNeeded: token)] {
            crc ^= byte
            for _ in 0..<8 {
                crc = crc & 0x80 == 0 ? crc << 1 : (crc << 1) ^ 0x07
            }
        }
        return crc
    }

    static func bits(_ token: UInt16) -> [Int] {
        let payload = (UInt32(token) << 8) | UInt32(checksum(token))
        return preamble + (0..<24).reversed().map { Int((payload >> $0) & 1) }
    }
}

final class Acoustic {
    struct Spectrum {
        let time: TimeInterval
        let level: Double
        let noise: Double
        var snr: Double { level - noise }
    }

    struct Detection {
        let spectrum: Spectrum
        let token: UInt16?
    }

    private let log = Logger(subsystem: "local.macintosh-giuu.bumplab", category: "Audio")
    private let token: UInt16
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var configObserver: NSObjectProtocol?
    private var generation = UUID()
    private var hasTap = false
    private var starting = false
    private var transmitting = false

    var isRunning: Bool { engine?.isRunning == true }
    var onStatus: ((String) -> Void)?
    var onSpectrum: ((Spectrum) -> Void)?
    var onDetection: ((Detection) -> Void)?
    var onTransmission: ((TimeInterval, Float) -> Void)?

    init(token: UInt16) { self.token = token }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        if hasTap { engine?.inputNode.removeTap(onBus: 0) }
        engine?.stop()
    }

    func start() {
        guard !starting, !isRunning else { return }
        stop()
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: startEngine()
        case .notDetermined:
            starting = true
            status("等待麥克風權限")
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] allowed in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.starting = false
                    if allowed { self.startEngine() } else { self.permissionDenied() }
                }
            }
        default: permissionDenied()
        }
    }

    private func permissionDenied() {
        status("請在「系統設定 → 隱私權與安全性 → 麥克風」允許本 App。")
    }

    private func status(_ message: String) {
        log.notice("\(message, privacy: .public)")
        onStatus?(message)
    }

    private func stop() {
        generation = UUID()
        transmitting = false
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        player?.stop()
        if hasTap { engine?.inputNode.removeTap(onBus: 0) }
        engine?.stop()
        hasTap = false
        engine = nil
        player = nil
    }

    private func startEngine() {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let microphone = engine.inputNode
        let input = microphone.outputFormat(forBus: 0)
        let output = engine.outputNode.inputFormat(forBus: 0)
        guard input.channelCount > 0, output.channelCount > 0,
              input.sampleRate >= 40_000, output.sampleRate >= 40_000,
              let playback = AVAudioFormat(standardFormatWithSampleRate: output.sampleRate, channels: 1) else {
            status("近超音波需要至少 40 kHz 的輸入和輸出；請選用內建麥克風與揚聲器。")
            return
        }

        let generation = generation
        let receiver = TokenReceiver(sampleRate: input.sampleRate)
        receiver.onSpectrum = { [weak self] reading in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                self.onSpectrum?(reading)
            }
        }
        receiver.onDetection = { [weak self] detection in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                self.log.notice("Token \(detection.token.map(String.init) ?? "decode failed", privacy: .public), SNR \(detection.spectrum.snr)")
                self.onDetection?(detection)
            }
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playback)
        microphone.installTap(onBus: 0, bufferSize: 1024, format: input) { buffer, time in
            receiver.receive(buffer, at: time)
        }
        self.engine = engine
        self.player = player
        hasTap = true
        do {
            try engine.start()
            status("麥克風接收中（\(Int(input.sampleRate)) Hz）")
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { [weak self] _ in
                guard let self, self.generation == generation else { return }
                self.stop()
                self.status("音訊裝置已變更，請重新啟動麥克風。")
            }
        } catch {
            stop()
            status("音訊無法啟動：\(error.localizedDescription)")
        }
    }

    func transmit(volume: Float) {
        guard isRunning, !transmitting, let player else { return }
        let format = player.outputFormat(forBus: 0)
        let length = TokenSignal.subdivisions * TokenSignal.framesPerHop(format.sampleRate)
        let count = length * TokenSignal.frameSize
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let samples = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        let fade = max(1, Int(format.sampleRate * 0.0015))
        for (index, bit) in TokenSignal.bits(token).enumerated() {
            let radiansPerSample = 2 * Double.pi * TokenSignal.tones[bit] / format.sampleRate
            for frame in 0..<length {
                let edge = min(frame, length - 1 - frame, fade)
                let envelope = (1 - cos(Double.pi * Double(edge) / Double(fade))) / 2
                samples[index * length + frame] = volume * Float(envelope * sin(Double(frame) * radiansPerSample))
            }
        }
        transmitting = true
        let generation = generation
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == generation else { return }
                self.transmitting = false
                self.log.notice("Token playback completed")
            }
        }
        if !player.isPlaying { player.play() }
        onTransmission?(uptime(), volume)
        log.notice("Token playback scheduled: \(count) frames, gain \(volume)")
    }
}

private final class TokenReceiver {
    private struct Symbol {
        let bit: Int
        let clear: Bool
        let power: Double
        let noise: Double
    }

    private let sampleRate: Double
    private let size: Int
    private let coefficients: [Double]
    private var previous = [Double](repeating: 0, count: TokenSignal.bins.count)
    private var older = [Double](repeating: 0, count: TokenSignal.bins.count)
    private var frames = 0
    private var hops = 0
    private var powers: [[Double]] = []
    private var phases = [[Symbol]](repeating: [], count: TokenSignal.subdivisions)
    private var pending: Acoustic.Detection?
    private var deliverAt = 0
    private var expectedTime: TimeInterval?
    var onSpectrum: ((Acoustic.Spectrum) -> Void)?
    var onDetection: ((Acoustic.Detection) -> Void)?

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        size = TokenSignal.framesPerHop(sampleRate)
        coefficients = TokenSignal.bins.map { 2 * cos(2 * .pi * $0 / sampleRate) }
    }

    func receive(_ buffer: AVAudioPCMBuffer, at timestamp: AVAudioTime) {
        guard let samples = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        let start = timestamp.isHostTimeValid ? hostSeconds(timestamp.hostTime) : uptime() - Double(count) / sampleRate
        if let expectedTime, abs(start - expectedTime) > 0.03 {
            previous = Array(repeating: 0, count: coefficients.count)
            older = previous
            frames = 0
            powers.removeAll()
            phases = Array(repeating: [], count: TokenSignal.subdivisions)
            pending = nil
        }
        expectedTime = start + Double(count) / sampleRate
        for i in 0..<count {
            for bin in coefficients.indices {
                let updated = Double(samples[i]) + coefficients[bin] * previous[bin] - older[bin]
                older[bin] = previous[bin]
                previous[bin] = updated
            }
            frames += 1
            if frames == size { finishHop(at: start + Double(i + 1) / sampleRate) }
        }
    }

    private func finishHop(at time: TimeInterval) {
        // Goertzel estimates 5 ms narrowband powers; four hops cover one symbol.
        let scale = 4 / (Double(size) * Double(size))
        let power = coefficients.indices.map { bin in
            max(1e-14, scale * (previous[bin] * previous[bin] + older[bin] * older[bin]
                - coefficients[bin] * previous[bin] * older[bin]))
        }
        previous = Array(repeating: 0, count: coefficients.count)
        older = previous
        frames = 0
        hops += 1
        powers.append(power)
        if powers.count > TokenSignal.subdivisions { powers.removeFirst() }
        guard powers.count == TokenSignal.subdivisions else { return }

        let averaged = coefficients.indices.map { bin in
            powers.reduce(0.0) { $0 + $1[bin] } / Double(powers.count)
        }
        let bit = averaged[1] > averaged[0] ? 1 : 0
        let signal = averaged[bit]
        let noise = (averaged[2] + averaged[3]) / 2
        let clear = signal > max(1e-10, 3 * noise, 2 * averaged[1 - bit])
        if hops % 50 == 0 {
            onSpectrum?(Acoustic.Spectrum(time: time, level: decibels(signal), noise: decibels(noise)))
        }

        let phase = hops % TokenSignal.subdivisions
        phases[phase].append(Symbol(bit: bit, clear: clear, power: signal, noise: noise))
        if phases[phase].count > TokenSignal.frameSize { phases[phase].removeFirst() }
        if let candidate = decode(phases[phase], at: time) {
            if let current = pending {
                if (candidate.token != nil && current.token == nil) ||
                    ((candidate.token != nil) == (current.token != nil) && candidate.spectrum.snr > current.spectrum.snr) {
                    pending = candidate
                }
            } else {
                pending = candidate
                deliverAt = hops + 8
            }
        }
        if let hit = pending, hops >= deliverAt {
            pending = nil
            onDetection?(hit)
        }
    }

    private func decode(_ symbols: [Symbol], at time: TimeInterval) -> Acoustic.Detection? {
        guard symbols.count == TokenSignal.frameSize,
              symbols.prefix(TokenSignal.preamble.count).map(\.bit) == TokenSignal.preamble,
              symbols.prefix(TokenSignal.preamble.count).filter(\.clear).count >= 7 else { return nil }
        let payload = symbols.dropFirst(TokenSignal.preamble.count)
        let bits = payload.reduce(UInt32(0)) { ($0 << 1) | UInt32($1.bit) }
        let token = UInt16(bits >> 8)
        let valid = TokenSignal.checksum(token) == UInt8(truncatingIfNeeded: bits) &&
            payload.filter(\.clear).count >= 21
        let power = symbols.reduce(0.0) { $0 + $1.power } / Double(symbols.count)
        let noise = symbols.reduce(0.0) { $0 + $1.noise } / Double(symbols.count)
        let end = Acoustic.Spectrum(time: time, level: decibels(power), noise: decibels(noise))
        return Acoustic.Detection(spectrum: end, token: valid ? token : nil)
    }

    private func decibels(_ power: Double) -> Double { 10 * log10(max(1e-14, power)) }
}
