import AVFoundation
import AppKit
import Contacts
import SwiftUI
import UniformTypeIdentifiers

func hostSeconds(_ ticks: UInt64) -> TimeInterval { AVAudioTime.seconds(forHostTime: ticks) }
func uptime() -> TimeInterval { hostSeconds(mach_absolute_time()) }

@MainActor final class Model: ObservableObject {
  let accel = Accelerometer(), gyro = Accelerometer(usage: 9), radio = Proximity(),
    net = Transfer(), log = MotionLog()
  var detector = Flick(), started = false, card = false
  var tempCard: URL?
  @Published var urls: [URL] = []
  @Published var busy = false
  @Published var practice = false
  @Published var message = "選擇檔案或名片，再拿起 Mac 輕甩。"
  @Published var result = "尚無動作紀錄"
  @Published var strength = ""
  @Published var motion = "尚未啟動"
  @Published var gyroState = ""
  @Published var value = 0.0
  @Published var threshold = UserDefaults.standard.object(forKey: "threshold") as? Double ?? Flick.defaultThreshold {
    didSet {
      detector.threshold = threshold
      UserDefaults.standard.set(threshold, forKey: "threshold")
    }
  }
  weak var window: NSWindow?
  var showWindow: () -> Void = {}
  func start() {
    detector.threshold = threshold
    radio.incoming = { [weak self] t in self?.net.listen(t) ?? false }
    radio.outgoing = { [weak self] t in Task { await self?.send(t) } }
    radio.failure = { [weak self] text in
      self?.busy = false
      self?.message = text
      self?.showWindow()
    }
    net.status = { [weak self] in self?.message = $0 }
    net.consent = { [weak self] offer in await self?.ask(offer) ?? 0 }
    net.cardReceived = { url in
      if let contacts = NSWorkspace.shared.urlForApplication(
        withBundleIdentifier: "com.apple.AddressBook")
      {
        NSWorkspace.shared.open(
          [url], withApplicationAt: contacts, configuration: NSWorkspace.OpenConfiguration(),
          completionHandler: nil)
      }
    }
    accel.onStatus = { [weak self] in self?.motion = $0 }
    gyro.onStatus = { [weak self] in
      self?.gyroState = $0.replacingOccurrences(of: "加速度計", with: "陀螺儀")
    }
    log.error = { [weak self] in self?.message = "紀錄失敗：" + $0 }
    gyro.onSample = { [weak self] s in self?.log.sample(s, gyro: true) }
    accel.onSample = { [weak self] s in
      guard let self else { return }
      self.log.sample(s, gyro: false)
      self.detector.sample(s, armed: !self.busy && (self.practice || !self.urls.isEmpty))
    }
    detector.onEvent = { [weak self] hit, time, detail in
      guard let self else { return }
      self.result = (hit ? "偵測到輕甩" : "接近門檻") + "｜" + detail
      self.log.event(time, self.result)
      if hit && !self.practice && !self.urls.isEmpty && !self.busy {
        self.busy = true
        self.message = "尋找最近的 Mac…"
        self.radio.select()
      }
    }
    radio.start()
    Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.radio.poll()
        self?.strength = self?.radio.summary ?? ""
      }
    }
    Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.value = self?.detector.level ?? 0 }
    }
  }
  func sensors(retry: Bool = false) {
    guard !started || retry else { return }
    started = true
    accel.start(requestPermission: retry)
    gyro.start()
  }
  func setPractice(_ enabled: Bool) {
    practice = enabled
    log.practice = enabled
    log.label = "未標記"
    log.event(uptime(), enabled ? "開始練習" : "結束練習")
    if enabled { sensors() }
  }
  func clear() {
    urls = []
    card = false
    if let tempCard {
      try? FileManager.default.removeItem(at: tempCard)
      self.tempCard = nil
    }
  }
  func arm(_ files: [URL]) {
    guard !busy, !files.isEmpty else { return }
    guard
      files.allSatisfy({
        (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
      })
    else {
      message = "請拖入一般檔案"
      return
    }
    clear()
    urls = files
    message = "已備妥"
    sensors()
  }
  func pick() {
    let p = NSOpenPanel()
    p.allowsMultipleSelection = true
    p.canChooseDirectories = false
    p.prompt = "備妥"
    if p.runModal() == .OK { arm(p.urls) }
  }
  func myCard() async {
    let store = CNContactStore()
    do {
      guard try await store.requestAccess(for: .contacts) else { throw Problem("請在隱私權設定中允許取用聯絡人") }
      let me = try store.unifiedMeContactWithKeys(toFetch: [
        CNContactVCardSerialization.descriptorForRequiredKeys()
      ])
      try armCard(me)
    } catch { message = "無法備妥名片。請確認已在「聯絡人」指定我的名片並允許存取：\(error.localizedDescription)" }
  }
  func armCard(_ contact: CNContact) throws {
    let bytes = try CNContactVCardSerialization.data(with: [contact])
    guard !busy else { return }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let url = dir.appendingPathComponent("我的名片.vcf")
    do {
      try bytes.write(to: url)
      arm([url])
      card = true
      tempCard = dir
    } catch {
      try? FileManager.default.removeItem(at: dir)
      throw error
    }
  }
  func send(_ t: Ticket) async {
    defer { busy = false }
    do {
      try await net.send(urls, card: card, to: t)
      clear()
      message = "對方已收到"
    } catch { message = "未完成：" + error.localizedDescription }
    showWindow()
  }
  func ask(_ offer: Offer) async -> UInt8 {
    showWindow()
    guard let w = window else { return 0 }
    let alert = NSAlert()
    alert.messageText = "\(offer.sender) 想傳送\(offer.card ? "名片" : "檔案")（\(offer.files.count)）"
    alert.informativeText = "接受後儲存至「下載項目」。40 秒內未回應會自動婉拒。"
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 100))
    scroll.hasVerticalScroller = true
    let text = NSTextView(frame: scroll.bounds)
    text.isEditable = false
    text.isVerticallyResizable = true
    text.string = offer.files.map { "\($0.name)（\($0.size) 位元組）" }.joined(separator: "\n")
    scroll.documentView = text
    alert.accessoryView = scroll
    alert.addButton(withTitle: "婉拒")
    alert.addButton(withTitle: "接受")
    return await withCheckedContinuation { c in
      let expiry = DispatchWorkItem {
        if let parent = alert.window.sheetParent {
          parent.endSheet(alert.window, returnCode: .abort)
        }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 40, execute: expiry)
      alert.beginSheetModal(for: w) { r in
        expiry.cancel()
        c.resume(returning: r == .alertSecondButtonReturn ? 1 : r == .abort ? 2 : 0)
      }
    }
  }
  func export() {
    let p = NSSavePanel()
    p.nameFieldStringValue = "giuu-動作紀錄.csv"
    p.allowedContentTypes = [.commaSeparatedText]
    if p.runModal() == .OK, let url = p.url {
      do {
        try log.export(to: url)
        message = "已匯出動作紀錄"
      } catch { message = error.localizedDescription }
    }
  }
}

struct Panel: View {
  @ObservedObject var m: Model
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("giuu · 輕甩傳送").font(.title2.bold())
      Text(m.strength).foregroundStyle(.secondary)
      Text(
        m.urls.isEmpty
          ? "尚未備妥｜拖入檔案到此處或選單列 giuu"
          : "已備妥（\(m.urls.count)）：" + m.urls.map(\.lastPathComponent).joined(separator: "、")
      ).lineLimit(3).help(m.urls.map(\.path).joined(separator: "\n"))
      HStack {
        Button("選擇檔案…", action: m.pick)
        Button("我的名片") { Task { await m.myCard() } }
        Button("清除") {
          m.clear()
          m.message = "已清除"
        }.disabled(m.urls.isEmpty)
      }.disabled(m.busy)
      Text(m.message).foregroundStyle(.primary).textSelection(.enabled)
      Divider()
      Toggle("練習模式（只記錄，不傳送）", isOn: Binding(get: { m.practice }, set: m.setPractice)).disabled(
        m.busy)
      if m.practice {
        HStack {
          Text("標記接下來的動作：")
          ForEach(["這是甩", "這不是甩"], id: \.self) { label in
            Button(label) {
              m.log.label = label
              m.result = label
              m.log.event(uptime(), "切換標記")
            }
          }
        }
      }
      Text(m.motion + (m.gyroState.isEmpty ? "" : "｜" + m.gyroState)).font(.caption)
      Text(String(format: "水平動作 %.3f g　｜　觸發門檻 %.3f g", m.value, m.threshold)).monospacedDigit()
      HStack {
        Text("遲鈍")
        Slider(value: Binding(get: { -m.threshold }, set: { m.threshold = -$0 }),
               in: -0.60 ... -0.08, step: 0.01)
          .accessibilityLabel("靈敏度")
          .accessibilityValue(String(format: "觸發門檻 %.2f g", m.threshold))
        Text("靈敏")
      }
      Text(m.result).font(.callout).textSelection(.enabled)
      HStack {
        Button("檢查權限／重試") { m.sensors(retry: true) }
        Button("匯出動作紀錄…", action: m.export)
        Spacer()
        Button("結束") { NSApp.terminate(nil) }
      }
    }.padding(18).frame(width: 510, alignment: .leading)
  }
}

final class DropView: NSView {
  var drop: (([URL]) -> Void)?, click: (() -> Void)?
  override func mouseDown(with event: NSEvent) { click?() }
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard
      let urls = sender.draggingPasteboard.readObjects(
        forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty
    else { return false }
    drop?(urls)
    return true
  }
}
@main @MainActor final class App: NSObject, NSApplicationDelegate {
  let model = Model()
  var item: NSStatusItem!, window: NSWindow!
  static func main() {
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
  func applicationDidFinishLaunching(_ notification: Notification) {
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let host = FileDropPanel(rootView: Panel(m: model))
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 510, height: 525), styleMask: [.titled, .closable],
      backing: .buffered, defer: false)
    window.title = "giuu · 輕甩傳送"
    window.contentView = host
    window.isReleasedWhenClosed = false
    window.center()
    let drop: ([URL]) -> Void = { [weak self] urls in
      self?.show()
      self?.model.arm(urls)
    }
    if let b = item.button {
      b.title = "giuu"
      b.target = self
      b.action = #selector(show)
      let d = DropView(frame: b.bounds)
      d.autoresizingMask = [.width, .height]
      d.registerForDraggedTypes([.fileURL])
      d.drop = drop
      d.click = { [weak self] in self?.show() }
      b.addSubview(d)
    }
    host.registerForDraggedTypes([.fileURL])
    host.drop = drop
    model.window = window
    model.showWindow = { [weak self] in self?.show() }
    model.start()
    show()
  }
  func application(_ sender: NSApplication, open urls: [URL]) {
    model.arm(urls)
    if window != nil { show() }
  }
  @objc func show() {
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }
  func applicationWillTerminate(_ notification: Notification) {
    model.clear()
    model.log.close()
  }
}
final class FileDropPanel: NSHostingView<Panel> {
  var drop: (([URL]) -> Void)?
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard
      let urls = sender.draggingPasteboard.readObjects(
        forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
    else { return false }
    drop?(urls)
    return true
  }
}
