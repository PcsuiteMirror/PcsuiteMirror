import Foundation
import CoreImage
import CoreMedia
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// Keeps the latest decoded frame of the mirror stream, for the MCP server's
/// screenshots.
///
/// The mirror window can't supply one: `AVSampleBufferDisplayLayer` decodes
/// internally and never hands out pixels, and a background stream opened for an
/// agent has no layer at all. So this decodes the same access units a second
/// time with its own VideoToolbox session (hardware decode — cheap next to the
/// window's) and holds on to the newest picture. It has to decode every frame,
/// not just the asked-for one: the stream is mostly P-frames, each only
/// meaningful on top of the one before.
///
/// The phone streams at a steady rate whether or not anything moves (~40–47
/// frames/s measured on a static Settings page, 2026-10-20), so the newest frame
/// is the current screen — and frame arrival says nothing about whether the
/// screen is still changing; `fingerprint` does.
final class FrameGrabber {
    /// One decoded picture plus what it takes to render it.
    struct Frame {
        let pixels: CVPixelBuffer
        /// The visible part of `pixels` (the clean aperture, in Core Image's
        /// bottom-left coordinates) — the encoder pads the coded size to a block
        /// multiple, and the padding must not show up in a screenshot.
        let crop: CGRect
        /// Bumped per decoded frame, so a caller can wait for a newer one.
        let serial: Int
        var size: CGSize { crop.size }
    }

    /// Decode runs here, off the frame pump, so the window's own path is never
    /// held up behind it.
    private let queue = DispatchQueue(label: "tech.xvanturing.grab", qos: .utility)

    // Decoder state (touched only on `queue`).
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private var format: CMVideoFormatDescription?
    private var crop = CGRect.zero
    private var session: VTDecompressionSession?
    private var decodeErrors = 0

    // The newest picture (lock-guarded: read from MCP work threads).
    private let lock = NSLock()
    private var newest: Frame?
    private var serial = 0
    private var videoSize: CGSize?

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    /// Set by `stop()` (lock-guarded): the pump keeps handing frames over until
    /// its stream ends, and from then on they are dropped undecoded.
    private var stopped = false

    /// Called on the frame-pump thread with one access unit, exactly as the
    /// window's `HEVCFeeder` gets it.
    func handle(_ au: Data) {
        lock.lock(); let off = stopped; lock.unlock()
        guard !off else { return }
        queue.async { [self] in decode(au) }
    }

    /// Stop decoding for good (MCP was switched off while the stream runs on).
    func stop() {
        lock.lock(); stopped = true; newest = nil; lock.unlock()
    }

    /// The newest decoded frame, nil until the first one is in.
    func latest() -> Frame? {
        lock.lock(); defer { lock.unlock() }
        return newest
    }

    /// The picture's presentation size, known from the stream's parameter sets —
    /// usually a moment before the first frame decodes.
    var size: CGSize? {
        lock.lock(); defer { lock.unlock() }
        return videoSize
    }

    private func decode(_ au: Data) {
        var vcl: [Data] = []
        var paramsChanged = false
        for nal in HEVCFeeder.splitAnnexB(au) {
            guard let first = nal.first else { continue }
            switch (first >> 1) & 0x3F {   // HEVC nal_unit_type
            case 32: if vps != nal { vps = nal; paramsChanged = true }
            case 33: if sps != nal { sps = nal; paramsChanged = true }
            case 34: if pps != nal { pps = nal; paramsChanged = true }
            // Slice types the spec defines (TRAIL…RASL, BLA…CRA); 10–15 and 22–31
            // are reserved, and a decoder fed one fails the whole picture.
            case 0...9, 16...21: vcl.append(nal)
            default: break
            }
        }
        // New parameter sets (a rotation, a resolution change) need a new decoder.
        if paramsChanged || format == nil { rebuild() }
        guard let format, let session, !vcl.isEmpty,
              let sb = HEVCFeeder.makeSampleBuffer(vcl, format) else { return }
        let crop = self.crop
        // No async flag: the handler runs before this returns, which keeps the
        // queue's order the decode order.
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], infoFlagsOut: nil) {
            [weak self] status, _, image, _, _ in
            guard let self, status == noErr, let image else { return }
            self.lock.lock()
            if !self.stopped {
                self.serial += 1
                self.newest = Frame(pixels: image, crop: crop, serial: self.serial)
            }
            self.lock.unlock()
        }
        if status != noErr {
            decodeErrors += 1
            // A P-frame before the first keyframe can't decode; only worth a line
            // when it keeps happening.
            if decodeErrors == 1 || decodeErrors % 300 == 0 {
                log("frame grabber: decode failed (\(status)), \(decodeErrors) so far")
            }
        }
    }

    private func rebuild() {
        guard let vps, let sps, let pps, let fmt = HEVCFeeder.makeFormat(vps: vps, sps: sps, pps: pps) else { return }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = fmt
        let aperture = CMVideoFormatDescriptionGetCleanAperture(fmt, originIsAtTopLeft: false)
        let dims = CMVideoFormatDescriptionGetDimensions(fmt)
        crop = aperture.width > 0 && aperture.height > 0
            ? aperture.integral
            : CGRect(x: 0, y: 0, width: Int(dims.width), height: Int(dims.height))
        // The decoder's native output (biplanar YCbCr); Core Image converts when a
        // screenshot is taken, rather than every frame paying for a BGRA copy.
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()]
        var s: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt,
                                                  decoderSpecification: nil,
                                                  imageBufferAttributes: attrs as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &s)
        guard status == noErr, let s else {
            log("frame grabber: can't create a decoder (\(status))")
            return
        }
        session = s
        lock.lock(); videoSize = crop.size; lock.unlock()
        log("frame grabber: decoding \(Int(crop.width))×\(Int(crop.height))")
    }

    // MARK: - Fingerprint

    /// A coarse fingerprint of the picture: the luma at a 24×48 grid, read
    /// straight from the decoder's buffer (microseconds; nothing is rendered).
    /// Two frames of a screen at rest differ by well under one level on average;
    /// a page sliding in or a list scrolling, by far more. nil for a buffer that
    /// isn't 8-bit biplanar YCbCr — the decoder's usual output.
    static func fingerprint(_ frame: Frame) -> [UInt8]? {
        let pb = frame.pixels
        let format = CVPixelBufferGetPixelFormatType(pb)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return nil }
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let cols = 24, rows = 48
        var out = [UInt8](repeating: 0, count: cols * rows)
        for r in 0..<rows {
            let y = (2 * r + 1) * h / (2 * rows)
            for c in 0..<cols {
                out[r * cols + c] = base[y * stride + (2 * c + 1) * w / (2 * cols)]
            }
        }
        return out
    }

    /// Mean absolute difference of two fingerprints, in luma levels.
    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        var sum = 0
        for i in a.indices { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(a.count)
    }

    // MARK: - Rendering

    private static let context = CIContext(options: [.cacheIntermediates: false])

    enum ImageFormat: String {
        case jpeg, png
        var mime: String { self == .jpeg ? "image/jpeg" : "image/png" }
        var type: UTType { self == .jpeg ? .jpeg : .png }
    }

    /// `frame`, scaled to `size` and encoded.
    static func render(_ frame: Frame, size: CGSize, as format: ImageFormat) -> Data? {
        let src = CIImage(cvPixelBuffer: frame.pixels)
            .cropped(to: frame.crop)
            .transformed(by: CGAffineTransform(translationX: -frame.crop.minX, y: -frame.crop.minY))
        let sy = size.height / frame.crop.height
        let sx = size.width / frame.crop.width
        // Lanczos keeps small text legible at screenshot size, which bilinear blurs.
        let scaled = src.applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: sy,
            kCIInputAspectRatioKey: sx / sy,
        ])
        let rect = CGRect(origin: .zero, size: size)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = context.createCGImage(scaled, from: rect, format: .RGBA8, colorSpace: space) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, format.type.identifier as CFString, 1, nil) else { return nil }
        let props: [CFString: Any] = format == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.8] : [:]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
