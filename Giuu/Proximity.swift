import CoreBluetooth
import CryptoKit
import Foundation

struct Ticket {
  let key: Data
  var name: String { SHA256.hash(data: key).prefix(12).map { String(format: "%02x", $0) }.joined() }

  init(local: Curve25519.KeyAgreement.PrivateKey, remote: Data) throws {
    let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remote)
    let shared = try local.sharedSecretFromKeyAgreement(with: peer)
    let secret = shared.hkdfDerivedSymmetricKey(
      using: SHA256.self, salt: Data("giuu-v1".utf8), sharedInfo: Data(), outputByteCount: 32)
    key = secret.withUnsafeBytes { Data($0) }
  }
}

struct SignalWindow {
  var readings: [(Double, Int)] = []
  mutating func add(_ dbm: Int, at now: Double) {
    readings.removeAll { now - $0.0 > 4 }
    if (-120 ... -1).contains(dbm) { readings.append((now, dbm)) }
  }
  func median(at now: Double) -> Int? {
    let recent = readings.filter { now - $0.0 <= 4 }
    guard recent.count >= 3, let first = recent.first, let last = recent.last,
      last.0 - first.0 >= 1, now - last.0 < 1.6
    else { return nil }
    let sorted = recent.map(\.1).sorted()
    return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
  }
}

final class Proximity: NSObject, CBCentralManagerDelegate, CBPeripheralManagerDelegate,
  CBPeripheralDelegate
{
  let service = CBUUID(string: "D7C73B0C-582F-451A-9F92-EBD061C2BC30")
  let exchange = CBUUID(string: "D7C73B0D-582F-451A-9F92-EBD061C2BC30")
  private let identity = Curve25519.KeyAgreement.PrivateKey()
  private var scanner: CBCentralManager!
  private var radio: CBPeripheralManager!
  private struct Peer {
    let device: CBPeripheral
    var signal = SignalWindow()
    var seen: Double
    var characteristic: CBCharacteristic?
  }
  private var peers: [UUID: Peer] = [:]
  private var pending: (id: UUID, key: Curve25519.KeyAgreement.PrivateKey, ticket: Ticket?)?
  var incoming: ((Ticket) -> Bool)?
  var outgoing: ((Ticket) -> Void)?
  var failure: ((String) -> Void)?
  private(set) var advertising = false
  private var now: Double { ProcessInfo.processInfo.systemUptime }
  func start() {
    scanner = CBCentralManager(delegate: self, queue: nil)
    radio = CBPeripheralManager(delegate: self, queue: nil)
  }
  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    peers.removeAll()
    if central.state == .poweredOn {
      central.scanForPeripherals(
        withServices: [service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }
  }
  func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
    advertising = false
    guard peripheral.state == .poweredOn else { return }
    let item = CBMutableService(type: service, primary: true)
    item.characteristics = [
      CBMutableCharacteristic(
        type: exchange, properties: [.read, .write], value: nil,
        permissions: [.readable, .writeable])
    ]
    peripheral.removeAllServices()
    peripheral.add(item)
  }
  func peripheralManager(
    _ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?
  ) {
    if error == nil {
      peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [service.uuid]])
    }
  }
  func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
    advertising = error == nil
  }
  func centralManager(
    _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any], rssi RSSI: NSNumber
  ) {
    let id = peripheral.identifier
    if peers[id] == nil { peers[id] = Peer(device: peripheral, seen: now) }
    peers[id]?.seen = now
    if peripheral.state != .connected { peers[id]?.signal.add(RSSI.intValue, at: now) }
    if peripheral.state == .disconnected { central.connect(peripheral) }
  }
  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    peripheral.delegate = self
    peripheral.discoverServices([service])
  }
  func centralManager(
    _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
  ) { peers.removeValue(forKey: peripheral.identifier) }
  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    if let s = peripheral.services?.first(where: { $0.uuid == service }) {
      peripheral.discoverCharacteristics([exchange], for: s)
    }
  }
  func peripheral(
    _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
  ) {
    peers[peripheral.identifier]?.characteristic = service.characteristics?.first {
      $0.uuid == exchange
    }
  }
  func poll() {
    for (id, peer) in peers {
      if peer.device.state == .connected {
        peer.device.readRSSI()
      } else if now - peer.seen > 10 {
        scanner.cancelPeripheralConnection(peer.device)
        peers.removeValue(forKey: id)
      }
    }
  }
  func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
    if error == nil { peers[peripheral.identifier]?.signal.add(RSSI.intValue, at: now) }
  }
  private var ranked: [(Peer, Int)] {
    peers.values.compactMap { p in p.signal.median(at: now).map { (p, $0) } }.sorted { $0.1 > $1.1 }
  }
  var summary: String {
    let strength = ranked.first.map { "最近訊號：\($0.1) dBm" } ?? "等待附近的 Mac"
    return (advertising ? "廣播中" : "未廣播，請檢查藍牙權限") + "｜" + strength
  }
  func select() {
    let candidates = ranked
    guard let (p, strength) = candidates.first, strength >= -60, let c = p.characteristic else {
      failure?("沒有夠近且就緒的 Mac")
      return
    }
    guard candidates.count == 1 || strength - candidates[1].1 >= 6 else {
      failure?("兩台 Mac 訊號相近，請靠近其中一台")
      return
    }
    let key = Curve25519.KeyAgreement.PrivateKey()
    pending = (p.device.identifier, key, nil)
    p.device.readValue(for: c)
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
      if self?.pending?.key.publicKey.rawRepresentation == key.publicKey.rawRepresentation {
        self?.fail()
      }
    }
  }
  private func fail() {
    pending = nil
    failure?("藍牙交握失敗或逾時")
  }
  func peripheral(
    _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
  ) {
    guard let step = pending, step.id == peripheral.identifier, characteristic.uuid == exchange
    else { return }
    guard error == nil, let data = characteristic.value,
      let ticket = try? Ticket(local: step.key, remote: data)
    else {
      fail()
      return
    }
    pending?.ticket = ticket
    peripheral.writeValue(
      step.key.publicKey.rawRepresentation, for: characteristic, type: .withResponse)
  }
  func peripheral(
    _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?
  ) {
    guard let step = pending, peripheral.identifier == step.id else { return }
    guard error == nil, let ticket = step.ticket else {
      fail()
      return
    }
    pending = nil
    outgoing?(ticket)
  }
  func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
    let data = identity.publicKey.rawRepresentation
    guard request.characteristic.uuid == exchange, request.offset <= data.count else {
      peripheral.respond(to: request, withResult: .invalidOffset)
      return
    }
    request.value = data.subdata(in: request.offset..<data.count)
    peripheral.respond(to: request, withResult: .success)
  }
  func peripheralManager(
    _ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]
  ) {
    guard let r = requests.first else { return }
    guard requests.count == 1, r.offset == 0, r.characteristic.uuid == exchange, let data = r.value,
      let ticket = try? Ticket(local: identity, remote: data), incoming?(ticket) == true
    else {
      peripheral.respond(to: r, withResult: .unlikelyError)
      return
    }
    peripheral.respond(to: r, withResult: .success)
  }
}
