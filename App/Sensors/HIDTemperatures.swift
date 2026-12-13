import Foundation
import IOKit

// The HID event system exposes the PMU die sensors on Apple Silicon. These symbols live in IOKit but are not in
// the public headers, so they are looked up at run time: if one goes missing, these readings disappear instead of
// the app failing to launch.
private typealias HIDRef = CFTypeRef

private struct HIDSymbols {
    let create: @convention(c) (CFAllocator?) -> Unmanaged<HIDRef>?
    let setMatching: @convention(c) (HIDRef, CFDictionary) -> Int32
    let copyServices: @convention(c) (HIDRef) -> Unmanaged<CFArray>?
    let copyProperty: @convention(c) (HIDRef, CFString) -> Unmanaged<CFTypeRef>?
    let copyEvent: @convention(c) (HIDRef, Int64, CFTypeRef?, UInt32) -> Unmanaged<HIDRef>?
    let floatValue: @convention(c) (HIDRef, Int32) -> Double

    init?() {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else { return nil }
        func sym<T>(_ name: String, as _: T.Type) -> T? {
            guard let p = dlsym(handle, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        guard let create = sym("IOHIDEventSystemClientCreate", as: (@convention(c) (CFAllocator?) -> Unmanaged<HIDRef>?).self),
              let setMatching = sym("IOHIDEventSystemClientSetMatching", as: (@convention(c) (HIDRef, CFDictionary) -> Int32).self),
              let copyServices = sym("IOHIDEventSystemClientCopyServices", as: (@convention(c) (HIDRef) -> Unmanaged<CFArray>?).self),
              let copyProperty = sym("IOHIDServiceClientCopyProperty", as: (@convention(c) (HIDRef, CFString) -> Unmanaged<CFTypeRef>?).self),
              let copyEvent = sym("IOHIDServiceClientCopyEvent", as: (@convention(c) (HIDRef, Int64, CFTypeRef?, UInt32) -> Unmanaged<HIDRef>?).self),
              let floatValue = sym("IOHIDEventGetFloatValue", as: (@convention(c) (HIDRef, Int32) -> Double).self)
        else { return nil }
        self.create = create
        self.setMatching = setMatching
        self.copyServices = copyServices
        self.copyProperty = copyProperty
        self.copyEvent = copyEvent
        self.floatValue = floatValue
    }
}

/// Reads the `PMU tdie*` / `PMU tdev*` / gas-gauge temperature services.
final class HIDTemperatures {
    private let hid: HIDSymbols
    private let client: HIDRef
    private var services: [(name: String, ref: HIDRef)] = []

    private static let temperatureEventType: Int64 = 15
    private static let temperatureField: Int32 = 15 << 16

    init?() {
        guard let symbols = HIDSymbols(), let c = symbols.create(kCFAllocatorDefault)?.takeRetainedValue() else { return nil }
        hid = symbols
        client = c
        let matching: [String: Any] = ["PrimaryUsagePage": 0xFF00, "PrimaryUsage": 5]
        _ = hid.setMatching(client, matching as CFDictionary)
        guard let list = hid.copyServices(client)?.takeRetainedValue() as? [HIDRef] else { return nil }
        for s in list {
            if let name = hid.copyProperty(s, "Product" as CFString)?.takeRetainedValue() as? String {
                // Keep only the services read() uses; polling every matching sensor is wasted IPC.
                if name.hasPrefix("PMU tdie") || name.hasPrefix("PMU tdev") || name == "gas gauge battery" { services.append((name, s)) }
            }
        }
        if services.isEmpty { return nil }
    }

    func read() -> [TempReading] {
        var out: [TempReading] = []
        for (index, (name, ref)) in services.enumerated() {
            guard let event = hid.copyEvent(ref, Self.temperatureEventType, nil, 0)?.takeRetainedValue() else { continue }
            let c = hid.floatValue(event, Self.temperatureField)
            guard c > 5, c < 150 else { continue }
            if name.hasPrefix("PMU tdie") {
                let n = name.replacingOccurrences(of: "PMU tdie", with: "")
                out.append(TempReading(id: "hid.\(name)", label: "CPU Die \(n)", group: .cpu, celsius: c))
            } else if name == "gas gauge battery" {
                out.append(TempReading(id: "hid.gauge.\(index)", label: "Battery Gauge", group: .battery, celsius: c))
            } else if name.hasPrefix("PMU tdev") {
                let n = name.replacingOccurrences(of: "PMU tdev", with: "")
                out.append(TempReading(id: "hid.\(name)", label: "Board \(n)", group: .other, celsius: c))
            }
        }
        return out
    }
}
