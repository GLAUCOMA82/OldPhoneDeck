import AppKit
import IOKit.ps
import IOKit.pwr_mgt

/// Sleep mode for a Mac that is charged by its monitor. Some monitors (the MSI MD271UL) drop the whole USB-C connection when
/// they go into standby. macOS then puts a closed Mac to sleep, where a deck can't reach it, and the reconnecting monitor wakes
/// it again every 40 seconds. So while a deck is open at the desk, the monitor never enters standby: after the Mac's usual
/// display-sleep time the picture turns black and the backlight goes to its minimum. A tap on a deck, the mouse or the keyboard
/// brings it back, and the Mac locks after the same delay as with normal display sleep.
final class SleepGuard {
    static let shared = SleepGuard()

    struct Input {
        var enabled = true, deckOpen = true
        var docked = true              // an external monitor is connected and the Mac is charging
        var screenOff = false          // macOS has put the screens to sleep itself
        var othersHold = false         // another app keeps the display on (a video, a call)
        var idle: TimeInterval = 0     // since the last touch of a keyboard, mouse or trackpad
        var limit: TimeInterval = 600  // the Mac's display-sleep time; 0 = never
    }
    enum Change: Equatable { case none, darken, lighten }

    /// The decisions on their own, so they can be tested without touching the Mac.
    struct Rules {
        private(set) var dark = false
        private(set) var hold = false          // keep macOS from sleeping the monitor
        private var since = Date.distantPast, wokenAt = Date.distantPast
        mutating func step(_ i: Input, now: Date) -> Change {
            let can = i.enabled && i.docked && !i.screenOff
            defer { hold = can && (i.deckOpen || dark) }
            if dark {
                // Touched since it went dark. The first second doesn't count: a hand may still be leaving the mouse.
                let touched = now.timeIntervalSince(since) - i.idle > 1
                return !can || touched ? wake(now) : .none
            }
            guard can, i.deckOpen, !i.othersHold, i.limit > 0,
                  min(i.idle, now.timeIntervalSince(wokenAt)) >= i.limit else { return .none }
            return darken(now)
        }
        mutating func darken(_ now: Date) -> Change { if dark { return .none }; dark = true; since = now; return .darken }
        mutating func wake(_ now: Date) -> Change { wokenAt = now; if !dark { return .none }; dark = false; return .lighten }
        func shouldLock(after delay: TimeInterval?, now: Date) -> Bool { dark && delay.map { now.timeIntervalSince(since) >= $0 } ?? false }
    }

    private let queue = DispatchQueue(label: "sleep-guard")
    private var rules = Rules(), holding = false, ticks = 0
    private var deckSeen = Date.distantPast
    private var limit: TimeInterval = 600, lockDelay: TimeInterval?, locked = false
    private var displayHold = IOPMAssertionID(0), activity = IOPMAssertionID(0)
    private var timer: DispatchSourceTimer?, term: DispatchSourceSignal?, tap: CFMachPort?
    private let lock = NSLock()
    private var _dark = false
    private var dark: Bool { get { lock.lock(); defer { lock.unlock() }; return _dark } set { lock.lock(); _dark = newValue; lock.unlock() } }

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "blackScreenSleep") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "blackScreenSleep") }
    }

    /// What the decks show a sleeping face for.
    var asleep: Bool { dark || Self.screenAsleep }

    func start() {
        MacControls.undimMonitor()   // in case PhoneDeck stopped while the screen was dark
        atexit { if SleepGuard.shared.dark { SleepGuard.shared.lighten() } }
        signal(SIGTERM, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        s.setEventHandler { exit(0) }
        s.resume(); term = s
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 0.25)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume(); timer = t
    }

    /// A deck asked for data: it is open and could be tapped.
    func deckIsOpen() { queue.async { self.deckSeen = Date() } }

    /// The deck's Display Sleep button: the black screen at the desk, normal display sleep anywhere else.
    func sleepNow() {
        queue.async {
            if Self.enabled, Self.docked, !Self.screenAsleep { self.apply(self.rules.darken(Date())) }
            else { _ = Stats.run("/usr/bin/pmset", ["displaysleepnow"], timeout: 5) }
        }
    }

    func wake() {
        queue.async {
            self.apply(self.rules.wake(Date()))
            let r = IOPMAssertionDeclareUserActivity("PhoneDeck: woken from a deck" as CFString, kIOPMUserActiveLocal, &self.activity)
            if r != kIOReturnSuccess { print("Could not wake the screen (\(r))") }
        }
    }

    private func tick() {
        ticks += 1
        guard dark || ticks % 4 == 1 else { return }
        if !dark, ticks % 240 == 1 { limit = Self.displaySleepTime() }
        var i = Input()
        i.enabled = Self.enabled
        i.deckOpen = Date().timeIntervalSince(deckSeen) < 120
        i.docked = Self.docked
        i.screenOff = Self.screenAsleep
        i.idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
        i.limit = limit
        i.othersHold = !dark && i.idle >= limit && Self.othersHoldDisplay()
        apply(rules.step(i, now: Date()))
        if rules.hold != holding {
            holding = rules.hold
            if holding {
                IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                            "PhoneDeck: black screen instead of monitor standby" as CFString, &displayHold)
            } else { IOPMAssertionRelease(displayHold) }
        }
        guard dark else { return }
        if ticks % 8 == 0 { Self.setBlack() }   // macOS can reset the colours, e.g. when Night Shift changes
        if !locked, rules.shouldLock(after: lockDelay, now: Date()) { locked = true; Self.lockScreen() }
    }

    private func apply(_ c: Change) {
        switch c {
        case .none: break
        case .darken:
            dark = true; locked = false
            lockDelay = Self.screenLockDelay()
            Self.setBlack()
            DispatchQueue.main.async { self.catchInput() }
            MacControls.dimMonitor()
            print("Sleep mode: screen black, locks \(lockDelay.map { "after \(Int($0)) s" } ?? "never")")
        case .lighten:
            lighten()
            print("Sleep mode: screen back on")
        }
    }

    private func lighten() {
        CGDisplayRestoreColorSyncSettings()
        MacControls.undimMonitor()
        dark = false
    }

    /// The key press or click that wakes the screen must not reach an app nobody can see.
    private func catchInput() {
        if tap == nil {
            let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                    eventsOfInterest: types.reduce(0) { $0 | 1 << $1.rawValue }, callback: { _, _, event, _ in
                let me = SleepGuard.shared
                if me.dark { me.queue.async { me.apply(me.rules.wake(Date())) }; return nil }
                if let tap = me.tap { CGEvent.tapEnable(tap: tap, enable: false) }
                return Unmanaged.passUnretained(event)
            }, userInfo: nil)
            if let tap { CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes) }
        }
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    // MARK: The Mac

    private static func displays() -> [CGDirectDisplayID] {
        var n: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetOnlineDisplayList(n, &ids, &n)
        return ids.prefix(Int(n)).filter { CGDisplayVendorNumber($0) != 0x1234 }   // 0x1234: PhoneDeck's own virtual display
    }
    /// True when macOS has turned every real screen off (or there is none).
    static var screenAsleep: Bool { displays().allSatisfy { CGDisplayIsAsleep($0) != 0 } }

    static var docked: Bool {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        return IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPMACPowerKey
            && displays().contains { CGDisplayIsBuiltin($0) == 0 }
    }

    private static func setBlack() { for d in displays() { CGSetDisplayTransferByFormula(d, 0, 0, 1, 0, 0, 1, 0, 0, 1) } }

    private static func firstNumber(after word: String, in text: String) -> Double? {
        guard let r = text.range(of: word) else { return nil }
        return Double(text[r.upperBound...].drop { !$0.isNumber }.prefix { $0.isNumber })
    }

    /// "Turn display off when inactive", in seconds; 0 = never.
    static func displaySleepTime() -> TimeInterval {
        firstNumber(after: " displaysleep", in: output("/usr/bin/pmset", ["-g"])).map { $0 * 60 } ?? 600
    }

    /// How long after the display turns off the Mac asks for a password; nil = never. Unknown answers count as five minutes.
    static func screenLockDelay() -> TimeInterval? { lockDelay(from: output("/usr/sbin/sysadminctl", ["-screenLock", "status"])) }
    static func lockDelay(from s: String) -> TimeInterval? {
        if s.contains("screenLock is off") { return nil }
        if s.contains("immediate") { return 0 }
        return firstNumber(after: "screenLock delay is", in: s) ?? 300
    }

    private static func output(_ tool: String, _ args: [String]) -> String {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        p.standardOutput = pipe; p.standardError = pipe   // sysadminctl answers on stderr
        guard (try? p.run()) != nil else { return "" }
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: d, as: UTF8.self)
    }

    private static func othersHoldDisplay() -> Bool {
        var all: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&all) == kIOReturnSuccess, let d = all?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return false }
        return d.contains { pid, list in
            pid.int32Value != getpid() && list.contains {
                ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"].contains($0["AssertType"] as? String ?? "") && ($0["AssertLevel"] as? Int ?? 0) > 0
            }
        }
    }

    /// Same as Control-Command-Q. There is no public call for it.
    private static func lockScreen() {
        guard let h = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY), let f = dlsym(h, "SACLockScreenImmediate") else {
            return print("Could not lock the screen")
        }
        let r = unsafeBitCast(f, to: (@convention(c) () -> Int32).self)()
        print(r == 0 ? "Sleep mode: locked the Mac" : "Could not lock the screen (\(r))")
    }
}
