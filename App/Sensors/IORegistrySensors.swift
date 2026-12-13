import Foundation
import IOKit

enum IORegistry {
    static func properties(matching className: String) -> [[String: Any]] {
        entries(matching: className).map(\.properties)
    }

    /// With each service's registry ID, which stays the same for as long as it exists.
    static func entries(matching className: String) -> [(id: UInt64, properties: [String: Any])] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [(id: UInt64, properties: [String: Any])] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            var props: Unmanaged<CFMutableDictionary>?
            var id: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS,
               IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = props?.takeRetainedValue() as? [String: Any] {
                result.append((id, dict))
            }
            IOObjectRelease(entry)
        }
        return result
    }
}

private func number(_ any: Any?) -> Double? { (any as? NSNumber)?.doubleValue }

/// AppleSmartBattery: charge state, capacity, health and adapter negotiation.
enum BatteryReader {
    static func read() -> (BatteryInfo, AdapterInfo) {
        guard let p = IORegistry.properties(matching: "AppleSmartBattery").first else { return (BatteryInfo(), AdapterInfo()) }
        let data = p["BatteryData"] as? [String: Any] ?? [:]

        var battery = BatteryInfo()
        battery.present = (p["BatteryInstalled"] as? Bool) ?? true
        battery.percent = number(p["CurrentCapacity"]) ?? 0
        battery.cycleCount = (p["CycleCount"] as? NSNumber)?.intValue
        battery.designMAh = number(data["DesignCapacity"]) ?? number(p["DesignCapacity"])
        battery.fullChargeMAh = number(data["AppleRawMaxCapacity"]) ?? number(p["AppleRawMaxCapacity"]) ?? number(data["FullChargeCapacity"])
        battery.remainingMAh = number(data["AppleRawCurrentCapacity"]) ?? number(p["AppleRawCurrentCapacity"])
        battery.voltage = number(p["Voltage"]).map { $0 / 1000 }
        // Amperage is reported as an unsigned 64-bit value that wraps negative while discharging.
        if let raw = (p["Amperage"] as? NSNumber)?.uint64Value {
            battery.amperage = Double(Int64(bitPattern: raw)) / 1000
        }
        if let t = number(p["Temperature"]), t > 0 { battery.temperatureC = t / 100 }

        var adapter = AdapterInfo()
        adapter.connected = (p["ExternalConnected"] as? Bool) ?? false
        adapter.isCharging = (p["IsCharging"] as? Bool) ?? false
        adapter.isFullyCharged = (p["FullyCharged"] as? Bool) ?? false
        if let d = p["AdapterDetails"] as? [String: Any] {
            adapter.name = d["Name"] as? String
            adapter.ratedWatts = number(d["Watts"])
            adapter.voltage = number(d["AdapterVoltage"]).map { $0 / 1000 }
            adapter.amperage = number(d["Current"]).map { $0 / 1000 }
        }
        return (battery, adapter)
    }
}

/// Aggregated block-storage counters (bytes since boot) and the SMART verdict.
final class StorageReader: @unchecked Sendable {
    private let smartLock = NSLock()
    private var last: [UInt64: (read: Double, write: Double, at: ContinuousClock.Instant)] = [:]
    private var sinceBoot: (read: Double, write: Double)?
    private var smartStatus: String?
    private var model: String?
    private var lastSmartCheck = Date.distantPast
    private var smartInFlight = false

    func read() -> StorageInfo {
        var info = StorageInfo()
        var current: [UInt64: (read: Double, write: Double, at: ContinuousClock.Instant)] = [:]
        var totalRead = 0.0, totalWrite = 0.0
        let instant = ContinuousClock.now
        for drive in IORegistry.entries(matching: "IOBlockStorageDriver") {
            guard let s = drive.properties["Statistics"] as? [String: Any],
                  let read = number(s["Bytes (Read)"]), let write = number(s["Bytes (Write)"]) else { continue }
            totalRead += read
            totalWrite += write
            current[drive.id] = (read, write, instant)
            // Differenced per drive, so one that was missing or just appeared contributes nothing for one poll.
            if let before = last[drive.id], read >= before.read, write >= before.write {
                let dt = max((instant - before.at) / .seconds(1), 0.001)
                info.readBytesPerSec += (read - before.read) / dt
                info.writeBytesPerSec += (write - before.write) / dt
                info.ratesKnown = true
            }
        }
        last = current
        if !current.isEmpty { sinceBoot = (totalRead, totalWrite) }
        info.readSinceBootBytes = sinceBoot?.read
        info.writtenSinceBootBytes = sinceBoot?.write
        let now = Date()

        smartLock.lock()
        let due = now.timeIntervalSince(lastSmartCheck) > 600 && !smartInFlight
        if due { lastSmartCheck = now; smartInFlight = true }
        smartLock.unlock()
        if due {
            // diskutil can stall (e.g. a failing external drive); never let it block the telemetry/heartbeat loop.
            DispatchQueue.global(qos: .utility).async { [self] in
                let r = Self.querySMART()
                smartLock.lock(); smartStatus = r.status; model = r.model; smartInFlight = false; smartLock.unlock()
            }
        }
        smartLock.lock(); info.smartStatus = smartStatus; info.model = model; smartLock.unlock()
        return info
    }

    /// `diskutil` is the supported way to obtain the SMART verdict for the internal drive.
    private static func querySMART() -> (status: String?, model: String?) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        task.arguments = ["info", "-plist", "disk0"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return (nil, nil) }
        // Give up after 10 s so a stalled disk system can't pile up blocked threads and processes.
        let deadline = DispatchWorkItem { task.stopForcefully() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: deadline)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        deadline.cancel()
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return (nil, nil) }
        return (plist["SMARTStatus"] as? String, plist["MediaName"] as? String)
    }
}

enum GPUReader {
    static func read() -> GPUInfo {
        for p in IORegistry.properties(matching: "AGXAccelerator") {
            if let s = p["PerformanceStatistics"] as? [String: Any] {
                return GPUInfo(utilization: number(s["Device Utilization %"]),
                               renderer: number(s["Renderer Utilization %"]),
                               tiler: number(s["Tiler Utilization %"]),
                               memoryInUseBytes: number(s["In use system memory"]))
            }
        }
        return GPUInfo()
    }
}
