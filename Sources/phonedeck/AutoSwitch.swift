import AppKit
import CoreAudio

/// Makes the Mac use the phone by itself. When the phone's mic comes on, BlackHole becomes the Mac's sound input; when it
/// goes off (or the phone leaves), the input that was set before comes back. When the phone's camera comes on, OBS opens
/// with its virtual camera running. It acts only at those moments, so an input chosen by hand in between is left alone.
/// macOS has no system-wide camera setting: each app still needs "OBS Virtual Camera" picked once.
final class AutoSwitch {
    /// The parts that touch the Mac, so the rules can be tested without changing its settings. Inputs are CoreAudio UIDs.
    struct Mac {
        var currentInput: () -> String?
        var builtInInput: () -> String?
        var phoneInput: () -> String?          // BlackHole; nil if it isn't installed
        var setInput: (String) -> Bool         // false if the device is gone
        var openOBS: () -> Void
        var savedInput: () -> String?          // the input to go back to; set only while BlackHole was chosen here
        var saveInput: (String?) -> Void
    }

    /// Follows one switch. Switching off counts at once; a lost signal only after `grace`, so a short dropout changes nothing.
    struct Follower {
        var active = false
        private var lastLive: Date?
        init(active: Bool = false) { self.active = active }
        mutating func changed(on: Bool, live: Bool, now: Date, grace: TimeInterval) -> Bool? {
            if live || lastLive == nil { lastLive = now }
            let want = on && (live || (active && now.timeIntervalSince(lastLive!) < grace))
            guard want != active else { return nil }
            active = want
            return want
        }
    }

    private let mac: Mac
    private let grace: TimeInterval
    private var camera = Follower()
    private var mic: Follower
    private var timer: DispatchSourceTimer?

    init(mac: Mac, grace: TimeInterval = 8) {
        self.mac = mac
        self.grace = grace
        // PhoneDeck quit while the phone was the mic: carry on from there, so the old input still comes back.
        mic = Follower(active: mac.savedInput() != nil && mac.currentInput() == mac.phoneInput())
    }

    func start(status: @escaping () -> (cameraOn: Bool, cameraLive: Bool, micOn: Bool, micLive: Bool)) {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "auto-switch"))
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            let s = status()
            self?.step(cameraOn: s.cameraOn, cameraLive: s.cameraLive, micOn: s.micOn, micLive: s.micLive, now: Date())
        }
        t.resume()
        timer = t
    }

    func step(cameraOn: Bool, cameraLive: Bool, micOn: Bool, micLive: Bool, now: Date) {
        if camera.changed(on: cameraOn, live: cameraLive, now: now, grace: grace) == true { mac.openOBS() }
        guard let change = mic.changed(on: micOn, live: micLive, now: now, grace: grace), let phone = mac.phoneInput() else { return }
        let current = mac.currentInput()
        if change {
            mac.saveInput((current == phone ? nil : current) ?? mac.builtInInput())
            if current != phone, mac.setInput(phone) { print("Phone mic on: the Mac now listens to \(phone)") }
        } else {
            let before = mac.savedInput()
            mac.saveInput(nil)
            guard current == phone else { return }   // another input was chosen meanwhile: keep it
            if let before, mac.setInput(before) { print("Phone mic off: the Mac listens to \(before) again") }
            else if let own = mac.builtInInput(), mac.setInput(own) { print("Phone mic off: the Mac listens to its own mic") }
        }
    }
}

extension AutoSwitch.Mac {
    /// This Mac. `micDevice` is part of the name of the device that carries the phone's mic (normally "BlackHole").
    static func real(micDevice: String) -> AutoSwitch.Mac {
        let key = "inputBeforePhone"
        return AutoSwitch.Mac(
            currentInput: { MacControls.defaultInputUID },
            builtInInput: { MacControls.inputs().first { $0.builtIn }?.uid },
            phoneInput: { MacControls.inputs().first { $0.name.localizedCaseInsensitiveContains(micDevice) }?.uid },
            setInput: { MacControls.setDefaultInput(uid: $0) },
            openOBS: {
                DispatchQueue.main.async {
                    let id = "com.obsproject.obs-studio"
                    guard NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty,
                          let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
                    let c = NSWorkspace.OpenConfiguration()
                    c.arguments = ["--startvirtualcam"]; c.activates = false; c.addsToRecentItems = false
                    NSWorkspace.shared.openApplication(at: app, configuration: c) { _, error in
                        print(error.map { "Could not open OBS: \($0.localizedDescription)" } ?? "Phone camera on: opened OBS with its virtual camera")
                    }
                }
            },
            savedInput: { UserDefaults.standard.string(forKey: key) },
            saveInput: { UserDefaults.standard.set($0, forKey: key) })
    }
}
