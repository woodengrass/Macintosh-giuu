import Foundation
import IOKit
import IOKit.hid
import os

final class Accelerometer {
    struct Sample {
        let time: TimeInterval
        let x: Double
        let y: Double
        let z: Double
        let magnitude: Double
        let spike: Double
    }

    private let log = Logger(subsystem: "local.macintosh-giuu.bumplab", category: "IMU")
    private let reportLength = 22
    private lazy var buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: reportLength)
    private var device: IOHIDDevice?
    private var opened = false
    private var probe = 0
    private var lastReport: TimeInterval?
    private var lastBump = -Double.infinity
    private var baseline: SIMD3<Double>?
    private var streamStarted = 0.0
    private var badLength: Int?
    private var permission = kIOHIDAccessTypeUnknown

    var threshold = 0.14
    var onStatus: ((String) -> Void)?
    var onSample: ((Sample) -> Void)?
    var onBump: ((Sample) -> Void)?

    private let usage: Int
    init(usage: Int = 3) { self.usage = usage; _ = buffer }

    deinit {
        close()
        buffer.deallocate()
    }

    func start(requestPermission: Bool = false) {
        close()
        probe += 1
        let generation = probe
        baseline = nil
        lastReport = nil
        lastBump = -.infinity
        badLength = nil

        permission = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        guard let service = accelerometerService("AppleSPUHIDDevice") else {
            status("找不到內建加速度計（AppleSPUHIDDevice 0xFF00/\(usage)）")
            return
        }
        defer { IOObjectRelease(service) }
        if requestPermission, permission != kIOHIDAccessTypeGranted {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            permission = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        }
        guard let hid = IOHIDDeviceCreate(kCFAllocatorDefault, service) else {
            status("找到加速度計，但無法建立 HID 連線。\(accessHint())")
            return
        }
        let result = IOHIDDeviceOpen(hid, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            status("加速度計無法開啟（\(hex(result))）。\(accessHint())")
            return
        }
        device = hid
        opened = true
        IOHIDDeviceRegisterInputReportWithTimeStampCallback(hid, buffer, reportLength, {
            context, result, _, _, _, bytes, length, ticks in
            guard let context, result == kIOReturnSuccess else { return }
            Unmanaged<Accelerometer>.fromOpaque(context).takeUnretainedValue()
                .receive(bytes, length: length, ticks: ticks)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(hid, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        status("找到加速度計，等待 HID 回報")

        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.probe == generation, self.lastReport == nil else { return }
            let wakeResult = self.wakeSensor()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.probe == generation, self.lastReport == nil else { return }
                if let length = self.badLength {
                    self.status("加速度計回報格式不符（\(length) 位元組，預期 22）。")
                } else {
                    self.status("HID 已開啟，但無加速度回報。\(wakeResult)\(self.accessHint())")
                }
            }
        }
    }

    private func close() {
        if let device, opened {
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        opened = false
        device = nil
    }

    private func accessHint() -> String {
        if permission != kIOHIDAccessTypeGranted {
            return "請在「系統設定 → 隱私權與安全性 → 輸入監控」允許本 App，再重新開啟。"
        }
        return "已允許輸入監控；此 macOS／機型可能額外限制 SPU 驅動程式存取。"
    }

    private func status(_ message: String) {
        log.notice("\(message, privacy: .public)")
        onStatus?(message)
    }

    private func accelerometerService(_ name: String) -> io_service_t? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name), &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            func property(_ key: String) -> Int? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? Int
            }
            if property("PrimaryUsagePage") == 0xFF00, property("PrimaryUsage") == usage { return service }
            IOObjectRelease(service)
        }
        return nil
    }

    private func wakeSensor() -> String {
        guard let driver = accelerometerService("AppleSPUHIDDriver") else { return "找不到 SPU 驅動程式。" }
        defer { IOObjectRelease(driver) }
        let power = IORegistryEntrySetCFProperty(driver, "SensorPropertyPowerState" as CFString, 1 as CFNumber)
        let reporting = IORegistryEntrySetCFProperty(driver, "SensorPropertyReportingState" as CFString, 1 as CFNumber)
        // The SPU may accept power and reporting without sending samples. See Sources/spu-report-interval.adr.md
        let interval = IORegistryEntrySetCFProperty(driver, "ReportInterval" as CFString, 1_000 as CFNumber)
        log.notice("SPU wake: power=\(self.hex(power), privacy: .public) reporting=\(self.hex(reporting), privacy: .public) interval=\(self.hex(interval), privacy: .public)")
        guard power == KERN_SUCCESS, reporting == KERN_SUCCESS, interval == KERN_SUCCESS else {
            return "SPU 無法啟用回報（供電 \(hex(power))、回報 \(hex(reporting))、間隔 \(hex(interval))）。"
        }
        return "已向 SPU 要求啟用回報。"
    }

    private func hex(_ result: kern_return_t) -> String {
        String(format: "0x%08X", UInt32(bitPattern: result))
    }

    private func receive(_ bytes: UnsafePointer<UInt8>?, length: Int, ticks: UInt64) {
        guard length == reportLength, let bytes else {
            badLength = length
            return
        }
        // AppleSPU's undocumented 22-byte packet carries three little-endian Q16 axes.
        func axis(_ offset: Int) -> Double {
            let raw = UnsafeRawPointer(bytes).loadUnaligned(fromByteOffset: offset, as: Int32.self)
            return Double(Int32(littleEndian: raw)) / 65_536
        }
        let time = ticks == 0 ? uptime() : hostSeconds(ticks)
        let vector = SIMD3(axis(6), axis(10), axis(14))
        let gravity = baseline ?? vector
        let dt = max(0, time - (lastReport ?? time))
        if lastReport == nil || dt > 2 {
            streamStarted = time
            status(usage == 3 ? "加速度計正在接收資料（g）" : "陀螺儀正在接收資料（°/s）")
            log.notice("first sample: x=\(vector.x) y=\(vector.y) z=\(vector.z)")
        }
        lastReport = time
        baseline = gravity + (vector - gravity) * (1 - exp(-dt / 0.20))
        func norm(_ value: SIMD3<Double>) -> Double {
            sqrt(value.x * value.x + value.y * value.y + value.z * value.z)
        }
        let sample = Sample(time: time, x: vector.x, y: vector.y, z: vector.z,
                            magnitude: norm(vector), spike: norm(vector - gravity))
        onSample?(sample)
        if time - streamStarted > 0.6, time - lastBump > 0.30, sample.spike >= threshold {
            lastBump = time
            onBump?(sample)
        }
    }
}
