import AVFoundation
import NaturalLanguage
import Speech

/// Takes one narrow tone out of 16 kHz sound. Power supplies and amplifiers hum at multiples of the mains frequency, in the
/// middle of the voice range, so the tones go and the voice around them stays.
struct HumFilter {
    static let mains = [100.0, 200, 300, 400, 120, 240].map { HumFilter(hz: $0) }   // 50 Hz and 60 Hz countries
    private let b: Double, c: Double, a2: Double
    private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
    init(hz: Double, width: Double = 8) {
        let w = 2 * Double.pi * hz / 16000, alpha = sin(w) * width / hz / 2
        b = 1 / (1 + alpha); c = -2 * cos(w) * b; a2 = (1 - alpha) * b
    }
    mutating func run(_ x: Double) -> Double {
        let y = b * x + c * x1 + b * x2 - c * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
}

/// Cuts the phone's microphone (16 kHz mono s16le) into utterances by loudness, so speech recognition only runs when someone talks.
struct UtteranceCutter {
    static let frame = 480                       // 30 ms
    private var pending: [Int16] = [], lead: [[Int16]] = [], said: [Int16] = []
    private var filters = HumFilter.mains
    private var levels: [Float] = [], next = 0   // the last 3 seconds
    private var recent: [Bool] = [], quiet = 0, talking = false, voiced = 0
    private let pause = 27                       // 0.8 s of silence ends an utterance

    mutating func reset() { pending = []; lead = []; said = []; recent = []; quiet = 0; voiced = 0; talking = false }

    private mutating func clean(_ s: Int16) -> Int16 {
        var v = Double(s)
        for i in filters.indices { v = filters[i].run(v) }
        return Int16(max(-32768, min(32767, v)))
    }

    mutating func feed(_ pcm: Data) -> [[Int16]] {
        pcm.withUnsafeBytes { raw in for s in raw.bindMemory(to: Int16.self) { pending.append(clean(Int16(littleEndian: s))) } }
        var out: [[Int16]] = []
        while pending.count >= Self.frame {
            let f = Array(pending.prefix(Self.frame)); pending.removeFirst(Self.frame)
            let level = (f.reduce(Float(0)) { $0 + Float($1) * Float($1) } / Float(f.count)).squareRoot() / 32768
            // The background is the quiet tenth of the last 3 seconds: speech has gaps, a fan or hum doesn't.
            if levels.count < 100 { levels.append(level) } else { levels[next] = level; next = (next + 1) % 100 }
            guard levels.count >= 10 else { lead.append(f); continue }
            let floor = levels.sorted()[levels.count / 10]
            let loud = level > max(floor * 2, 0.004)
            recent.append(loud); if recent.count > 6 { recent.removeFirst() }
            if !talking {
                lead.append(f); if lead.count > 16 { lead.removeFirst() }   // keep half a second from before it got loud
                if recent.filter({ $0 }).count >= 3 { talking = true; said = lead.flatMap { $0 }; lead = []; quiet = 0; voiced = 3 }
                continue
            }
            said += f
            if loud { quiet = 0; voiced += 1 } else { quiet += 1 }
            if quiet >= pause || said.count > 16000 * 25 {
                if voiced >= 7 { out.append(said) }   // shorter than 0.2 s: a click or a knock
                said = []; recent = []; talking = false
            }
        }
        return out
    }
}

enum Wake {
    static func words(_ s: String) -> [(word: String, end: String.Index)] {
        var out: [(String, String.Index)] = [], cur = "", i = s.startIndex
        func flush(_ at: String.Index) {
            if !cur.isEmpty { out.append((cur.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil), at)); cur = "" }
        }
        while i < s.endIndex { if s[i].isLetter || s[i].isNumber { cur.append(s[i]) } else { flush(i) }; i = s.index(after: i) }
        flush(s.endIndex)
        return out.map { (word: $0.0, end: $0.1) }
    }
    private static let calls: Set<String> = ["hey", "hei", "ey", "oye", "oi", "hola", "ok", "okay", "okey", "hi", "hello"]
    private static let weakCalls: Set<String> = ["e", "y", "a", "he", "hay"]          // misheard "hey"; only at the very start
    private static let names: Set<String> = ["claude", "claud", "clau", "clode", "clod", "klaud", "klaude", "clawd", "clo", "klo"]
    private static let looseNames: Set<String> = ["cloud", "clawed", "clouds", "claw", "claws", "clause", "close", "cla"]  // only after a clear "hey"

    /// What follows "Hey Claude" ("" when nothing does), or nil when Claude wasn't called.
    static func command(in text: String) -> String? {
        let w = words(text)
        guard w.count >= 2 else { return nil }
        for i in 0..<min(w.count - 1, 4) {
            let a = w[i].word, b = w[i + 1].word
            guard calls.contains(a) && (names.contains(b) || looseNames.contains(b)) || i == 0 && weakCalls.contains(a) && (names.contains(b) || b == "claw") else { continue }
            return String(text[w[i + 1].end...]).trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?¡¿;:-–—\n"))
                + (text.last.map { "?!".contains($0) && w.count > i + 2 ? String($0) : "" } ?? "")
        }
        return nil
    }

    /// A spoken yes or no, in English or (Chilean) Spanish; nil when it is neither. Any "no" wins.
    static func answer(_ text: String) -> Bool? {
        let w = words(text).map(\.word)
        guard !w.isEmpty, w.count <= 8 else { return nil }
        if w.contains(where: ["no", "nope", "dont", "don", "stop", "cancel", "wait", "para", "cancela", "espera", "nunca", "not", "tampoco"].contains) { return false }
        return w.contains(where: ["yes", "yeah", "yep", "yup", "sure", "si", "dale", "claro", "obvio", "hazlo", "bueno", "ya"].contains) ||
            w.starts(with: ["go", "ahead"]) || w.starts(with: ["do", "it"]) ? true : nil
    }
}

/// Offline speech recognition in two languages at once; the one that is surer of what it heard wins.
@available(macOS 26, *)
enum Transcriber {
    static func text(_ samples: [Int16]) async throws -> (text: String, language: String) {
        let langs = ["en": Locale(identifier: "en_US"), "es": Locale(identifier: "es_CL")]
        let modules = langs.map { ($0.key, SpeechTranscriber(locale: $0.value, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.transcriptionConfidence])) }
        let context = AnalysisContext()
        context.contextualStrings = [.general: ["Claude", "Hey Claude", "Oye Claude", "PhoneDeck"]]
        let analyzer = SpeechAnalyzer(modules: modules.map(\.1))
        try await analyzer.setContext(context)
        let source = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
        let target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules.map(\.1)) ?? source
        guard let buffer = convert(samples, from: source, to: target) else { return ("", "en") }
        let readers = modules.map { lang, m in
            Task { () -> (String, String, Double) in
                var text = "", sum = 0.0, n = 0.0
                for try await r in m.results {
                    text += String(r.text.characters)
                    for run in r.text.runs {
                        let k = Double(r.text[run.range].characters.count)
                        if let c = run.transcriptionConfidence { sum += c * k; n += k }
                    }
                }
                return (lang, text, n > 0 ? sum / n : 0)
            }
        }
        let (stream, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        feed.yield(AnalyzerInput(buffer: buffer)); feed.finish()
        try await analyzer.start(inputSequence: stream)
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        var best = ("en", "", 0.0)
        for r in readers { let x = try await r.value; if !x.1.isEmpty, x.2 > best.2 { best = x } }
        return (best.1.trimmingCharacters(in: .whitespacesAndNewlines), best.0)
    }

    private static func convert(_ s: [Int16], from: AVAudioFormat, to: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let input = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: AVAudioFrameCount(s.count)) else { return nil }
        input.frameLength = AVAudioFrameCount(s.count)
        s.withUnsafeBufferPointer { input.int16ChannelData![0].update(from: $0.baseAddress!, count: s.count) }
        if from == to { return input }
        guard let conv = AVAudioConverter(from: from, to: to),
              let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: AVAudioFrameCount(Double(s.count) * to.sampleRate / from.sampleRate) + 1024) else { return nil }
        var given = false, error: NSError?
        conv.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .endOfStream; return nil }
            given = true; status.pointee = .haveData; return input
        }
        return error == nil ? out : nil
    }
}
