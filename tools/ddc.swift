// DDC/CI probe for the external monitor, through the same Apple Silicon route PhoneDeck uses.
// Build:  swiftc -O tools/ddc.swift -o /tmp/ddc
//   ddc read <vcp-hex>             current and maximum value of a VCP code (60 = input, 10 = brightness, 62 = volume)
//   ddc set <value> <vcp-hex>      write a value (decimal)
//   ddc caps                       the monitor's capabilities string
import Foundation
import IOKit

typealias AVCreate = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
typealias AVIO = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)!
let create = unsafeBitCast(dlsym(iokit, "IOAVServiceCreateWithService")!, to: AVCreate.self)
let i2cWrite = unsafeBitCast(dlsym(iokit, "IOAVServiceWriteI2C")!, to: AVIO.self)
let i2cRead = unsafeBitCast(dlsym(iokit, "IOAVServiceReadI2C")!, to: AVIO.self)

func service() -> CFTypeRef? {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(iter) }
    while case let s = IOIteratorNext(iter), s != 0 {
        defer { IOObjectRelease(s) }
        let loc = IORegistryEntryCreateCFProperty(s, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
        if loc == "External", let svc = create(kCFAllocatorDefault, s)?.takeRetainedValue() { return svc }
    }
    return nil
}

func write(_ svc: CFTypeRef, _ body: [UInt8]) -> IOReturn {
    var d = body
    let checksum = body.reduce(0x6E ^ 0x51) { $0 ^ $1 }   // DDC checksum over the destination, source and body
    d.append(checksum)
    let count = UInt32(d.count)
    return d.withUnsafeMutableBytes { i2cWrite(svc, 0x37, 0x51, $0.baseAddress!, count) }
}

func set(_ svc: CFTypeRef, _ vcp: UInt8, _ value: UInt16) -> IOReturn {
    var r: IOReturn = 0
    for _ in 0..<2 { r = write(svc, [0x84, 0x03, vcp, UInt8(value >> 8), UInt8(value & 0xFF)]); usleep(50_000) }
    return r
}

func get(_ svc: CFTypeRef, _ vcp: UInt8) -> (cur: UInt16, max: UInt16)? {
    for _ in 0..<6 {
        guard write(svc, [0x82, 0x01, vcp]) == 0 else { usleep(100_000); continue }
        usleep(60_000)
        var b = [UInt8](repeating: 0, count: 12)
        guard b.withUnsafeMutableBytes({ i2cRead(svc, 0x37, 0x51, $0.baseAddress!, 12) }) == 0 else { usleep(100_000); continue }
        // Reply: 6E 88 02 <result> <vcp> <type> <maxH> <maxL> <curH> <curL> <checksum>
        if b[2] == 0x02, b[3] == 0, b[4] == vcp { return (UInt16(b[8]) << 8 | UInt16(b[9]), UInt16(b[6]) << 8 | UInt16(b[7])) }
        usleep(150_000)
    }
    return nil
}

func caps(_ svc: CFTypeRef) -> String {
    var out = [UInt8](), off = 0, fails = 0
    while fails < 8 {
        guard write(svc, [0x83, 0xF3, UInt8(off >> 8), UInt8(off & 0xFF)]) == 0 else { fails += 1; continue }
        usleep(250_000)
        var b = [UInt8](repeating: 0, count: 40)
        _ = b.withUnsafeMutableBytes { i2cRead(svc, 0x37, 0x51, $0.baseAddress!, 40) }
        let len = Int(b[1] & 0x7F)
        guard b[2] == 0xE3, len >= 3, Int(b[3]) << 8 | Int(b[4]) == off else { fails += 1; usleep(200_000); continue }
        if len == 3 { break }
        out += b[5..<(2 + len)]; off += len - 3; fails = 0
    }
    return String(decoding: out, as: UTF8.self)
}

let args = CommandLine.arguments
guard let svc = service() else { print("no external monitor with DDC"); exit(1) }
switch args.count > 1 ? args[1] : "" {
case "read":
    let vcp = UInt8(args.count > 2 ? args[2] : "60", radix: 16) ?? 0x60
    if let v = get(svc, vcp) { print(String(format: "%02X current=%d (0x%02X) max=%d", vcp, v.cur, v.cur, v.max)) }
    else { print(String(format: "%02X unreadable", vcp)) }
case "set":
    let vcp = UInt8(args.count > 3 ? args[3] : "60", radix: 16) ?? 0x60
    print("write \(set(svc, vcp, UInt16(args[2])!) == 0 ? "ok" : "failed")")
case "caps": print(caps(svc))
default: print("usage: ddc read <vcp-hex> | ddc set <value> <vcp-hex> | ddc caps")
}
