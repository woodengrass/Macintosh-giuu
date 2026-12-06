import Foundation
import Network
import Security

struct Problem: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

struct Entry: Codable {
  let name: String
  let size: Int
}
struct Offer: Codable {
  let sender: String
  let files: [Entry]
  let card: Bool
  func validate() throws {
    guard (1...128).contains(files.count), !sender.isEmpty, sender.utf8.count <= 255,
      !card || (files.count == 1 && files[0].name.lowercased().hasSuffix(".vcf")),
      files.allSatisfy({
        !$0.name.isEmpty && !$0.name.hasPrefix(".") && $0.name.utf8.count <= 240 && $0.size >= 0
          && $0.name.rangeOfCharacter(
            from: CharacterSet(charactersIn: "/:").union(.controlCharacters)) == nil
      })
    else { throw Problem("不支援的檔名、名片或檔案數量（每次最多 128 個）") }
  }
}

private let serviceType = "_giuu-xfer._tcp"
private func parameters(_ ticket: Ticket) -> NWParameters {
  let tls = NWProtocolTLS.Options()
  let opts = tls.securityProtocolOptions
  let key = ticket.key.withUnsafeBytes { DispatchData(bytes: $0) }
  let id = Data("giuu".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
  sec_protocol_options_add_pre_shared_key(opts, key as __DispatchData, id as __DispatchData)
  sec_protocol_options_set_min_tls_protocol_version(opts, .TLSv12)
  sec_protocol_options_set_max_tls_protocol_version(opts, .TLSv12)
  sec_protocol_options_append_tls_ciphersuite(
    opts, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
  let params = NWParameters(tls: tls)
  params.includePeerToPeer = true
  return params
}

// Network callbacks and the idle timer share the main queue. Expiry cancels pending I/O.
@MainActor final class Pipe {
  let connection: NWConnection
  private var timer: DispatchWorkItem?
  init(_ connection: NWConnection) { self.connection = connection }
  func close() {
    timer?.cancel()
    connection.cancel()
  }
  func deadline(_ seconds: Double) {
    timer?.cancel()
    let item = DispatchWorkItem { [weak self] in self?.connection.cancel() }
    timer = item
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
  }
  func ready() async throws {
    deadline(20)
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      connection.stateUpdateHandler = { [weak self] state in
        switch state {
        case .ready:
          self?.connection.stateUpdateHandler = nil
          guard
            let tls = self?.connection.metadata(definition: NWProtocolTLS.definition)
              as? NWProtocolTLS.Metadata,
            sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata)
              .rawValue == TLS_PSK_WITH_AES_128_GCM_SHA256
          else {
            c.resume(throwing: Problem("未通過藍牙金鑰驗證"))
            return
          }
          c.resume()
        case .failed(let e):
          self?.connection.stateUpdateHandler = nil
          c.resume(throwing: e)
        case .cancelled:
          self?.connection.stateUpdateHandler = nil
          c.resume(throwing: Problem("連線逾時"))
        default: break
        }
      }
      connection.start(queue: .main)
    }
  }
  func send(_ data: Data) async throws {
    deadline(30)
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      connection.send(
        content: data,
        completion: .contentProcessed { e in
          if let e { c.resume(throwing: e) } else { c.resume() }
        })
    }
  }
  func read(_ count: Int, timeout: Double = 30) async throws -> Data {
    deadline(timeout)
    return try await withCheckedThrowingContinuation { c in
      connection.receive(minimumIncompleteLength: count, maximumLength: count) {
        data, _, _, error in
        if let data, data.count == count {
          c.resume(returning: data)
        } else {
          c.resume(throwing: error as Error? ?? Problem("連線中斷或逾時"))
        }
      }
    }
  }
}

@MainActor final class Transfer {
  private var listener: NWListener?
  private var receiving = false
  var status: (String) -> Void = { _ in }
  var consent: (Offer) async -> UInt8 = { _ in 0 }  // 1 accept, 0 decline, 2 timeout
  var cardReceived: (URL) -> Void = { _ in }
  var destination = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]

  func listen(_ ticket: Ticket) -> Bool {
    guard listener == nil, !receiving else { return false }
    do {
      let l = try NWListener(using: parameters(ticket))
      listener = l
      l.service = .init(name: ticket.name, type: serviceType)
      l.newConnectionHandler = { [weak self, weak l] connection in
        Task { @MainActor in
          guard let self, let l, self.listener === l else {
            connection.cancel()
            return
          }
          self.receiving = true
          self.listener = nil
          l.cancel()
          await self.receive(connection)
          self.receiving = false
        }
      }
      l.stateUpdateHandler = { [weak self, weak l] state in
        Task { @MainActor in
          if case .failed(let error) = state, let self, self.listener === l {
            self.status("接收服務失敗：\(error.localizedDescription)")
            l?.cancel()
            self.listener = nil
          }
        }
      }
      l.start(queue: .main)
      DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self, weak l] in
        if let l, self?.listener === l {
          self?.listener = nil
          l.cancel()
        }
      }
      return true
    } catch {
      status("無法開啟接收服務：\(error.localizedDescription)")
      return false
    }
  }
  func send(_ urls: [URL], card: Bool, to ticket: Ticket) async throws {
    let files = try urls.map { url -> Entry in
      let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
      guard info.isRegularFile == true, let size = info.fileSize else { throw Problem("請選擇一般檔案") }
      return Entry(name: url.lastPathComponent, size: size)
    }
    let offer = Offer(sender: Host.current().localizedName ?? "Mac", files: files, card: card)
    try offer.validate()
    let metadata = try JSONEncoder().encode(offer)
    guard metadata.count <= 65536 else { throw Problem("清單過長") }
    let endpoint = NWEndpoint.service(
      name: ticket.name, type: serviceType, domain: "local.", interface: nil)
    let pipe = Pipe(NWConnection(to: endpoint, using: parameters(ticket)))
    defer { pipe.close() }
    try await pipe.ready()
    var length = UInt32(metadata.count).bigEndian
    try await pipe.send(withUnsafeBytes(of: &length) { Data($0) } + metadata)
    status("等待對方接受…")
    let answer = try await pipe.read(1, timeout: 55)
    guard answer.first == 1 else { throw Problem(answer.first == 2 ? "對方未回應，已逾時" : "對方已婉拒") }
    status("傳送中…")
    for (url, entry) in zip(urls, files) {
      let f = try FileHandle(forReadingFrom: url)
      defer { try? f.close() }
      var left = entry.size
      while left > 0 {
        guard let chunk = try f.read(upToCount: min(left, 65536)), !chunk.isEmpty else {
          throw Problem("檔案大小已變更")
        }
        try await pipe.send(chunk)
        left -= chunk.count
      }
    }
    guard try await pipe.read(1).first == 1 else { throw Problem("對方儲存失敗") }
  }
  private func receive(_ connection: NWConnection) async {
    let pipe = Pipe(connection)
    defer { pipe.close() }
    do {
      try await pipe.ready()
      let length = try await pipe.read(4).withUnsafeBytes {
        Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)))
      }
      guard (1...65536).contains(length) else { throw Problem("清單長度異常") }
      let offer = try JSONDecoder().decode(Offer.self, from: try await pipe.read(length))
      try offer.validate()
      pipe.deadline(55)
      let reply = await consent(offer)
      try await pipe.send(Data([reply]))
      guard reply == 1 else {
        status(reply == 2 ? "邀請已逾時" : "已婉拒")
        return
      }
      let fm = FileManager.default
      let stage = destination.appendingPathComponent(".giuu-" + UUID().uuidString)
      try fm.createDirectory(
        at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer { try? fm.removeItem(at: stage) }
      for (i, file) in offer.files.enumerated() {
        let path = stage.appendingPathComponent(String(i))
        try Data().write(to: path)
        let f = try FileHandle(forWritingTo: path)
        defer { try? f.close() }
        var left = file.size
        while left > 0 {
          let bytes = try await pipe.read(min(left, 65536))
          try f.write(contentsOf: bytes)
          left -= bytes.count
        }
        try f.synchronize()
      }
      var saved: [URL] = []
      do {
        for (i, file) in offer.files.enumerated() {
          var name = file.name
          while true {
            let url = destination.appendingPathComponent(name)
            do {
              try fm.linkItem(at: stage.appendingPathComponent(String(i)), to: url)
              saved.append(url)
              break
            } catch CocoaError.fileWriteFileExists {
              name = UUID().uuidString.prefix(8) + "-" + file.name
            }
          }
        }
      } catch {
        for url in saved { try? fm.removeItem(at: url) }
        throw error
      }
      try await pipe.send(Data([1]))
      status("已收到 \(saved.count) 個檔案，存於「下載項目」")
      if offer.card, let url = saved.first { cardReceived(url) }
    } catch { status("接收失敗：\(error.localizedDescription)") }
  }
}
