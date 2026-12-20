import AppKit
import SwiftUI

/// Apple's SF Symbols as SVG paths for the deck. Old phones (iOS 9) have no SF Symbols, so the Mac draws them from
/// its own system library at run time and serves the outlines as /symbols.js. No Apple artwork is stored in this
/// project; names a Mac doesn't have fall back to the deck's own glyphs. Apple licenses the symbols for interfaces
/// on Apple devices only, and not for app icons or logos.
enum Symbols {
    /// Deck glyph → SF Symbol. Claude, Bluetooth and the battery have no entry or no Apple symbol and stay as drawn.
    private static let names: [String: String] = [
        // actions
        "moon": "moon.fill", "dark": "circle.lefthalf.filled", "cup": "cup.and.saucer.fill", "mic": "mic.fill", "micoff": "mic.slash.fill",
        "split": "rectangle.split.2x1", "fill": "arrow.up.left.and.arrow.down.right", "play": "play.fill", "pause": "pause.fill",
        "playpause": "playpause.fill", "prev": "backward.fill", "next": "forward.fill", "volup": "speaker.wave.3.fill",
        "voldown": "speaker.wave.1.fill", "audioout": "hifispeaker.fill", "sun": "sun.max.fill", "sunlow": "sun.min.fill",
        "gauge": "gauge.with.dots.needle.67percent", "sleep": "zzz", "shot": "camera.viewfinder", "cam": "video.fill",
        "flip": "arrow.triangle.2.circlepath", "back10": "gobackward.10", "fwd10": "goforward.10",
        // pages and widgets
        "bell": "bell.fill", "house": "house.fill", "briefcase": "briefcase.fill", "headphones": "headphones", "bubble": "bubble.fill",
        "desktop": "display", "camera": "camera.fill", "sparkles": "sparkles", "gamepad": "gamecontroller.fill", "film": "film.fill",
        "book": "book.fill", "heart": "heart.fill", "star": "star.fill", "bolt": "bolt.fill", "globe": "globe", "music": "music.note",
        "code": "chevron.left.forwardslash.chevron.right", "terminal": "apple.terminal", "brush": "paintbrush.fill", "person": "person.fill",
        "folder": "folder.fill", "calendar": "calendar", "chart": "chart.bar.fill", "battery": "battery.75percent", "wifi": "wifi",
        "timer": "timer", "sliders": "slider.horizontal.3", "youtube": "play.rectangle", "waveform": "waveform", "clock": "clock.fill",
        // weather
        "cloud": "cloud.fill", "cloudsun": "cloud.sun.fill", "fog": "cloud.fog.fill", "rain": "cloud.rain.fill", "snow": "cloud.snow.fill",
        "storm": "cloud.bolt.rain.fill",
        // interface
        "plus": "plus", "note": "square.and.pencil", "send": "arrow.up", "group": "person.2.fill", "undo": "arrow.uturn.backward",
        "trash": "trash", "check": "checkmark", "question": "questionmark.circle", "ellipsis": "ellipsis", "chevleft": "chevron.left",
        "chevright": "chevron.right", "resize": "arrow.up.left.and.arrow.down.right",
        // devices
        "d_phone": "iphone", "d_laptop": "laptopcomputer", "d_keyboard": "keyboard.fill", "d_mouse": "magicmouse.fill",
        "d_trackpad": "rectangle.fill", "d_headphones": "airpods.pro", "d_case": "airpods.pro.chargingcase.wireless.fill",
        "d_gamepad": "gamecontroller.fill", "d_watch": "applewatch",
        "d_classic": "iphone.gen1.landscape", "d_modern": "iphone.gen3.landscape", "d_tablet": "ipad.landscape",
    ]

    /// `window.PD_SYMBOLS = {glyph: "<path…>"}`. Drawn once at launch, on the main thread (SwiftUI needs it).
    @MainActor static func script() -> Data {
        var out: [String: String] = [:]
        for (glyph, name) in names { if let svg = svg(name) { out[glyph] = svg } }
        let json = (try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return Data("window.PD_SYMBOLS = ".utf8) + json + Data(";".utf8)
    }

    /// The symbol's outline in the deck's 24 × 24 box. Every symbol is drawn at the same point size and weight, so
    /// strokes match; only ones too wide for the box are scaled down.
    @MainActor private static func svg(_ name: String) -> String? {
        guard NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil else { return nil }
        // SwiftUI draws symbols into a PDF as outlines; AppKit's NSImage would put a bitmap there.
        let renderer = ImageRenderer(content: Image(systemName: name).symbolRenderingMode(.monochrome)
            .font(.system(size: 100, weight: .medium)).foregroundStyle(.black))
        let data = NSMutableData()
        var box = CGRect.zero
        renderer.render { size, draw in
            box.size = size
            guard let consumer = CGDataConsumer(data: data), let pdf = CGContext(consumer: consumer, mediaBox: &box, nil) else { return }
            pdf.beginPDFPage(nil); draw(pdf); pdf.endPDFPage(); pdf.closePDF()
        }
        guard box.width > 0, let provider = CGDataProvider(data: data), let doc = CGPDFDocument(provider), let page = doc.page(at: 1),
              let dict = page.dictionary else { return nil }
        let scale = min(24 / 118, 24 / box.width, 24 / box.height)
        // PDF's origin is bottom-left, SVG's is top-left.
        let fit = CGAffineTransform(a: scale, b: 0, c: 0, d: -scale, tx: 12 - box.width / 2 * scale, ty: 12 + box.height / 2 * scale)
        let reader = PathReader()
        var contents: CGPDFStreamRef?
        guard CGPDFDictionaryGetStream(dict, "Contents", &contents), let contents else { return nil }
        reader.run(contents, resources: resources(dict), base: fit, depth: 0)
        return reader.svg.isEmpty || reader.unsupported ? nil : reader.svg
    }

    private static func resources(_ dict: CGPDFDictionaryRef) -> CGPDFDictionaryRef? {
        var r: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(dict, "Resources", &r) ? r : nil
    }

    /// Reads the few PDF drawing operators macOS uses for symbols (paths, transforms, nested forms).
    private final class PathReader {
        var svg = "", unsupported = false

        func run(_ stream: CGPDFStreamRef, resources res: CGPDFDictionaryRef?, base: CGAffineTransform, depth: Int) {
            var format = CGPDFDataFormat.raw
            guard depth < 6, let raw = CGPDFStreamCopyData(stream, &format) else { return }
            var ctm = base, stack: [CGAffineTransform] = [], args: [CGFloat] = [], name = "", d = "", last = CGPoint.zero
            func num(_ v: CGFloat) -> String {
                let s = String(format: "%.2f", Double(v)); return s.hasSuffix(".00") ? String(s.dropLast(3)) : s
            }
            func pt(_ i: Int) -> String { let p = CGPoint(x: args[i], y: args[i + 1]).applying(ctm); return num(p.x) + " " + num(p.y) }
            for token in String(decoding: raw as Data, as: UTF8.self).split(whereSeparator: { $0.isWhitespace }) {
                if let v = Double(token) { args.append(CGFloat(v)); continue }
                if token.hasPrefix("/") { name = String(token.dropFirst()); continue }
                let n = args.count
                switch token {
                case "q": stack.append(ctm)
                case "Q": if let t = stack.popLast() { ctm = t }
                case "cm" where n >= 6: ctm = CGAffineTransform(a: args[0], b: args[1], c: args[2], d: args[3], tx: args[4], ty: args[5]).concatenating(ctm)
                case "m" where n >= 2: d += "M" + pt(0); last = CGPoint(x: args[0], y: args[1])
                case "l" where n >= 2: d += "L" + pt(0); last = CGPoint(x: args[0], y: args[1])
                case "c" where n >= 6: d += "C" + pt(0) + " " + pt(2) + " " + pt(4); last = CGPoint(x: args[4], y: args[5])
                case "v" where n >= 4:
                    let p = last.applying(ctm)
                    d += "C" + num(p.x) + " " + num(p.y) + " " + pt(0) + " " + pt(2); last = CGPoint(x: args[2], y: args[3])
                case "y" where n >= 4: d += "C" + pt(0) + " " + pt(2) + " " + pt(2); last = CGPoint(x: args[2], y: args[3])
                case "h": d += "Z"
                case "re" where n >= 4:
                    let (x, y, w, h) = (args[0], args[1], args[2], args[3])
                    args = [x, y, x + w, y, x + w, y + h, x, y + h]
                    d += "M" + pt(0) + "L" + pt(2) + "L" + pt(4) + "L" + pt(6) + "Z"
                case "f", "F", "f*":
                    if !d.isEmpty { svg += "<path fill=\"currentColor\" stroke=\"none\"" + (token == "f*" ? " fill-rule=\"evenodd\"" : "") + " d=\"\(d)\"/>" }
                    d = ""
                case "n": d = ""   // a clip to the symbol's own box
                case "S", "s", "B", "b", "B*", "b*", "sh", "BI": unsupported = true
                case "Do":
                    var forms: CGPDFDictionaryRef?, form: CGPDFStreamRef?
                    if let res, CGPDFDictionaryGetDictionary(res, "XObject", &forms), let forms,
                       CGPDFDictionaryGetStream(forms, name, &form), let form, let fd = CGPDFStreamGetDictionary(form) {
                        var kind: UnsafePointer<CChar>?
                        if CGPDFDictionaryGetName(fd, "Subtype", &kind), let kind, String(cString: kind) == "Image" { unsupported = true; return }
                        var inner = ctm, m: CGPDFArrayRef?
                        if CGPDFDictionaryGetArray(fd, "Matrix", &m), let m {
                            var v = [CGPDFReal](repeating: 0, count: 6)
                            for i in 0..<6 { CGPDFArrayGetNumber(m, i, &v[i]) }
                            inner = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]).concatenating(ctm)
                        }
                        run(form, resources: Symbols.resources(fd) ?? res, base: inner, depth: depth + 1)
                    }
                default: break
                }
                args.removeAll()
            }
        }
    }
}
