import AppKit
import ApplicationServices
import AudioToolbox
import CoreAudio
import Darwin

/// Mac performance, volume, brightness and quick toggles for the iPad dashboard.
enum MacControls {

    // MARK: Performance

    private static var lastTicks: (busy: UInt64, total: UInt64)?

    /// CPU % since the previous call, memory used % (app + wired + compressed), disk used %.
    static func performance() -> [String: Double] {
        var out: [String: Double] = [:]
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        if withUnsafeMutablePointer(to: &load, { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) } }) == KERN_SUCCESS {
            let t = load.cpu_ticks
            let busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)        // user + system + nice
            let total = busy + UInt64(t.2)                             // + idle
            if let last = lastTicks, total > last.total {
                out["cpu"] = Double(busy - last.busy) / Double(total - last.total) * 100
            }
            lastTicks = (busy, total)
        }
        var vm = vm_statistics64()
        var vmCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        if withUnsafeMutablePointer(to: &vm, { $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &vmCount) } }) == KERN_SUCCESS {
            let page = Double(vm_kernel_page_size)
            let used = (Double(vm.internal_page_count) - Double(vm.purgeable_count) + Double(vm.wire_count) + Double(vm.compressor_page_count)) * page
            out["mem"] = min(100, used / Double(ProcessInfo.processInfo.physicalMemory) * 100)
        }
        if let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
           let total = v.volumeTotalCapacity, let free = v.volumeAvailableCapacityForImportantUsage, total > 0 {
            out["disk"] = (1 - Double(free) / Double(total)) * 100
        }
        return out
    }

    // MARK: Volume + Mac microphone (CoreAudio)

    private static func defaultDevice(input: Bool) -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr ? id : nil
    }

    private static func volumeAddress(input: Bool) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                   mScope: input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func volume(input: Bool = false) -> Double? {
        guard let dev = defaultDevice(input: input) else { return nil }
        var addr = volumeAddress(input: input)
        var v = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &v) == noErr ? Double(v) : nil
    }

    static func setVolume(_ value: Double, input: Bool = false) {
        guard let dev = defaultDevice(input: input) else { return }
        var addr = volumeAddress(input: input)
        var v = Float32(max(0, min(1, value)))
        AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
    }

    // MARK: Output switching

    private static func transport(_ dev: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var t = UInt32(0), size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &t) == noErr ? t : 0
    }

    /// Moves the Mac's sound to the next real output (monitor, speakers, USB, Bluetooth…), skipping virtual devices
    /// such as BlackHole. Returns the new output's name, or nil when there is nothing to switch to.
    static func nextOutput() -> String? {
        let real = [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI,
                    kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeThunderbolt]
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return nil }
        var all = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &all) == noErr else { return nil }
        let outputs = all.filter { dev in
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput,
                                                     mElement: kAudioObjectPropertyElementMain)
            var n = UInt32(0)
            return real.contains(transport(dev)) && AudioObjectGetPropertyDataSize(dev, &streams, 0, nil, &n) == noErr && n > 0
        }
        guard let first = outputs.first else { return nil }
        let current = defaultDevice(input: false).flatMap { outputs.firstIndex(of: $0) }
        var next = current.map { outputs[($0 + 1) % outputs.count] } ?? first
        if let current, outputs[current] == next { return nil }
        var def = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectSetPropertyData(system, &def, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &next) == noErr else { return nil }
        var nameAddr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(next, &nameAddr, 0, nil, &nameSize, &name) == noErr, let name else { return "Output switched" }
        return name.takeRetainedValue() as String
    }

    // MARK: Input switching (the phone's mic, see AutoSwitch)

    private static func text(_ dev: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var s: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &s) == noErr ? s?.takeRetainedValue() as String? : nil
    }

    /// Every device that can record. UIDs stay the same when a device is unplugged and comes back; device ids don't.
    static func inputs() -> [(id: AudioDeviceID, uid: String, name: String, builtIn: Bool)] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return [] }
        var all = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &all) == noErr else { return [] }
        return all.compactMap { dev in
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
                                                     mElement: kAudioObjectPropertyElementMain)
            var n = UInt32(0)
            guard AudioObjectGetPropertyDataSize(dev, &streams, 0, nil, &n) == noErr, n > 0,
                  let uid = text(dev, kAudioDevicePropertyDeviceUID), let name = text(dev, kAudioObjectPropertyName) else { return nil }
            return (dev, uid, name, transport(dev) == kAudioDeviceTransportTypeBuiltIn)
        }
    }

    static var defaultInputUID: String? { defaultDevice(input: true).flatMap { text($0, kAudioDevicePropertyDeviceUID) } }

    static func setDefaultInput(uid: String) -> Bool {
        guard var dev = inputs().first(where: { $0.uid == uid })?.id else { return false }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &dev) == noErr
    }

    private static var micVolumeBeforeMute: Double?
    static var micMuted: Bool { (volume(input: true) ?? 1) < 0.01 }
    static func toggleMicMute() {
        if micMuted { setVolume(micVolumeBeforeMute ?? 0.75, input: true); micVolumeBeforeMute = nil }
        else { micVolumeBeforeMute = volume(input: true); setVolume(0, input: true) }
    }

    // MARK: Brightness
    // Built-in screen: private DisplayServices. External monitor: DDC/CI over Apple Silicon's
    // IOAVService (the approach used by tools like m1ddc / MonitorControl), VCP code 0x10.

    private typealias DSGet = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias DSSet = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias AVCreate = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias AVWrite = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private static let ds = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
    private static let brightnessFile = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".phonedeck/brightness")

    private static var builtInDisplay: CGDirectDisplayID? {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.first { CGDisplayIsBuiltin($0) != 0 }
    }

    /// 0–1, or nil when it can't be read (external monitors can't be read reliably; we remember the last value set).
    static func brightness() -> Double? {
        if let id = builtInDisplay, let ds, let sym = dlsym(ds, "DisplayServicesGetBrightness") {
            var b: Float = 0
            if unsafeBitCast(sym, to: DSGet.self)(id, &b) == 0 { return Double(b) }
        }
        if let s = try? String(contentsOf: brightnessFile, encoding: .utf8), let v = Double(s) { return v }
        return externalAVService() != nil ? 0.5 : nil
    }

    static func setBrightness(_ value: Double) {
        let v = max(0, min(1, value))
        if let id = builtInDisplay, let ds, let sym = dlsym(ds, "DisplayServicesSetBrightness") {
            _ = unsafeBitCast(sym, to: DSSet.self)(id, Float(v))
        }
        if ddcWrite(vcp: 0x10, value: UInt16(v * 100)) {
            try? String(v).write(to: brightnessFile, atomically: true, encoding: .utf8)
        }
    }

    // Sleep mode: the backlight at its minimum, and back. The old value is kept on disk until it is restored, so it also
    // comes back after a crash. If it isn't known, the brightness is left alone.
    private static let dimKey = "monitorBrightnessBeforeSleep"
    static func dimMonitor() {
        let saved = (try? String(contentsOf: brightnessFile, encoding: .utf8)).flatMap { Double($0) }.map { Int($0 * 100) }
        guard UserDefaults.standard.object(forKey: dimKey) == nil, let now = ddcRead(vcp: 0x10).map({ Int($0) }) ?? saved else { return }
        UserDefaults.standard.set(now, forKey: dimKey)
        ddcWrite(vcp: 0x10, value: 0, repeats: 2)
    }
    static func undimMonitor() {
        guard let before = UserDefaults.standard.object(forKey: dimKey) as? Int else { return }
        if ddcWrite(vcp: 0x10, value: UInt16(max(0, min(100, before))), repeats: 2) { UserDefaults.standard.removeObject(forKey: dimKey) }
    }

    /// Sends one DDC/CI "set VCP feature" command to the external monitor. False when there is no monitor or the write fails.
    @discardableResult
    private static func ddcWrite(vcp: UInt8, value: UInt16, repeats: Int = 1) -> Bool {
        guard let service = externalAVService(), let iokit, let sym = dlsym(iokit, "IOAVServiceWriteI2C") else { return false }
        let write = unsafeBitCast(sym, to: AVWrite.self)
        var data: [UInt8] = [0x84, 0x03, vcp, UInt8(value >> 8), UInt8(value & 0xFF), 0]
        data[5] = 0x6E ^ 0x51 ^ data[0] ^ data[1] ^ data[2] ^ data[3] ^ data[4]   // DDC checksum
        var ok = false
        for i in 0..<repeats {
            if i > 0 { usleep(50_000) }
            if data.withUnsafeMutableBytes({ write(service, 0x37, 0x51, $0.baseAddress!, 6) }) == KERN_SUCCESS { ok = true }
        }
        if !ok { cachedService = nil }   // the monitor may have been replugged; look it up again next time
        return ok
    }

    // MARK: Monitor input
    // DDC/CI VCP code 0x60. The MSI MD271UL ignores the standard codes its capabilities string lists
    // (60(11 12 0F 10)) and uses its own numbering instead, found with tools/map-inputs.sh: 5 = HDMI 1,
    // 6 = HDMI 2. It reports 8 while showing USB-C. Once it shows another input it stops answering the Mac
    // altogether, so switching back to USB-C from here can't work; with the monitor's Auto Scan on, it returns
    // to the Mac by itself when the other device turns off. The DisplayPort code is not known (nothing is
    // plugged in there); tools/map-inputs.sh found 7, 9, 10 and 11 also do something.

    static let monitorInputs: [String: UInt16] = ["hdmi1": 5, "hdmi2": 6, "dp": 0x0F, "usbc": 8]

    /// Switches the external monitor to `name` (a key of `monitorInputs`). False when the name is unknown or no monitor took the command.
    /// Every request is logged to ~/.phonedeck/input.log with the monitor's reported input before and after,
    /// which shows whether a tap arrived, whether the monitor took it, and whether it switched back by itself.
    static func setMonitorInput(_ name: String) -> Bool {
        guard let code = monitorInputs[name] else { inputLog("\(name): unknown input"); return false }
        let before = ddcRead(vcp: 0x60)
        let ok = ddcWrite(vcp: 0x60, value: code, repeats: 2)
        inputLog(String(format: "%@ (%d): write %@, monitor input before %@", name, code, ok ? "ok" : "FAILED", hex(before)))
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { inputLog("  after 1 s: \(hex(ddcRead(vcp: 0x60)))") }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { inputLog("  after 5 s: \(hex(ddcRead(vcp: 0x60)))") }
        return ok
    }

    private static func hex(_ v: UInt16?) -> String { v.map { String(format: "0x%02X", $0) } ?? "unreadable" }

    private static let inputLogFile = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".phonedeck/input.log")
    private static let inputLogLock = NSLock()
    private static func inputLog(_ line: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime])
        inputLogLock.lock(); defer { inputLogLock.unlock() }
        let data = Data("\(stamp) \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: inputLogFile) { h.seekToEndOfFile(); h.write(data); try? h.close() }
        else { try? data.write(to: inputLogFile) }
    }

    private typealias AVRead = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    /// Reads a VCP value from the external monitor (current value), or nil if it gives no valid answer.
    static func ddcRead(vcp: UInt8) -> UInt16? {
        guard let service = externalAVService(), let iokit,
              let wsym = dlsym(iokit, "IOAVServiceWriteI2C"), let rsym = dlsym(iokit, "IOAVServiceReadI2C") else { return nil }
        let write = unsafeBitCast(wsym, to: AVWrite.self), read = unsafeBitCast(rsym, to: AVRead.self)
        for _ in 0..<5 {
            var q: [UInt8] = [0x82, 0x01, vcp, 0]
            q[3] = 0x6E ^ 0x51 ^ q[0] ^ q[1] ^ q[2]
            guard q.withUnsafeMutableBytes({ write(service, 0x37, 0x51, $0.baseAddress!, 4) }) == KERN_SUCCESS else { usleep(100_000); continue }
            usleep(60_000)
            var b = [UInt8](repeating: 0, count: 12)
            guard b.withUnsafeMutableBytes({ read(service, 0x37, 0x51, $0.baseAddress!, 12) }) == KERN_SUCCESS else { usleep(100_000); continue }
            // Reply: 6E 88 02 <result> <vcp> <type> <maxH> <maxL> <curH> <curL> <checksum>
            if b[2] == 0x02, b[3] == 0, b[4] == vcp { return UInt16(b[8]) << 8 | UInt16(b[9]) }
            usleep(100_000)
        }
        return nil
    }

    private static var cachedService: CFTypeRef?
    private static func externalAVService() -> CFTypeRef? {
        if let cachedService { return cachedService }
        guard let iokit, let sym = dlsym(iokit, "IOAVServiceCreateWithService") else { return nil }
        let create = unsafeBitCast(sym, to: AVCreate.self)
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }
        while case let s = IOIteratorNext(iter), s != 0 {
            defer { IOObjectRelease(s) }
            let loc = IORegistryEntryCreateCFProperty(s, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            if loc == "External", let svc = create(kCFAllocatorDefault, s)?.takeRetainedValue() {
                cachedService = svc
                return svc
            }
        }
        return nil
    }

    // MARK: Toggles

    static var darkMode: Bool {
        UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleInterfaceStyle"] as? String == "Dark"
    }
    static func toggleDarkMode() {
        _ = Music.osascript("tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode")
    }

    private static var caffeinate: Process?
    static var keepAwake: Bool { caffeinate?.isRunning == true }
    static func toggleKeepAwake() {
        if let p = caffeinate, p.isRunning { p.terminate(); caffeinate = nil; return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = ["-d", "-i"]
        try? p.run()
        caffeinate = p
    }

    /// Window tiling (macOS 15+): clicks the frontmost app's Window menu → "Fill", or
    /// Window → Move & Resize → "Left & Right" (arranges the two frontmost windows side by side).
    /// UI scripting needs Accessibility permission for PhoneDeck. Returns nil on success, else a reason.
    static func tile(_ kind: String) -> String? {
        guard AXIsProcessTrusted() else { return "accessibility" }
        let item: String
        switch kind {
        case "fill":
            item = "click menu item \"Fill\" of menu 1 of menu bar item \"Window\" of menu bar 1"
        case "leftright":
            item = "click menu item \"Left & Right\" of menu 1 of menu item \"Move & Resize\" of menu 1 of menu bar item \"Window\" of menu bar 1"
        default:
            return "unknown"
        }
        let script = """
        tell application "System Events"
          set p to first application process whose frontmost is true
          tell p to \(item)
        end tell
        """
        return Music.osascript(script) == nil ? "menu" : nil
    }

    /// macOS has no public API to switch Focus; run the user's shortcut instead.
    static let focusShortcut = "PhoneDeck Focus"
    static func runFocusShortcut() -> Bool {
        Stats.run("/usr/bin/shortcuts", ["run", focusShortcut], timeout: 10) != nil
    }

    static func snapshot() -> [String: Any] {
        var s: [String: Any] = ["perf": performance(), "dark": darkMode, "awake": keepAwake, "micMuted": micMuted]
        if let v = volume() { s["volume"] = v }
        if let b = brightness() { s["brightness"] = b }
        return s
    }
}
