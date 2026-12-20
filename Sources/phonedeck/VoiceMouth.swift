import AVFoundation
import CoreAudio
import NaturalLanguage

/// Claude's voice: Kokoro, an open neural voice that runs on this Mac (files in ~/.phonedeck/voice). Speaks sentence by
/// sentence, so the first words come while the rest is still being written. Sound goes to the speakers the Mac plays through
/// when those are outside ones (an amplifier behind a monitor, AirPlay), else to the phone, else to the Mac's own speakers.
final class VoiceMouth {
    static let rate = 24000.0
    static let folder = NSHomeDirectory() + "/.phonedeck/voice"
    static var installed: Bool { ["kokoro-v1.0.onnx", "voices-v1.0.bin", ".venv/bin/python"].allSatisfy { FileManager.default.fileExists(atPath: folder + "/" + $0) } }

    private let queue = DispatchQueue(label: "voice-mouth")
    private let lock = NSLock()
    private var worker: Process?, toWorker: FileHandle?, fromWorker: FileHandle?
    private var lastUse = Date()
    private var _until = Date.distantPast, _pending = 0, _round = 0
    private var local: [AVAudioPlayer] = []
    /// Plays 24 kHz mono s16le on the phone; false when no phone can.
    var phone: (Data) -> Bool = { _ in false }
    var hushPhone: () -> Void = {}

    static var useSpeakers: Bool {
        get { UserDefaults.standard.object(forKey: "voiceOnSpeakers") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "voiceOnSpeakers") }
    }
    /// Whether the Mac's sound output is something outside the Mac: not its own speakers, not a virtual device like BlackHole.
    static func outsideSpeakers() -> Bool {
        func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: T) -> T? {
            var a = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var v = value, size = UInt32(MemoryLayout<T>.size)
            return AudioObjectGetPropertyData(object, &a, 0, nil, &size, &v) == noErr ? v : nil
        }
        guard let device = read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0)), device != 0,
              let kind = read(device, kAudioDevicePropertyTransportType, UInt32(0)) else { return false }
        return [kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt,
                kAudioDeviceTransportTypeAirPlay, kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(kind)
    }

    /// True from the first word to a moment after the last one (the phone's mic would hear it).
    var speaking: Bool { lock.lock(); defer { lock.unlock() }; return _pending > 0 || Date() < _until.addingTimeInterval(0.4) }

    func say(_ text: String) {
        let clean = Self.speakable(text)
        guard !clean.isEmpty else { return }
        lock.lock(); _pending += 1; let round = _round; lock.unlock()
        queue.async {
            defer { self.lock.lock(); if round == self._round { self._pending -= 1 }; self.lock.unlock() }
            self.lock.lock(); let stale = round != self._round; self.lock.unlock()
            if !stale, let pcm = self.speech(clean) { self.play(pcm, round) }
        }
    }

    /// Two soft notes: "I'm listening".
    func chime() {
        var d = Data()
        for (f, secs) in [(660.0, 0.09), (880.0, 0.14)] {
            let n = Int(secs * Self.rate)
            for i in 0..<n {
                let t = Double(i) / Self.rate, fade = min(1, Double(i) / 200) * pow(1 - Double(i) / Double(n), 1.5)
                withUnsafeBytes(of: Int16(sin(2 * .pi * f * t) * fade * 9000).littleEndian) { d.append(contentsOf: $0) }
            }
        }
        lock.lock(); let round = _round; lock.unlock()
        play(d, round)
    }

    func stop() {
        lock.lock(); _round += 1; _pending = 0; _until = .distantPast; lock.unlock()
        hushPhone()
        DispatchQueue.main.async { self.local.forEach { $0.stop() }; self.local = [] }
    }

    /// Starts the voice ahead of the first sentence (loading it takes a couple of seconds).
    func warmUp() { queue.async { _ = self.start(); self.lastUse = Date() } }
    /// Frees its memory (about 600 MB) when nobody has talked for a while.
    func rest() { queue.async { if self.worker != nil, Date().timeIntervalSince(self.lastUse) > 600 { self.worker?.terminate(); self.worker = nil } } }

    private func play(_ sound: Data, _ round: Int) {
        let outside = Self.useSpeakers && Self.outsideSpeakers()
        lock.lock()
        // Digital outputs swallow the first moment after a silence, so start with a little of it.
        let pcm = outside && _until < Date() ? Data(count: Int(Self.rate * 0.35) * 2) + sound : sound
        guard round == _round else { lock.unlock(); return }
        let secs = Double(pcm.count / 2) / Self.rate, start = max(Date(), _until)
        _until = start.addingTimeInterval(secs)
        lock.unlock()
        if !outside, phone(pcm) { return }
        let wav = Self.wav(pcm), wait = start.timeIntervalSinceNow
        DispatchQueue.main.async {
            guard let p = try? AVAudioPlayer(data: wav) else { return }
            if !outside { p.currentDevice = "BuiltInSpeakerDevice" }   // the default output may be a virtual one
            self.local.removeAll { !$0.isPlaying }   // the finished ones; a waiting one counts as playing
            self.local.append(p)
            p.play(atTime: p.deviceCurrentTime + max(0, wait))
        }
    }

    private func start() -> Bool {
        if worker?.isRunning == true { return true }
        guard Self.installed else { return false }
        let script = Self.folder + "/speak.py"
        try? Self.python.write(toFile: script, atomically: true, encoding: .utf8)
        let p = Process(), i = Pipe(), o = Pipe()
        p.executableURL = URL(fileURLWithPath: Self.folder + "/.venv/bin/python"); p.arguments = [script]
        p.currentDirectoryURL = URL(fileURLWithPath: Self.folder)
        p.standardInput = i; p.standardOutput = o; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        worker = p; toWorker = i.fileHandleForWriting; fromWorker = o.fileHandleForReading
        return true
    }

    private func speech(_ text: String) -> Data? {
        lastUse = Date()
        let spanish = Self.isSpanish(text)
        let voice = UserDefaults.standard.string(forKey: spanish ? "voiceSpanish" : "voiceEnglish") ?? (spanish ? "em_alex" : "am_michael")
        guard start(), let line = try? JSONSerialization.data(withJSONObject: ["text": text, "voice": voice, "lang": spanish ? "es-419" : voice.hasPrefix("b") ? "en-gb" : "en-us"]),
              (try? toWorker?.write(contentsOf: line + Data("\n".utf8))) != nil,
              let head = try? fromWorker?.read(upToCount: 4), head.count == 4 else { worker?.terminate(); worker = nil; print("Claude's voice stopped working"); return nil }
        var left = head.reduce(0) { $0 << 8 | Int($1) }, pcm = Data()
        while left > 0, let d = try? fromWorker?.read(upToCount: left), !d.isEmpty { pcm += d; left -= d.count }
        return pcm.isEmpty ? nil : pcm
    }

    static func isSpanish(_ s: String) -> Bool {
        let r = NLLanguageRecognizer(); r.languageConstraints = [.english, .spanish]; r.processString(s)
        return r.dominantLanguage == .spanish
    }

    /// Written text to spoken text: no Markdown marks, no web addresses, no emoji.
    static func speakable(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?m)^\s*([-*•#>]+|\d+\.)\s+"#, with: "", options: .regularExpression)
        t = t.filter { !"*`_#|~".contains($0) && !($0.unicodeScalars.first!.properties.isEmojiPresentation) }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Takes the finished sentences off the front of `buffer`.
    static func sentences(_ buffer: inout String, all: Bool = false) -> [String] {
        var out: [String] = [], start = buffer.startIndex, i = buffer.startIndex
        while i < buffer.endIndex {
            let next = buffer.index(after: i)
            let ends = buffer[i] == "\n" || ".!?…".contains(buffer[i]) && next < buffer.endIndex && buffer[next].isWhitespace
            if ends, buffer.distance(from: start, to: next) >= 12 { out.append(String(buffer[start..<next])); start = next }
            i = next
        }
        buffer = String(buffer[start...])
        if all { out.append(buffer); buffer = "" }
        return out.filter { $0.contains { $0.isLetter || $0.isNumber } }
    }

    private static func wav(_ pcm: Data) -> Data {
        func le(_ v: Int, _ bytes: Int) -> Data { Data((0..<bytes).map { UInt8(truncatingIfNeeded: v >> ($0 * 8)) }) }
        let hz = Int(rate)
        let parts: [Data] = [Data("RIFF".utf8), le(36 + pcm.count, 4), Data("WAVEfmt ".utf8), le(16, 4), le(1, 2), le(1, 2),
                             le(hz, 4), le(hz * 2, 4), le(2, 2), le(16, 2), Data("data".utf8), le(pcm.count, 4), pcm]
        return Data(parts.joined())
    }

    private static let python = """
    import json, struct, sys
    import numpy as np
    from kokoro_onnx import Kokoro
    out = sys.stdout.buffer
    k = Kokoro('kokoro-v1.0.onnx', 'voices-v1.0.bin')
    for line in sys.stdin:
        try:
            j = json.loads(line)
            a, rate = k.create(j['text'], voice=j['voice'], lang=j['lang'])
            peak = float(np.abs(a).max()) or 1.0
            d = (a / peak * 0.85 * 32767).astype('<i2').tobytes()
        except Exception:
            d = b''
        out.write(struct.pack('>I', len(d)) + d); out.flush()
    """
}
