import AVFoundation
import AppKit
import Charts
import SwiftUI
import os

func hostSeconds(_ ticks: UInt64) -> TimeInterval { AVAudioTime.seconds(forHostTime: ticks) }
func uptime() -> TimeInterval { hostSeconds(mach_absolute_time()) }
func tokenLabel(_ token: UInt16) -> String { String(format: "%04X", token) }
func number(_ value: Double, _ decimals: Int = 1) -> String { String(format: "%.*f", decimals, value) }

private final class SessionLog {
    enum Column: Int, CaseIterable {
        case utc_unix_s, local_uptime_s, event, local_token, peer, rssi_dbm, smoothed_dbm,
             x_g, y_g, z_g, magnitude_g, spike_g, threshold_g, audio_dbfs, noise_dbfs, snr_db,
             gain, peer_uptime_s, clock_peer_minus_local_s, rtt_s, peer_bump_minus_local_s, detail
    }

    private let token: String
    private let wallAtZero = Date().timeIntervalSince1970 - uptime()
    private(set) var data = Data((Column.allCases.map { String(describing: $0) }.joined(separator: ",") + "\r\n").utf8)

    init(token: UInt16) { self.token = tokenLabel(token) }

    func date(at time: TimeInterval) -> Date { Date(timeIntervalSince1970: wallAtZero + time) }

    func append(_ event: String, at time: TimeInterval, peer: String = "",
                _ values: [(Column, Double)] = [], detail: String = "") {
        var columns = [String](repeating: "", count: Column.allCases.count)
        columns[Column.utc_unix_s.rawValue] = number(wallAtZero + time, 6)
        columns[Column.local_uptime_s.rawValue] = number(time, 6)
        columns[Column.event.rawValue] = event
        columns[Column.local_token.rawValue] = token
        columns[Column.peer.rawValue] = peer
        for (column, value) in values { columns[column.rawValue] = String(value) }
        columns[Column.detail.rawValue] = "\"" + detail.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        data.append(contentsOf: (columns.joined(separator: ",") + "\r\n").utf8)
    }
}

final class Lab: ObservableObject {
    struct Correlation {
        let delta: TimeInterval
        let rtt: TimeInterval
        let remoteTime: TimeInterval
        let localTime: TimeInterval
    }

    let token = UInt16.random(in: .min ... .max)
    private lazy var bluetooth = Bluetooth(token: token)
    private let accelerometer = Accelerometer()
    private lazy var acoustic = Acoustic(token: token)
    private lazy var csv = SessionLog(token: token)
    private let log = Logger(subsystem: "local.macintosh-giuu.bumplab", category: "Session")
    private var timer: Timer?
    private var lastPoll = -Double.infinity
    private var lastLocalBumps: [TimeInterval] = []
    private var incomingBumps: [UInt16: [TimeInterval]] = [:]
    private var matchedBumps: [UInt16: [TimeInterval: Correlation]] = [:]
    private var latestSample: Accelerometer.Sample?
    private let timeFormat = Date.VerbatimFormatStyle(format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits).\(secondFraction: .fractional(3))",
                                                      locale: Locale(identifier: "zh_Hant"), timeZone: .current, calendar: .current)

    @Published private(set) var bluetoothStatus = "初始化藍牙"
    @Published private(set) var imuStatus = "正在尋找內建加速度計"
    @Published private(set) var audioStatus = "尚未啟動麥克風"
    @Published private(set) var peers: [Bluetooth.Peer] = []
    @Published private(set) var sample: Accelerometer.Sample?
    @Published private(set) var bumps: [Accelerometer.Sample] = []
    @Published private(set) var spectrum: Acoustic.Spectrum?
    @Published private(set) var acousticPeers: [UInt16: Acoustic.Spectrum] = [:]
    @Published private(set) var candidate: Acoustic.Detection?
    @Published private(set) var selfDetection: Acoustic.Spectrum?
    @Published private(set) var lastTransmission: TimeInterval?
    @Published private(set) var correlations: [UInt16: Correlation] = [:]
    @Published private(set) var now = uptime()
    @Published var volume = 0.06
    @Published var threshold = 0.14 {
        didSet {
            accelerometer.threshold = threshold
            csv.append("bump_threshold", at: uptime(), [(.threshold_g, threshold)])
        }
    }

    var micRunning: Bool { acoustic.isRunning }

    func start() {
        guard timer == nil else { return }
        csv.append("session_start", at: uptime(), [(.threshold_g, threshold), (.gain, volume)],
                   detail: Host.current().localizedName ?? "")
        bluetooth.onStatus = { [weak self] message in
            self?.bluetoothStatus = message
            self?.csv.append("ble_status", at: uptime(), detail: message)
        }
        bluetooth.onRSSI = { [weak self] time, peer, rssi, smooth, source in
            self?.csv.append("ble_rssi", at: time, peer: peer.uuidString,
                             [(.rssi_dbm, Double(rssi)), (.smoothed_dbm, smooth)], detail: source)
        }
        bluetooth.onClock = { [weak self] id, peer, clock in
            self?.csv.append("ble_clock", at: clock.measuredAt, peer: tokenLabel(peer),
                             [(.clock_peer_minus_local_s, clock.offset), (.rtt_s, clock.rtt)],
                             detail: id.uuidString)
        }
        bluetooth.onWriteError = { [weak self] peer, message in
            self?.csv.append("ble_bump_send_failed", at: uptime(), peer: peer.uuidString, detail: message)
        }
        bluetooth.onBump = { [weak self] peer, time in
            guard let self, peer != self.token else { return }
            self.incomingBumps[peer, default: []].append(time)
            self.csv.append("peer_bump_received", at: uptime(), peer: tokenLabel(peer), [(.peer_uptime_s, time)])
        }
        accelerometer.onStatus = { [weak self] message in
            self?.imuStatus = message
            self?.csv.append("imu_status", at: uptime(), detail: message)
        }
        accelerometer.onSample = { [weak self] sample in
            self?.latestSample = sample
            self?.logAcceleration("acceleration", sample)
        }
        accelerometer.onBump = { [weak self] sample in
            guard let self else { return }
            self.bumps.insert(sample, at: 0)
            if self.bumps.count > 6 { self.bumps.removeLast() }
            self.lastLocalBumps.append(sample.time)
            self.bluetooth.sendBump(at: sample.time)
            self.logAcceleration("local_bump", sample)
            self.log.notice("Bump at \(sample.time), spike \(sample.spike) g")
        }
        acoustic.onStatus = { [weak self] message in
            self?.audioStatus = message
            self?.csv.append("audio_status", at: uptime(), detail: message)
        }
        acoustic.onSpectrum = { [weak self] reading in
            if self?.spectrum == nil {
                self?.log.notice("Microphone analysis produced its first spectrum: \(reading.level) dBFS")
            }
            self?.spectrum = reading
            self?.logAudio("audio_band", reading)
        }
        acoustic.onDetection = { [weak self] detection in
            guard let self else { return }
            let peer = detection.token
            if peer == self.token {
                self.selfDetection = detection.spectrum
                self.logAudio("audio_self", detection.spectrum, peer: peer)
            } else if let peer, self.peers.contains(where: { $0.token == peer }) {
                self.acousticPeers[peer] = detection.spectrum
                self.logAudio("audio_peer", detection.spectrum, peer: peer)
            } else {
                self.candidate = detection
                self.logAudio(peer == nil ? "audio_decode_failed" : "audio_unknown_token", detection.spectrum, peer: peer)
            }
        }
        acoustic.onTransmission = { [weak self] time, volume in
            self?.lastTransmission = time
            self?.csv.append("audio_sent", at: time, [(.gain, Double(volume))])
        }
        bluetooth.start()
        accelerometer.start()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.refresh() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    deinit { timer?.invalidate() }

    func startMicrophone() { acoustic.start() }
    func sendToken() { acoustic.transmit(volume: Float(volume)) }
    func retryAccelerometer() {
        latestSample = nil
        sample = nil
        accelerometer.start(requestPermission: true)
    }

    func displayTime(_ time: TimeInterval) -> String { csv.date(at: time).formatted(timeFormat) }

    func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "BumpLab-\(tokenLabel(token)).csv"
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                try self.csv.data.write(to: url, options: .atomic)
                self.log.notice("CSV exported: \(self.csv.data.count) bytes")
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    private func refresh() {
        now = uptime()
        if now - lastPoll >= 1 {
            bluetooth.poll(at: now)
            lastPoll = now
        }
        peers = bluetooth.snapshot(at: now)
        sample = latestSample.flatMap { now - $0.time < 2 ? $0 : nil }
        lastLocalBumps.removeAll { now - $0 > 20 }
        guard let latestLocal = lastLocalBumps.last else { return }
        for peer in peers {
            guard let code = peer.token, code != token, let clock = peer.clock(at: now) else { continue }
            incomingBumps[code]?.removeAll { now - ($0 - clock.offset) > 25 }
            matchedBumps[code] = matchedBumps[code]?.filter { now - $0.key < 20 }
            guard let remoteBumps = incomingBumps[code], !remoteBumps.isEmpty else { continue }
            for local in lastLocalBumps {
                guard let close = remoteBumps.min(by: {
                    abs($0 - clock.offset - local) < abs($1 - clock.offset - local)
                }) else { continue }
                let delta = close - clock.offset - local
                guard abs(delta) <= 0.12 + clock.rtt / 2 else { continue }
                if let old = matchedBumps[code]?[local], old.remoteTime == close { continue }
                let match = Correlation(delta: delta, rtt: clock.rtt, remoteTime: close, localTime: local)
                matchedBumps[code, default: [:]][local] = match
                csv.append("bump_correlation", at: local, peer: tokenLabel(code),
                           [(.peer_uptime_s, close), (.clock_peer_minus_local_s, clock.offset), (.rtt_s, clock.rtt),
                            (.peer_bump_minus_local_s, delta)])
            }
            if let match = matchedBumps[code]?[latestLocal] { correlations[code] = match }
        }
    }

    private func logAcceleration(_ event: String, _ sample: Accelerometer.Sample) {
        csv.append(event, at: sample.time, [(.x_g, sample.x), (.y_g, sample.y), (.z_g, sample.z),
                   (.magnitude_g, sample.magnitude), (.spike_g, sample.spike), (.threshold_g, threshold)])
    }

    private func logAudio(_ event: String, _ reading: Acoustic.Spectrum, peer: UInt16? = nil) {
        csv.append(event, at: reading.time, peer: peer.map(tokenLabel) ?? "",
                   [(.audio_dbfs, reading.level), (.noise_dbfs, reading.noise), (.snr_db, reading.snr)])
    }
}

@main
struct BumpLabApp: App {
    @StateObject private var lab = Lab()

    var body: some Scene {
        Window("碰觸量測", id: "lab") {
            LabView(lab: lab)
                .task { lab.start() }
        }
        .defaultSize(width: 1060, height: 560)
    }
}

struct LabView: View {
    @ObservedObject var lab: Lab

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("碰觸量測").font(.title2.bold())
                Text("本機代碼 \(tokenLabel(lab.token))").foregroundStyle(.secondary)
                Spacer()
                Button("匯出 CSV…", action: lab.export)
            }
            ScrollView {
                HStack(alignment: .top, spacing: 12) {
                    panel("藍牙 RSSI") { bluetooth }
                    panel("加速度與碰觸") { accelerometer }
                    panel("近超音波") { audio }
                }
                panel("碰觸時間比對") { correlation }
                    .padding(.top, 8)
            }
        }
        .padding(16)
        .frame(minWidth: 840, minHeight: 450)
    }

    private func panel<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
        } label: {
            Text(title).font(.headline)
        }
    }

    private var bluetooth: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(lab.bluetoothStatus)
            if lab.peers.isEmpty {
                Text("等待附近的碰觸量測 App").foregroundStyle(.secondary)
            }
            ForEach(lab.peers) { peer in
                Divider()
                Text(peer.token.map { "對方 \(tokenLabel($0))" } ?? "已發現，正在讀取對方代碼")
                let readings = peer.readings.filter { lab.now - $0.time < 20 }
                if let current = readings.last, let smooth = peer.smooth {
                    Text("即時 \(current.dbm) dBm｜平滑 \(number(smooth)) dBm")
                        .monospacedDigit()
                    Text(current.fromConnection ? "來源：藍牙連線" : "來源：藍牙廣播")
                        .foregroundStyle(.secondary)
                    if lab.now - current.time > 3 {
                        Text("上次更新：\(lab.displayTime(current.time))").foregroundStyle(.secondary)
                    }
                    Chart(Array(readings.enumerated()), id: \.offset) { point in
                        let second = point.element.time - lab.now
                        if readings.count == 1 {
                            PointMark(x: .value("秒", second), y: .value("dBm", point.element.dbm))
                        } else {
                            LineMark(x: .value("秒", second), y: .value("dBm", point.element.dbm))
                        }
                    }
                    .chartXScale(domain: -20.0...0.0)
                    .chartYScale(domain: min(-105, readings.map(\.dbm).min() ?? -105)...max(0, readings.map(\.dbm).max() ?? 0))
                    .frame(height: 95)
                    .accessibilityLabel("最近 20 秒的 RSSI，單位 dBm")
                }
            }
        }
    }

    private var accelerometer: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(lab.imuStatus)
            Button("檢查權限／重試", action: lab.retryAccelerometer)
            if let sample = lab.sample {
                Text("總加速度 \(number(sample.magnitude, 3)) g")
                    .font(.headline.monospacedDigit())
                Text("去除重力後 \(number(sample.spike, 3)) g")
                    .monospacedDigit()
            } else {
                Text("目前沒有有效的即時讀值，可按「檢查權限／重試」。").foregroundStyle(.secondary)
            }
            Text("碰觸門檻：\(number(lab.threshold, 2)) g").monospacedDigit()
            Slider(value: $lab.threshold, in: 0.02...0.8, step: 0.01) { Text("碰觸門檻") }
                .labelsHidden()
            if lab.bumps.isEmpty {
                Text("尚未偵測到碰觸").foregroundStyle(.secondary)
            }
            ForEach(lab.bumps, id: \.time) { bump in
                Text("\(lab.displayTime(bump.time))　\(number(bump.spike, 3)) g").monospacedDigit()
            }
        }
    }

    private var audio: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(lab.audioStatus)
            HStack {
                Button("啟動麥克風", action: lab.startMicrophone).disabled(lab.micRunning)
                Button("發送訊號", action: lab.sendToken).disabled(!lab.micRunning)
            }
            Text("輸出增益 \(Int((lab.volume * 100).rounded()))%")
            Slider(value: $lab.volume, in: 0.01...0.25, step: 0.01) { Text("輸出增益") }
                .labelsHidden()
            if let time = lab.lastTransmission {
                Text("上次發送 \(lab.displayTime(time))").foregroundStyle(.secondary)
            }
            if lab.micRunning, let reading = lab.spectrum {
                Text("頻帶即時：\(number(reading.level)) dBFS｜\(number(reading.snr)) dB")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            ForEach(lab.peers) { peer in
                if let code = peer.token, code != lab.token {
                    if let reading = lab.acousticPeers[code] {
                        signal("對方 \(tokenLabel(code)) 已解碼", reading)
                    } else {
                        Text("等待對方 \(tokenLabel(code)) 的訊號").foregroundStyle(.secondary)
                    }
                }
            }
            if let candidate = lab.candidate {
                let text = candidate.token.map { "已解碼 \((tokenLabel($0)))，未經藍牙辨識" } ?? "偵測到前導訊號，未解碼"
                signal(text, candidate.spectrum)
            }
            if let selfDetection = lab.selfDetection {
                signal("本機回音已解碼", selfDetection)
            }
            if lab.acousticPeers.isEmpty, lab.candidate == nil, lab.selfDetection == nil {
                Text("目前未解碼任何訊號").foregroundStyle(.secondary)
            }
        }
    }

    private func signal(_ text: String, _ reading: Acoustic.Spectrum) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(text)　\(lab.displayTime(reading.time))")
            Text("\(number(reading.level)) dBFS｜SNR \(number(reading.snr)) dB").monospacedDigit()
        }
    }

    private var correlation: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("以藍牙往返估計時鐘差。校正後碰觸相差 120 ms 內視為同時；正值代表對方較晚。")
                .foregroundStyle(.secondary)
            if lab.peers.isEmpty {
                Text("等待藍牙對方連線").foregroundStyle(.secondary)
            }
            ForEach(lab.peers) { peer in
                if let token = peer.token, token == lab.token {
                    Text("量測代碼重複，請重新啟動其中一台。")
                } else if let token = peer.token, let clock = peer.clock(at: lab.now) {
                    Text("對方 \(tokenLabel(token))｜時鐘差 \(number(clock.offset * 1_000)) ms｜往返 \(number(clock.rtt * 1_000)) ms")
                        .monospacedDigit()
                    if let bump = lab.bumps.first {
                        if let result = lab.correlations[token], result.localTime == bump.time {
                            let uncertainty = result.rtt / 2
                            let simultaneous = abs(result.delta) + uncertainty <= 0.12 ? "時間吻合" : "時間可能吻合"
                            Text("\(lab.displayTime(bump.time)) \(simultaneous)：\(String(format: "%+.1f", result.delta * 1_000)) ms（±\(number(uncertainty * 1_000)) ms）")
                                .monospacedDigit()
                        } else {
                            Text(lab.now - bump.time < 2 ? "等待對方碰觸" : "\(lab.displayTime(bump.time)) 未比對到同時碰觸")
                        }
                    } else {
                        Text("尚無本機碰觸")
                    }
                } else {
                    Text("等待時鐘同步")
                }
            }
        }
    }
}
