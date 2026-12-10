import Foundation
import Network

final class SessionRunLoop {
    private var interrupted = false
    private var signals: [DispatchSourceSignal] = []

    init() {
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in self?.interrupted = true }
            source.resume()
            signals.append(source)
        }
    }

    deinit { for source in signals { source.cancel() } }

    func check() throws {
        if interrupted { throw ProbeError("測試已中止。") }
    }

    func tick() throws {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        try check()
    }
}

private let serviceType = "_stereo-probe._tcp"

private func parameters() -> NWParameters {
    let parameters = NWParameters.tcp
    parameters.includePeerToPeer = true
    return parameters
}

private let networkHint = "若出現區域網路權限詢問，請按「允許」。若曾拒絕，請在「系統設定 → 隱私權與安全性 → 區域網路」允許啟動探針的終端機。"

func findSessionPeer(_ role: SessionRole, loop: SessionRunLoop) throws -> NWConnection {
    print(networkHint)
    var failure: NWError?
    if role == .pro {
        let listener = try NWListener(using: parameters())
        listener.service = .init(type: serviceType)
        var peer: NWConnection?
        listener.newConnectionHandler = { connection in
            if peer == nil { peer = connection } else { connection.cancel() }
        }
        listener.stateUpdateHandler = { if case .failed(let error) = $0 { failure = error } }
        listener.start(queue: .main)
        defer { listener.cancel() }
        while peer == nil {
            if let failure { throw failure }
            try loop.tick()
        }
        return peer!
    }

    let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: parameters())
    var endpoint: NWEndpoint?
    browser.browseResultsChangedHandler = { results, _ in endpoint = results.first?.endpoint }
    browser.stateUpdateHandler = { if case .failed(let error) = $0 { failure = error } }
    browser.start(queue: .main)
    defer { browser.cancel() }
    while endpoint == nil {
        if let failure { throw failure }
        try loop.tick()
    }
    return NWConnection(to: endpoint!, using: parameters())
}

// A bounded length-prefixed JSON stream; Network callbacks and the session run on the main queue.
final class SessionLink {
    private let connection: NWConnection
    private let loop: SessionRunLoop
    private var ready = false
    private var failure: Error?
    private var inbox: [SessionMessage] = []
    private let maxMessageSize = 256 * 1024

    init(_ connection: NWConnection, loop: SessionRunLoop) {
        self.connection = connection
        self.loop = loop
    }

    func connect() throws {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.ready = true
            case .failed(let error): self?.failure = error
            default: break
            }
        }
        connection.start(queue: .main)
        try wait(seconds: 30) { ready }
        receiveHeader()
    }

    func close() { connection.cancel() }

    func check() throws {
        try loop.check()
        if case .failure(let message)? = inbox.first {
            inbox.removeFirst()
            throw ProbeError("另一台 Mac：\(message)")
        }
        if let failure { throw failure }
    }

    func tick() throws {
        try check()
        try loop.tick()
    }

    func wait(seconds: Double? = nil, until done: () -> Bool) throws {
        let deadline = seconds.map { ProcessInfo.processInfo.systemUptime + $0 } ?? .infinity
        while !done() {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw ProbeError("等待另一台 Mac 或音訊完成已逾時。")
            }
            try tick()
        }
    }

    func next(seconds: Double? = nil) throws -> SessionMessage {
        try wait(seconds: seconds) { !inbox.isEmpty }
        let message = inbox.removeFirst()
        if case .failure(let text) = message { throw ProbeError("另一台 Mac：\(text)") }
        return message
    }

    func send(_ message: SessionMessage) throws {
        let data = try JSONEncoder().encode(message)
        guard data.count <= maxMessageSize else { throw ProbeError("量測紀錄超過單次傳輸上限。") }
        let size = UInt32(data.count).bigEndian
        let frame = withUnsafeBytes(of: size) { Data($0) } + data
        var completion: Result<Void, NWError>?
        connection.send(content: frame, completion: .contentProcessed { error in
            completion = error.map(Result.failure) ?? .success(())
        })
        try wait(seconds: 10) { completion != nil }
        try completion?.get()
    }

    private func receiveHeader() {
        receive(4) { [weak self] data in
            guard let self else { return }
            let count = data.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard (1...maxMessageSize).contains(count), inbox.count < 8 else {
                failure = ProbeError("收到不合規格的測試訊息。")
                return
            }
            receive(count) { [weak self] data in
                guard let self else { return }
                do {
                    inbox.append(try JSONDecoder().decode(SessionMessage.self, from: data))
                    receiveHeader()
                } catch {
                    failure = ProbeError("兩台 Mac 的探針版本可能不同，請使用同一版本。")
                }
            }
        }
    }

    private func receive(_ count: Int, then: @escaping (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, error in
            if let data, data.count == count {
                then(data)
            } else {
                self?.failure = error as Error? ?? ProbeError("另一台 Mac 已中斷連線。")
            }
        }
    }
}
