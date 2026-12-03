import CoreBluetooth
import Foundation
import os

final class Bluetooth: NSObject, CBCentralManagerDelegate, CBPeripheralManagerDelegate, CBPeripheralDelegate {
    struct Clock {
        let measuredAt: TimeInterval
        let offset: TimeInterval // peer uptime minus local uptime
        let rtt: TimeInterval
    }

    struct Reading {
        let time: TimeInterval
        let dbm: Int
        let fromConnection: Bool
    }

    struct Peer: Identifiable {
        let peripheral: CBPeripheral
        var id: UUID { peripheral.identifier }
        var token: UInt16?
        var readings: [Reading] = []
        var smooth: Double?
        var lastAdvertisement = -Double.infinity
        var characteristic: CBCharacteristic?
        var readStarted: TimeInterval?
        var nextConnect: TimeInterval = 0
        var clocks: [Clock] = []

        func clock(at now: TimeInterval) -> Clock? {
            guard peripheral.state == .connected,
                  let latest = clocks.last, now - latest.measuredAt < 8 else { return nil }
            return clocks.filter { now - $0.measuredAt < 20 && $0.rtt < 0.5 }.min { $0.rtt < $1.rtt }
        }
    }

    private let service = CBUUID(string: "98E068B0-4B7C-49D9-867A-C7D88788F414")
    private let exchange = CBUUID(string: "98E068B1-4B7C-49D9-867A-C7D88788F414")
    private let log = Logger(subsystem: "local.macintosh-giuu.bumplab", category: "BLE")
    private let token: UInt16
    private var central: CBCentralManager?
    private var server: CBPeripheralManager?
    private var peers: [UUID: Peer] = [:]
    private var scanStatus = "初始化掃描"
    private var advertiseStatus = "初始化廣播"

    var onStatus: ((String) -> Void)?
    var onRSSI: ((TimeInterval, UUID, Int, Double, String) -> Void)?
    var onClock: ((UUID, UInt16, Clock) -> Void)?
    var onBump: ((UInt16, TimeInterval) -> Void)?
    var onWriteError: ((UUID, String) -> Void)?

    init(token: UInt16) { self.token = token }

    func start() {
        central = CBCentralManager(delegate: self, queue: nil)
        server = CBPeripheralManager(delegate: self, queue: nil)
    }

    func snapshot(at now: TimeInterval) -> [Peer] {
        peers.values.filter { $0.peripheral.state == .connected ||
            now - max($0.lastAdvertisement, $0.readings.last?.time ?? 0) < 15 }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func poll(at now: TimeInterval) {
        for id in Array(peers.keys) {
            guard let peer = peers[id] else { continue }
            if peer.peripheral.state == .disconnected, now - peer.lastAdvertisement < 10, now >= peer.nextConnect {
                peers[id]?.nextConnect = now + 3
                central?.connect(peer.peripheral)
            }
            guard peer.peripheral.state == .connected else { continue }
            if now - peer.lastAdvertisement > 1.5 {
                peer.peripheral.readRSSI()
            }
            guard let characteristic = peer.characteristic else { continue }
            if let started = peer.readStarted {
                if now - started > 6 { central?.cancelPeripheralConnection(peer.peripheral) }
                continue
            }
            peers[id]?.readStarted = uptime()
            peer.peripheral.readValue(for: characteristic)
        }
    }

    func sendBump(at time: TimeInterval) {
        let packet = wire(time, token)
        for peer in peers.values where peer.peripheral.state == .connected {
            guard let characteristic = peer.characteristic else { continue }
            peer.peripheral.writeValue(packet, for: characteristic, type: .withResponse)
        }
    }

    private func wire(_ time: TimeInterval, _ token: UInt16) -> Data {
        var bits = time.bitPattern.littleEndian
        var code = token.littleEndian
        var data = withUnsafeBytes(of: &bits) { Data($0) }
        withUnsafeBytes(of: &code) { data.append(contentsOf: $0) }
        return data
    }

    private func unpack(_ data: Data?) -> (TimeInterval, UInt16)? {
        guard let data, data.count == 10 else { return nil }
        let bits = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        let code = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt16.self) }
        let time = Double(bitPattern: UInt64(littleEndian: bits))
        guard time.isFinite, time >= 0 else { return nil }
        return (time, UInt16(littleEndian: code))
    }

    private func publishStatus() {
        let status = "\(scanStatus)｜\(advertiseStatus)"
        log.notice("\(status, privacy: .public)")
        onStatus?(status)
    }

    private func explain(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOff: return "請開啟藍牙"
        case .unauthorized: return "藍牙權限未開啟（系統設定 → 隱私權與安全性 → 藍牙）"
        case .unsupported: return "此 Mac 不支援此藍牙功能"
        case .resetting: return "藍牙重設中"
        default: return "等待藍牙"
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            central.scanForPeripherals(withServices: [service],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            scanStatus = "掃描中（允許重複回報）"
        } else {
            peers.removeAll()
            scanStatus = explain(central.state)
        }
        publishStatus()
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if peripheral.state == .poweredOn {
            let entry = CBMutableCharacteristic(type: exchange, properties: [.read, .write],
                value: nil, permissions: [.readable, .writeable])
            let profile = CBMutableService(type: service, primary: true)
            profile.characteristics = [entry]
            peripheral.removeAllServices()
            peripheral.add(profile)
            advertiseStatus = "註冊服務中"
        } else {
            advertiseStatus = explain(peripheral.state)
        }
        publishStatus()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error {
            advertiseStatus = "服務註冊失敗：\(error.localizedDescription)"
            publishStatus()
        } else {
            peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [self.service]])
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        advertiseStatus = error.map { "廣播失敗：\($0.localizedDescription)" } ?? "廣播中"
        publishStatus()
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let now = uptime()
        if peers[peripheral.identifier] == nil {
            peers[peripheral.identifier] = Peer(peripheral: peripheral)
        }
        peers[peripheral.identifier]?.lastAdvertisement = now
        recordRSSI(RSSI.intValue, at: now, from: peripheral, fromConnection: false)
    }

    private func recordRSSI(_ value: Int, at now: TimeInterval, from peripheral: CBPeripheral, fromConnection: Bool) {
        guard (-127...20).contains(value), var peer = peers[peripheral.identifier] else { return }
        let previous = peer.readings.last?.time ?? -.infinity
        let smooth = previous < now - 5 ? Double(value) : 0.25 * Double(value) + 0.75 * (peer.smooth ?? Double(value))
        peer.smooth = smooth
        peer.readings.removeAll { now - $0.time > 25 }
        peer.readings.append(Reading(time: now, dbm: value, fromConnection: fromConnection))
        peers[peer.id] = peer
        onRSSI?(now, peer.id, value, smooth, fromConnection ? "connection" : "advertisement")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        peripheral.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        clearLink(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        clearLink(peripheral)
    }

    private func clearLink(_ peripheral: CBPeripheral) {
        peers[peripheral.identifier]?.characteristic = nil
        peers[peripheral.identifier]?.readStarted = nil
        peers[peripheral.identifier]?.clocks.removeAll()
        peers[peripheral.identifier]?.nextConnect = uptime() + 2
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let profile = peripheral.services?.first(where: { $0.uuid == service }), error == nil else {
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([exchange], for: profile)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let entry = service.characteristics?.first(where: { $0.uuid == exchange }), error == nil else {
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        peers[peripheral.identifier]?.characteristic = entry
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        if error == nil { recordRSSI(RSSI.intValue, at: uptime(), from: peripheral, fromConnection: true) }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { onWriteError?(peripheral.identifier, error.localizedDescription) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let now = uptime()
        let id = peripheral.identifier
        guard characteristic.uuid == exchange, let started = peers[id]?.readStarted else { return }
        peers[id]?.readStarted = nil
        guard error == nil, let (remote, peerToken) = unpack(characteristic.value) else { return }
        let clock = Clock(measuredAt: now, offset: remote - (started + now) / 2, rtt: now - started)
        if peers[id]?.token != peerToken {
            peers[id]?.clocks.removeAll()
            peers[id]?.token = peerToken
        }
        peers[id]?.clocks.removeAll { now - $0.measuredAt >= 20 }
        peers[id]?.clocks.append(clock)
        onClock?(id, peerToken, clock)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == exchange, request.offset == 0 else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = wire(uptime(), token)
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        let bumps = requests.compactMap { request in
            request.characteristic.uuid == exchange && request.offset == 0 ? unpack(request.value) : nil
        }
        guard bumps.count == requests.count else {
            peripheral.respond(to: first, withResult: .invalidAttributeValueLength)
            return
        }
        peripheral.respond(to: first, withResult: .success)
        for (time, sender) in bumps { onBump?(sender, time) }
    }
}
