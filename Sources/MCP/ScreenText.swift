import Foundation
import CoreImage
import Vision

/// The text on the phone's screen, read with Vision's on-device OCR.
///
/// Most of what an agent needs from a phone screen is its text, and as text it
/// costs well under half the tokens of a screenshot (measured 2026-10-20 on
/// Meituan / WeChat screens: ~320–580 text tokens against ~990 for the image),
/// with exact positions instead of ones estimated off a picture. What OCR can't
/// see — icon-only buttons, pictures, a switch's state — still needs `screenshot`.
///
/// Chinese needs the `.accurate` level (`.fast` misses most of it): ~0.2–0.3 s
/// for a full 1440×3168 frame once the model is loaded. Loading it the first
/// time after boot takes ~16 s, hence `warmUp()`.
enum ScreenText {
    struct Item {
        let text: String
        /// In screenshot coordinates (`ScreenSpace`), top-left origin.
        let box: CGRect
        var x: Int { Int(box.midX.rounded()) }
        var y: Int { Int(box.midY.rounded()) }
    }

    /// One recognition at a time: they are CPU/ANE-heavy, and parallel ones only
    /// slow each other down.
    private static let queue = DispatchQueue(label: "tech.xvanturing.ocr", qos: .userInitiated)
    private static let warmLock = NSLock()
    private static var warmed = false

    /// Load the recognition model in the background so the first real read
    /// doesn't pay for it. Once per process; the model then stays loaded
    /// (~50–100 MB), which is why this waits for an agent to use the screen.
    static func warmUp() {
        warmLock.lock()
        let first = !warmed
        warmed = true
        warmLock.unlock()
        guard first else { return }
        queue.async {
            let t0 = Date()
            _ = try? recognize(CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64)))
            log("[MCP] OCR model ready in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
        }
    }

    /// Read `frame`, with positions in `space`. The status bar is left out:
    /// it is clock, signal and battery, and OCR turns its icons into noise.
    static func read(_ frame: FrameGrabber.Frame, in space: ScreenSpace) throws -> [Item] {
        let image = CIImage(cvPixelBuffer: frame.pixels)
            .cropped(to: frame.crop)
            .transformed(by: CGAffineTransform(translationX: -frame.crop.minX, y: -frame.crop.minY))
        let observations = try queue.sync { try recognize(image) }
        let w = Double(space.width), h = Double(space.height)
        let statusBar = h > w ? h * 0.045 : 0   // portrait only; landscape apps draw edge to edge
        return observations.compactMap { o in
            guard let text = o.topCandidates(1).first?.string.trimmingCharacters(in: .whitespaces), !text.isEmpty else {
                return nil
            }
            let b = o.boundingBox   // normalized, bottom-left origin
            let box = CGRect(x: b.minX * w, y: (1 - b.maxY) * h, width: b.width * w, height: b.height * h)
            return box.midY < statusBar ? nil : Item(text: text, box: box)
        }
    }

    private static func recognize(_ image: CIImage) throws -> [VNRecognizedTextObservation] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["zh-Hans", "en-US"]
        req.usesLanguageCorrection = true
        try VNImageRequestHandler(ciImage: image, options: [:]).perform([req])
        return req.results ?? []
    }

    // MARK: - Layout

    /// Items grouped into the screen's visual rows, top to bottom, each row left
    /// to right — the shape the model reads a screen in.
    static func rows(_ items: [Item]) -> [[Item]] {
        var rows: [[Item]] = []
        for item in items.sorted(by: { $0.box.midY < $1.box.midY }) {
            if let last = rows.last {
                let mid = last.map(\.box.midY).reduce(0, +) / Double(last.count)
                let tolerance = max(6, min(item.box.height, last[0].box.height) * 0.5)
                if abs(item.box.midY - mid) <= tolerance {
                    rows[rows.count - 1].append(item)
                    continue
                }
            }
            rows.append([item])
        }
        return rows.map { $0.sorted { $0.box.minX < $1.box.minX } }
    }

    /// The listing the tools return: one line per row, `y: text @x · text @x`.
    /// Tap a piece of text at (its x, the row's y).
    static func listing(_ items: [Item], space: ScreenSpace, limit: Int = 150) -> String {
        let rows = rows(items)
        var lines = ["Screen text (\(space.label), tap coordinates). Each line is a row: \"y: text @x · text @x\". Icons and pictures without text don't appear — take a screenshot for those."]
        for row in rows.prefix(limit) {
            let y = Int((row.map(\.box.midY).reduce(0, +) / Double(row.count)).rounded())
            lines.append("\(y): " + row.map { "\($0.text) @\($0.x)" }.joined(separator: " · "))
        }
        if rows.isEmpty { lines.append("(no text found — the screen may be a picture, a video or blank; take a screenshot)") }
        if rows.count > limit { lines.append("… \(rows.count - limit) more rows") }
        return lines.joined(separator: "\n")
    }

    // MARK: - Finding text

    /// Items showing `query`, top to bottom: exact matches if there are any,
    /// otherwise items that contain it. Case and spaces are ignored, since OCR
    /// is loose about both.
    static func find(_ query: String, in items: [Item]) -> [Item] {
        let q = normalize(query)
        guard !q.isEmpty else { return [] }
        let ordered = items.sorted { ($0.box.midY, $0.box.minX) < ($1.box.midY, $1.box.minX) }
        let exact = ordered.filter { normalize($0.text) == q }
        return exact.isEmpty ? ordered.filter { normalize($0.text).contains(q) } : exact
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased().filter { !$0.isWhitespace }
    }
}
