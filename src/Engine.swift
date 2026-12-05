// Engine.swift — repair pipeline (Swift port of photo_repair.py). No Python needed:
// image decoding/encoding uses ImageIO + CoreGraphics; the bit-level work runs in the bundled `jfix` helper.
import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

enum RepairStatus: String {
    case repaired, partial, ok, failed, error, unsupported, skipped
}

struct RepairResult {
    var status: RepairStatus
    var message: String
    var output: URL? = nil
    var missingPct: Double? = nil
    var mismatchPct: Double? = nil     // share of the photo that still differs from the camera's preview (nil: not checked)
    var colorFixedPct: Double = 0      // share whose colour/brightness drift was corrected
    var spots: Int? = nil
    var damageMap: CGImage? = nil      // red where data was lost, already rotated like the photo
    var pixelSize: String? = nil
    var seconds: Double = 0
}

enum ConflictPolicy: String, CaseIterable, Identifiable {
    case number, replace, skip
    var id: String { rawValue }
    var label: String {
        switch self { case .number: return "Keep both (add a number)"; case .replace: return "Replace it"; case .skip: return "Skip the photo" }
    }
}

struct RepairOptions {
    var suffix = ""                 // added before the extension, e.g. " (repaired)"
    var conflict = ConflictPolicy.number
    var copyUndamaged = false
    var keepDates = true
    var wantMap = true
    var deepCheck = ProcessInfo.processInfo.environment["PHOTOREPAIR_DEEPCHECK"] != "0"   // also check clean-decoding photos for hidden colour shifts
}

let jpegExtensions: Set<String> = ["jpg", "jpeg", "jpe"]

enum Engine {
    // MARK: helper executable
    static var helperURL: URL {
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/jfix"),
            exe.deletingLastPathComponent().appendingPathComponent("jfix"),
            exe.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Helpers/jfix"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) } ?? candidates[0]
    }

    struct EngineOutput { var code: Int32; var kv: [String: String]; var log: String }

    static func run(_ args: [String]) throws -> EngineOutput {
        let p = Process()
        p.executableURL = helperURL
        p.qualityOfService = .utility        // efficiency cores first: cooler and quieter, the UI stays smooth
        p.arguments = args
        let out = Pipe()
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("jfix-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: logURL)
        p.standardOutput = out
        p.standardError = logHandle
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        try? logHandle.close()
        let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: logURL)
        var kv: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if let eq = line.firstIndex(of: "=") {
                kv[String(line[..<eq])] = String(line[line.index(after: eq)...])
            }
        }
        return EngineOutput(code: p.terminationStatus, kv: kv, log: log)
    }

    // MARK: JPEG structure helpers
    static func u16be(_ d: [UInt8], _ i: Int) -> Int { Int(d[i]) << 8 | Int(d[i + 1]) }
    static func rd16(_ d: [UInt8], _ i: Int, _ le: Bool) -> Int { le ? Int(d[i]) | Int(d[i + 1]) << 8 : u16be(d, i) }
    static func rd32(_ d: [UInt8], _ i: Int, _ le: Bool) -> Int {
        le ? Int(d[i]) | Int(d[i + 1]) << 8 | Int(d[i + 2]) << 16 | Int(d[i + 3]) << 24
           : Int(d[i]) << 24 | Int(d[i + 1]) << 16 | Int(d[i + 2]) << 8 | Int(d[i + 3])
    }
    static func wr32(_ d: inout [UInt8], _ i: Int, _ v: Int, _ le: Bool) {
        let b = [UInt8(v & 255), UInt8(v >> 8 & 255), UInt8(v >> 16 & 255), UInt8(v >> 24 & 255)]
        for k in 0..<4 { d[i + k] = le ? b[k] : b[3 - k] }
    }

    /// (marker, offset, length) of header segments up to and including SOS.
    static func segments(_ d: [UInt8]) -> [(Int, Int, Int)] {
        var out: [(Int, Int, Int)] = []
        var i = 2
        while i + 4 <= d.count && d[i] == 0xFF {
            let m = Int(d[i + 1])
            if m == 0xFF { i += 1; continue }
            let L = u16be(d, i + 2)
            out.append((m, i, L))
            if m == 0xDA { break }
            i += 2 + L
        }
        return out
    }

    static func quantDC(_ d: [UInt8]) -> [Int] {
        var q: [Int: Int] = [:]
        var comps: [Int] = []
        for (m, i, L) in segments(d) {
            let s = i + 4, e = min(d.count, i + 2 + L)
            if m == 0xDB {
                var p = s
                while p < e {
                    let pq = Int(d[p]) >> 4, tq = Int(d[p]) & 15
                    q[tq] = pq == 0 ? Int(d[p + 1]) : u16be(d, p + 1)
                    p += pq == 0 ? 65 : 129
                }
            } else if (0xC0...0xCF).contains(m) && ![0xC4, 0xC8, 0xCC].contains(m) {
                let n = Int(d[s + 5])
                comps = (0..<n).map { Int(d[s + 8 + 3 * $0]) }
            }
        }
        return comps.map { max(1, q[$0] ?? 1) }
    }

    struct MPF { var base: Int; var le: Bool; var entries: Int; var count: Int }

    static func findMPF(_ d: [UInt8]) -> MPF? {
        for (m, i, _) in segments(d) where m == 0xE2 && i + 8 < d.count && Array(d[(i + 4)..<(i + 8)]) == [0x4D, 0x50, 0x46, 0x00] {
            let base = i + 8
            let le = d[base] == 0x49
            let ifd = rd32(d, base + 4, le)
            guard base + ifd + 2 < d.count else { return nil }
            let n = rd16(d, base + ifd, le)
            for k in 0..<n {
                let e = base + ifd + 2 + 12 * k
                guard e + 12 <= d.count else { return nil }
                if rd16(d, e, le) == 0xB002 {
                    return MPF(base: base, le: le, entries: base + rd32(d, e + 8, le), count: rd32(d, e + 4, le) / 16)
                }
            }
        }
        return nil
    }

    static func mpfImages(_ d: [UInt8]) -> [(offset: Int, size: Int)] {
        guard let mp = findMPF(d) else { return [] }
        var out: [(Int, Int)] = []
        for j in 0..<mp.count {
            let p = mp.entries + 16 * j
            guard p + 12 <= d.count else { break }
            let size = rd32(d, p + 4, mp.le), off = rd32(d, p + 8, mp.le)
            out.append((j == 0 ? 0 : mp.base + off, size))
        }
        return out
    }

    static func exifThumbnail(_ d: [UInt8]) -> [UInt8]? {
        for (m, i, L) in segments(d) where m == 0xE1 {
            let t = i + 10
            guard t + 8 < d.count, Array(d[(i + 4)..<(i + 10)]) == Array("Exif\0\0".utf8) else { continue }
            let le = d[t] == 0x49
            let ifd0 = rd32(d, t + 4, le)
            guard t + ifd0 + 2 < d.count else { return nil }
            let n0 = rd16(d, t + ifd0, le)
            let nextAt = t + ifd0 + 2 + 12 * n0
            guard nextAt + 4 <= d.count else { return nil }
            let ifd1 = rd32(d, nextAt, le)
            guard ifd1 > 0, t + ifd1 + 2 < d.count else { return nil }
            var off = 0, len = 0
            for k in 0..<rd16(d, t + ifd1, le) {
                let e = t + ifd1 + 2 + 12 * k
                guard e + 12 <= d.count else { break }
                let tag = rd16(d, e, le)
                if tag == 0x201 { off = rd32(d, e + 8, le) }
                if tag == 0x202 { len = rd32(d, e + 8, le) }
            }
            let s = t + off
            if off > 0, len > 0, s + len <= min(d.count, i + 2 + L), d[s] == 0xFF, d[s + 1] == 0xD8 {
                return Array(d[s..<(s + len)])
            }
        }
        return nil
    }

    // MARK: pixels
    struct Planes { var w: Int; var h: Int; var p: [[Float]] } // Y, Cb, Cr

    /// Decode with the engine's own decoder, which keeps going past damage (ImageIO stops and leaves gray).
    static func decodePlanes(file: URL, tmp: URL) -> (Planes, [String: String])? {
        let out = tmp.appendingPathComponent("planes.bin")
        guard let r = try? run(["planes", file.path, out.path]), r.code == 0,
              let d = try? Data(contentsOf: out), d.count > 16 else { return nil }
        let b = [UInt8](d)
        let w = rd32(b, 4, true), h = rd32(b, 8, true), n = rd32(b, 12, true)
        guard w > 0, h > 0, n >= 1, b.count >= 16 + w * h * n else { return nil }
        var p: [[Float]] = []
        for c in 0..<3 {
            let o = 16 + min(c, n - 1) * w * h
            p.append(n == 1 && c > 0 ? [Float](repeating: 128, count: w * h) : b[o..<(o + w * h)].map { Float($0) })
        }
        return (Planes(w: w, h: h, p: p), r.kv)
    }

    static func decodeYCbCr(_ jpeg: [UInt8]) -> Planes? {
        guard let src = CGImageSourceCreateWithData(Data(jpeg) as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let w = img.width, h = img.height
        let cs = (img.colorSpace?.model == .rgb ? img.colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        var Y = [Float](repeating: 0, count: w * h), Cb = Y, Cr = Y
        for i in 0..<(w * h) {
            let r = Float(buf[4 * i]), g = Float(buf[4 * i + 1]), b = Float(buf[4 * i + 2])
            Y[i] = 0.299 * r + 0.587 * g + 0.114 * b
            Cb[i] = 128 - 0.168736 * r - 0.331264 * g + 0.5 * b
            Cr[i] = 128 + 0.5 * r - 0.418688 * g - 0.081312 * b
        }
        return Planes(w: w, h: h, p: [Y, Cb, Cr])
    }

    /// The preview can itself be damaged: after the bad spot every pixel carries a constant
    /// brightness/colour shift. Measure it across MCU rows near the reported error and undo it.
    static func fixPreviewGlitch(_ pl: inout Planes, _ kv: [String: String]) -> Bool {
        let mh = Int(kv["MCU_H"] ?? "8") ?? 8, mx = max(1, Int(kv["MCU_X"] ?? "1") ?? 1)
        guard let err = Int(kv["FIRST_ERROR_MCU"] ?? "-1"), err >= 0 else { return false }
        let W = pl.w, H = pl.h
        let row = min(err / mx, H / mh - 2)
        var best: Float = 0, bestE: [Float]? = nil, bestY = 0
        func median(_ v: [Float]) -> Float { let s = v.sorted(); return s[s.count / 2] }
        for r in max(1, row - 16)...max(1, row) {
            let y = r * mh
            if y + mh >= H || y < 1 { continue }
            var E: [Float] = []
            for c in 0..<3 {
                var v: [Float] = []
                v.reserveCapacity(W / 2)
                for x in stride(from: 0, to: W, by: 2) { v.append(pl.p[c][(y + mh) * W + x] - pl.p[c][(y - 1) * W + x]) }
                E.append(median(v).rounded())
            }
            let mag = E.reduce(0) { $0 + abs($1) }
            if mag > best { best = mag; bestE = E; bestY = y }
        }
        guard let E = bestE, best >= 6 else { return false }
        for c in 0..<3 {
            for i in (bestY * W)..<(W * H) { pl.p[c][i] = min(255, max(0, pl.p[c][i] - E[c])) }
        }
        return true
    }

    /// Area-averaging (box) resize of one plane.
    static func boxResize(_ src: [Float], _ w: Int, _ h: Int, _ nw: Int, _ nh: Int) -> [Float] {
        func weights(_ n: Int, _ nn: Int) -> [[(Int, Float)]] {
            let scale = Double(n) / Double(nn)
            return (0..<nn).map { o in
                let a = Double(o) * scale, b = Double(o + 1) * scale
                var ws: [(Int, Float)] = []
                var i = Int(a)
                while Double(i) < b && i < n {
                    let lo = max(a, Double(i)), hi = min(b, Double(i + 1))
                    if hi > lo { ws.append((i, Float((hi - lo) / scale))) }
                    i += 1
                }
                return ws
            }
        }
        // upscaling (small thumbnails): linear interpolation is far more faithful than repeating pixels
        func linear(_ n: Int, _ nn: Int) -> [[(Int, Float)]] {
            let scale = Double(n) / Double(nn)
            return (0..<nn).map { o in
                let x = max(0, min(Double(n - 1), (Double(o) + 0.5) * scale - 0.5))
                let i = Int(x), f = Float(x - Double(i))
                return i + 1 < n ? [(i, 1 - f), (i + 1, f)] : [(i, Float(1))]
            }
        }
        let wx = nw > w ? linear(w, nw) : weights(w, nw), wy = nh > h ? linear(h, nh) : weights(h, nh)
        var tmp = [Float](repeating: 0, count: nw * h)
        for y in 0..<h { let row = y * w
            for x in 0..<nw { var s: Float = 0; for (i, k) in wx[x] { s += src[row + i] * k }; tmp[y * nw + x] = s } }
        var out = [Float](repeating: 0, count: nw * nh)
        for y in 0..<nh { for (i, k) in wy[y] { let r = i * nw; for x in 0..<nw { out[y * nw + x] += tmp[r + x] * k } } }
        return out
    }

    static func writeReference(_ d: [UInt8], _ info: [String: String], _ pl: Planes, to url: URL) throws {
        let ncomp = Int(info["COMPONENTS"] ?? "3") ?? 3
        let qs = quantDC(d)
        var out = Data("JREF".utf8)
        func put32(_ v: Int32) { var x = v.littleEndian; out.append(Data(bytes: &x, count: 4)) }
        put32(Int32(ncomp))
        for c in 0..<ncomp {
            let parts = (info["COMP\(c)"] ?? "").split(separator: ",").compactMap { Int($0) }
            guard parts.count == 4 else { throw NSError(domain: "PhotoRepair", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unexpected image layout"]) }
            let rw = parts[2], rh = parts[3]
            let plane = boxResize(pl.p[min(c, 2)], pl.w, pl.h, rw, rh)
            let q0 = Float(c < qs.count ? qs[c] : 1)
            put32(Int32(rw)); put32(Int32(rh))
            var vals = [Int16](repeating: 0, count: rw * rh)
            for i in 0..<(rw * rh) { vals[i] = Int16(max(-32768, min(32767, (8 * (plane[i] - 128) / q0).rounded()))) }
            vals.withUnsafeBufferPointer { out.append(Data(buffer: $0)) }
        }
        try out.write(to: url)
    }

    // MARK: images for UI / preview regeneration
    static func thumbnail(_ source: CGImageSource, maxPixel: Int, transform: Bool) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: transform,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    static func thumbnail(url: URL, maxPixel: Int = 1200) -> CGImage? {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(s, maxPixel: maxPixel, transform: true)
    }

    static func encodeJPEG(_ img: CGImage, quality: Double) -> [UInt8]? {
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return [UInt8](data as Data)
    }

    static func regeneratePreview(from main: [UInt8], width: Int, height: Int) -> [UInt8]? {
        guard let s = CGImageSourceCreateWithData(Data(main) as CFData, nil),
              let t = thumbnail(s, maxPixel: max(width, height) * 2, transform: false) else { return nil }
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(t, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let img = ctx.makeImage() else { return nil }
        return encodeJPEG(img, quality: 0.92)
    }

    /// Re-attach the preview after the repaired main image and fix the MPF pointers.
    static func assemble(_ main: [UInt8], preview: [UInt8]?) -> [UInt8] {
        var m = main
        guard let mp = findMPF(m), let preview = preview else { return m }
        let pad = (512 - m.count % 512) % 512
        let mainLen = m.count + pad
        if mp.count >= 1 { wr32(&m, mp.entries + 4, mainLen, mp.le) }
        if mp.count >= 2 {
            wr32(&m, mp.entries + 16 + 4, preview.count, mp.le)
            wr32(&m, mp.entries + 16 + 8, mainLen - mp.base, mp.le)
        }
        if mp.count > 2 { for j in 2..<mp.count { wr32(&m, mp.entries + 16 * j + 4, 0, mp.le); wr32(&m, mp.entries + 16 * j + 8, 0, mp.le) } }
        return m + [UInt8](repeating: 0xFF, count: pad) + preview
    }

    // MARK: main entry
    static let unsupportedText: [String: String] = [
        "not_a_jpeg": "This isn't a JPEG file (or its start is destroyed).",
        "broken_header": "The file's header is damaged, so the image layout can't be read.",
        "truncated_header": "The file is cut off before the image data starts.",
        "progressive_jpeg": "Progressive JPEGs aren't supported yet.",
        "restart_markers": "This camera's JPEG layout (restart markers) isn't supported yet.",
        "not_8bit": "Only 8-bit JPEGs are supported.",
        "no_image_data": "No image data was found in this file.",
    ]

    static func repair(source: URL, outDir: URL, options: RepairOptions = RepairOptions(), progress: (String) -> Void = { _ in }) -> RepairResult {
        let t0 = Date()
        var r: RepairResult
        do {
            let head = (try? FileHandle(forReadingFrom: source)).map { h -> [UInt8] in defer { try? h.close() }; return [UInt8](h.readData(ofLength: 16)) } ?? []
            switch kind(of: source, head: head) {
            case .raw: r = try rescueRAW(source: source, outDir: outDir, opts: options, progress: progress)
            case .other: r = try salvage(source: source, outDir: outDir, opts: options, progress: progress)
            case .jpeg:
                r = try repairThrowing(source: source, outDir: outDir, opts: options, progress: progress)
                // layouts the bit-level engine doesn't handle (progressive, restart markers, destroyed start…)
                if r.status == .unsupported {
                    let s = try salvage(source: source, outDir: outDir, opts: options, progress: progress, reason: r.message)
                    if s.status != .failed { r = s }
                }
            }
        }
        catch { r = RepairResult(status: .error, message: "Something went wrong: \(error.localizedDescription)") }
        r.seconds = Date().timeIntervalSince(t0)
        return r
    }

    /// Where the output goes, honouring the naming suffix and the conflict policy. nil = skip.
    static func destination(for source: URL, in outDir: URL, opts: RepairOptions) -> URL? {
        let fm = FileManager.default
        let name = source.lastPathComponent as NSString
        let base = name.deletingPathExtension + opts.suffix, ext = name.pathExtension
        func url(_ b: String) -> URL { outDir.appendingPathComponent(ext.isEmpty ? b : "\(b).\(ext)") }
        var dest = url(base)
        if fm.fileExists(atPath: dest.path) {
            switch opts.conflict {
            case .skip: return nil
            case .replace: break
            case .number:
                var n = 1
                while fm.fileExists(atPath: dest.path) { dest = url("\(base) (\(n))"); n += 1 }
            }
        }
        return dest
    }

    static func write(_ bytes: [UInt8], to dest: URL, from source: URL, opts: RepairOptions) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: dest, options: .atomic)
        if opts.keepDates, let attrs = try? fm.attributesOfItem(atPath: source.path) {
            var keep: [FileAttributeKey: Any] = [:]
            if let m = attrs[.modificationDate] { keep[.modificationDate] = m }
            if let c = attrs[.creationDate] { keep[.creationDate] = c }
            try? fm.setAttributes(keep, ofItemAtPath: dest.path)
        }
    }

    static func orientation(of url: URL) -> Int {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] else { return 1 }
        return (p[kCGImagePropertyOrientation] as? Int) ?? 1
    }

    /// Turn the engine's coverage map (P5 PGM, 0 = lost) into a red overlay, rotated like the photo.
    static func readPGM(_ url: URL) -> (w: Int, h: Int, px: [UInt8])? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        let b = [UInt8](d)
        var fields: [Int] = [], i = 2, cur = ""
        while i < b.count && fields.count < 3 {
            let c = b[i]; i += 1
            if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { if !cur.isEmpty { fields.append(Int(cur) ?? 0); cur = "" } }
            else { cur.append(Character(UnicodeScalar(c))) }
        }
        guard fields.count == 3, i + fields[0] * fields[1] <= b.count else { return nil }
        return (fields[0], fields[1], Array(b[i..<(i + fields[0] * fields[1])]))
    }

    /// One map for the viewer: 0 = lost (engine) or smoothed over (recolor), 128 = still differs from the preview.
    static func mergeMaps(lost: URL, recolor: URL, to out: URL) -> Bool {
        guard let r = readPGM(recolor) else { return false }
        var px = r.px.map { $0 == 64 ? UInt8(0) : $0 }
        if let l = readPGM(lost), l.w == r.w, l.h == r.h { for k in 0..<px.count where l.px[k] == 0 { px[k] = 0 } }
        var d = Data("P5 \(r.w) \(r.h) 255\n".utf8); d.append(contentsOf: px)
        return (try? d.write(to: out)) != nil
    }

    static func damageOverlay(pgm url: URL, orientation o: Int) -> CGImage? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        let b = [UInt8](d)
        var fields: [Int] = [], i = 2, cur = ""
        while i < b.count && fields.count < 3 {
            let c = b[i]; i += 1
            if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { if !cur.isEmpty { fields.append(Int(cur) ?? 0); cur = "" } }
            else { cur.append(Character(UnicodeScalar(c))) }
        }
        guard fields.count == 3, i + fields[0] * fields[1] <= b.count else { return nil }
        let W = fields[0], H = fields[1]
        let swap = o >= 5
        let dw = swap ? H : W, dh = swap ? W : H
        var px = [UInt8](repeating: 0, count: dw * dh * 4)
        for y in 0..<dh {
            for x in 0..<dw {
                var sx = x, sy = y
                switch o {
                case 2: sx = W - 1 - x
                case 3: sx = W - 1 - x; sy = H - 1 - y
                case 4: sy = H - 1 - y
                case 5: sx = y; sy = x
                case 6: sx = y; sy = H - 1 - x
                case 7: sx = W - 1 - y; sy = H - 1 - x
                case 8: sx = W - 1 - y; sy = x
                default: break
                }
                let v = b[i + sy * W + sx]
                if v == 0 {                       // lost and filled in
                    let k = (y * dw + x) * 4
                    px[k] = 255; px[k + 1] = 45; px[k + 2] = 85; px[k + 3] = 255
                } else if v == 128 {              // still differs from the camera's preview
                    let k = (y * dw + x) * 4
                    px[k] = 255; px[k + 1] = 159; px[k + 2] = 10; px[k + 3] = 255
                }
            }
        }
        guard let ctx = CGContext(data: &px, width: dw, height: dh, bitsPerComponent: 8, bytesPerRow: dw * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        return ctx.makeImage()
    }

    // MARK: finding embedded images without trusting (possibly damaged) pointers

    /// The large embedded preview: via the MPF index, or by scanning for an embedded Exif JPEG after the main image.
    static func findPreview(_ d: [UInt8], sos: Int) -> (bytes: [UInt8], offset: Int, viaMPF: Bool)? {
        let imgs = mpfImages(d)
        if imgs.count >= 2 {
            let (off, size) = imgs[1]
            if off > sos, off + 2 < d.count, d[off] == 0xFF, d[off + 1] == 0xD8 {
                let end = size > 0 ? min(d.count, off + size) : d.count
                return (Array(d[off..<end]), off, true)
            }
        }
        // scan backwards for FF D8 FF E1 ?? ?? 'Exif'
        var i = d.count - 12
        while i > sos {
            if d[i] == 0xFF && d[i + 1] == 0xD8 && d[i + 2] == 0xFF && d[i + 3] == 0xE1 &&
               d[i + 6] == 0x45 && d[i + 7] == 0x78 && d[i + 8] == 0x69 && d[i + 9] == 0x66 {
                let b = Array(d[i...])
                if let s = CGImageSourceCreateWithData(Data(b) as CFData, nil), CGImageSourceGetCount(s) > 0,
                   let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any],
                   let w = p[kCGImagePropertyPixelWidth] as? Int, w >= 320 {
                    return (b, i, false)
                }
            }
            i -= 1
        }
        return nil
    }

    /// The small EXIF thumbnail: scan the first APP1 segment for a JPEG that actually decodes.
    static func findThumbnail(_ d: [UInt8]) -> [UInt8]? {
        if let t = exifThumbnail(d) { return t }
        guard d.count > 6 else { return nil }
        let end = min(d.count, 4 + u16be(d, 4))
        var best: [UInt8]? = nil
        var i = 4
        while i < end - 3 {
            if d[i] == 0xFF && d[i + 1] == 0xD8 && d[i + 2] == 0xFF {
                var e = i + 3
                while e < end - 1 && !(d[e] == 0xFF && d[e + 1] == 0xD9) { e += 1 }
                let cand = Array(d[i..<min(end, e + 2)])
                if let s = CGImageSourceCreateWithData(Data(cand) as CFData, nil), let img = CGImageSourceCreateImageAtIndex(s, 0, nil), img.width >= 64 {
                    best = cand
                }
            }
            i += 1
        }
        return best
    }

    /// Thumbnails are often letterboxed (e.g. 160×120 holding a 3:2 photo): keep only the photo area.
    static func cropToAspect(_ pl: Planes, width W: Int, height H: Int) -> Planes {
        guard W > 0, H > 0 else { return pl }
        let ch = Int((Double(pl.w) * Double(H) / Double(W)).rounded())
        guard ch < pl.h - 1, ch > 8 else { return pl }
        let top = (pl.h - ch) / 2
        var out = pl
        out.h = ch
        out.p = pl.p.map { Array($0[(top * pl.w)..<((top + ch) * pl.w)]) }
        return out
    }

    // MARK: donor header (for files whose header tables are destroyed)

    /// Byte range of the table segments (DQT/DHT/SOF/DRI/SOS) between the APP segments and the image data.
    static func tableRegion(_ d: [UInt8]) -> (start: Int, end: Int, layout: [Int])? {
        var start = -1, layout: [Int] = []
        var i = 2
        while i + 4 <= d.count && d[i] == 0xFF {
            let m = Int(d[i + 1]); let L = u16be(d, i + 2)
            if !(0xE0...0xEF).contains(m) && m != 0xFE && start < 0 { start = i }
            if start >= 0 { layout.append(L) }
            if m == 0xDA { return start >= 0 ? (start, i + 2 + L, layout) : nil }
            i += 2 + L
        }
        return nil
    }

    /// Find a healthy photo in the same folder with the same table layout whose tables differ least from the damaged ones.
    static func findDonor(for source: URL, damaged d: [UInt8]) -> (URL, [UInt8])? {
        guard let bad = tableRegion(d) else { return nil }
        let dir = source.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        let me = source.lastPathComponent
        let candidates = names.filter { jpegExtensions.contains(($0 as NSString).pathExtension.lowercased()) && $0 != me }
            .sorted { abs($0.compare(me).rawValue) < abs($1.compare(me).rawValue) || $0 < $1 }
        var best: (URL, [UInt8], Int)? = nil
        var tried = 0
        for name in candidates where tried < 60 {
            let u = dir.appendingPathComponent(name)
            guard let h = FileManager.default.contents(atPath: u.path).map({ [UInt8]($0.prefix(262144)) }),
                  let r = tableRegion(h), r.layout == bad.layout, r.end - r.start == bad.end - bad.start else { continue }
            tried += 1
            guard let ok = try? run(["info", u.path]), ok.code == 0 else { continue }
            let donorTables = Array(h[r.start..<r.end])
            var dist = 0
            for k in 0..<donorTables.count { dist += (donorTables[k] ^ d[bad.start + k]).nonzeroBitCount }
            if best == nil || dist < best!.2 { best = (u, donorTables, dist) }
            if dist == 0 { break }
        }
        guard let b = best else { return nil }
        return (b.0, Array(d[0..<bad.start]) + b.1 + Array(d[bad.end...]))
    }

    /// The very start of the file is destroyed (SOI/EXIF wiped). The table segments usually survive further in:
    /// find a consistent DQT…SOS chain and put a fresh start in front of it, or borrow a sibling's tables.
    static func rebuildStart(_ d: [UInt8], source: URL) -> (bytes: [UInt8], note: String)? {
        let limit = min(d.count - 4, 1 << 20)
        func chainEnd(from i0: Int) -> Int? {
            var i = i0, n = 0
            while i + 4 < d.count && n < 32 {
                guard d[i] == 0xFF else { return nil }
                let m = Int(d[i + 1]); let L = u16be(d, i + 2)
                guard [0xDB, 0xC4, 0xC0, 0xC1, 0xC2, 0xDD, 0xDA].contains(m) || (0xE0...0xEF).contains(m), L >= 4 else { return nil }
                if m == 0xDA { return i + 2 + L }
                i += 2 + L; n += 1
            }
            return nil
        }
        // several table chains can survive (the EXIF thumbnail has its own): keep the one describing the largest image
        func frameSize(from i0: Int) -> Int {
            var i = i0
            while i + 9 < d.count && d[i] == 0xFF {
                let m = Int(d[i + 1]); let L = u16be(d, i + 2)
                if m == 0xC0 || m == 0xC1 || m == 0xC2 { return u16be(d, i + 5) * u16be(d, i + 7) }
                if m == 0xDA { return 0 }
                i += 2 + L
            }
            return 0
        }
        var bestStart = -1, bestPixels = 0
        var i = 2
        while i < limit {
            if d[i] == 0xFF && d[i + 1] == 0xDB, chainEnd(from: i) != nil {
                let px = frameSize(from: i)
                if px > bestPixels { bestPixels = px; bestStart = i }
            }
            i += 1
        }
        if bestStart > 0 && bestPixels >= 640 * 480 {
            return ([0xFF, 0xD8] + Array(d[bestStart...]), "The start of the file was destroyed; it was rebuilt around the surviving image tables.")
        }
        // tables gone too: find the scan start (SOS with the usual 3-component layout) and use a sibling's tables
        var sosEnd = -1
        i = 2
        while i < limit - 14 {
            if d[i] == 0xFF && d[i + 1] == 0xDA && d[i + 2] == 0 && (d[i + 3] == 12 || d[i + 3] == 8) {
                let L = Int(d[i + 3]); let e = i + 2 + L
                if d[e - 3] == 0 && d[e - 2] == 63 && d[e - 1] == 0 { sosEnd = e; break }
            }
            i += 1
        }
        guard sosEnd > 0 else { return nil }
        let dir = source.deletingLastPathComponent()
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { jpegExtensions.contains(($0 as NSString).pathExtension.lowercased()) && $0 != source.lastPathComponent }
            .sorted { abs($0.compare(source.lastPathComponent).rawValue) < abs($1.compare(source.lastPathComponent).rawValue) || $0 < $1 }
        for name in names.prefix(40) {
            let u = dir.appendingPathComponent(name)
            guard let h = FileManager.default.contents(atPath: u.path).map({ [UInt8]($0.prefix(262144)) }), let r = tableRegion(h),
                  let ok = try? run(["info", u.path]), ok.code == 0 else { continue }
            return ([0xFF, 0xD8] + Array(h[r.start..<r.end]) + Array(d[sosEnd...]),
                    "The start of the file was destroyed; it was rebuilt using the tables of \(name) from the same folder.")
        }
        return nil
    }

    // MARK: the repair pipeline

    static func repairThrowing(source: URL, outDir: URL, opts: RepairOptions, progress: (String) -> Void) throws -> RepairResult {
        let fm = FileManager.default
        guard let plannedDest = destination(for: source, in: outDir, opts: opts) else {
            return RepairResult(status: .skipped, message: "Skipped: a file with this name is already in the output folder.")
        }
        let tmp = fm.temporaryDirectory.appendingPathComponent("photorepair-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        progress("Reading file")
        var d = [UInt8](try Data(contentsOf: source))
        var work = source                       // the file the engine reads (a rebuilt copy if the header was replaced)
        var notes: [String] = []
        var info = try run(["info", work.path])
        let headerProblems: Set<String> = ["missing_huffman_table", "bad_huffman_table", "broken_header", "bad_components",
                                           "no_image_data", "unusual_jpeg_type", "not_8bit", "non_interleaved_scan", "truncated_header"]
        if info.code == 3, ["not_a_jpeg", "broken_header"].contains(info.kv["UNSUPPORTED"] ?? ""), let rebuilt = rebuildStart(d, source: source) {
            progress("Rebuilding the start of the file")
            let f = tmp.appendingPathComponent("rebuilt-start.jpg")
            try Data(rebuilt.bytes).write(to: f)
            let i2 = try run(["info", f.path])
            if i2.code == 0 { d = rebuilt.bytes; work = f; info = i2; notes.append(rebuilt.note) }
        }
        if info.code == 3, headerProblems.contains(info.kv["UNSUPPORTED"] ?? "") {
            progress("Rebuilding damaged header")
            if let (donor, rebuilt) = findDonor(for: source, damaged: d) {
                let f = tmp.appendingPathComponent("rebuilt.jpg")
                try Data(rebuilt).write(to: f)
                let i2 = try run(["info", f.path])
                if i2.code == 0 {
                    d = rebuilt; work = f; info = i2
                    notes.append("Rebuilt the damaged file header using \(donor.lastPathComponent) from the same folder.")
                }
            }
        }
        if info.code == 3 {
            let r = info.kv["UNSUPPORTED"] ?? "unknown"
            var msg = unsupportedText[r] ?? "Unsupported JPEG layout (\(r))."
            if headerProblems.contains(r) { msg = "The file's header is damaged and no healthy photo from the same camera was found in its folder to rebuild it." }
            return RepairResult(status: .unsupported, message: msg)
        }
        guard info.code == 0, let sos = Int(info.kv["SOS"] ?? "") else {
            return RepairResult(status: .error, message: "Couldn't read this file.")
        }
        let headerHealed = (Int(info.kv["HEADER_FIXED"] ?? "0") ?? 0) > 0 || work != source
        if (Int(info.kv["HEADER_FIXED"] ?? "0") ?? 0) > 0 { notes.append("Fixed damaged markers in the file header.") }
        let pixelSize = "\(info.kv["WIDTH"] ?? "?") × \(info.kv["HEIGHT"] ?? "?")"
        let W = Int(info.kv["WIDTH"] ?? "0") ?? 0, H = Int(info.kv["HEIGHT"] ?? "0") ?? 0

        // main image end + embedded preview (found even if its pointer is damaged)
        let found = findPreview(d, sos: sos)
        let mainEnd = found?.offset ?? d.count
        var scanEnd = mainEnd
        var k = mainEnd - 2
        var sawEOI = false
        while k > sos { if d[k] == 0xFF && d[k + 1] == 0xD9 { scanEnd = k; sawEOI = true; break }; k -= 1 }
        if !sawEOI { notes.append("The file was cut off; the missing end of the photo was rebuilt.") }

        progress("Checking image data")
        let mainFile = tmp.appendingPathComponent("main.jpg")
        try Data(d[0..<min(d.count, scanEnd + 2)]).write(to: mainFile)
        let chk = try run(["check", mainFile.path])
        // Data that decodes cleanly can still carry damage that shifts colours without breaking anything;
        // the deep check compares such photos with their preview too.
        let scanClean = chk.kv["FIRST_ERROR_MCU"] == "-1" && !headerHealed
        func noDamage() throws -> RepairResult {
            if opts.copyUndamaged {
                try write(d, to: plannedDest, from: source, opts: opts)
                return RepairResult(status: .ok, message: "No damage found — copied unchanged.", output: plannedDest, pixelSize: pixelSize)
            }
            return RepairResult(status: .ok, message: "No damage found — this photo is fine.", pixelSize: pixelSize)
        }
        if scanClean && (!opts.deepCheck || found == nil) {
            if opts.copyUndamaged {
                try write(d, to: plannedDest, from: source, opts: opts)
                return RepairResult(status: .ok, message: "No damage found — copied unchanged.", output: plannedDest, pixelSize: pixelSize)
            }
            return RepairResult(status: .ok, message: "No damage found — this photo is fine.", pixelSize: pixelSize)
        }

        // references: the preview as decoded by the engine, and (if the preview is damaged too)
        // the preview repaired with the EXIF thumbnail as its own reference
        progress("Preparing reference")
        var refs: [(Planes, String)] = []
        var previewClean = true
        var previewLostPct = 0.0         // how much of the preview itself had to be rebuilt from the thumbnail
        var pvPlanesSize = (0, 0)
        let thumb = findThumbnail(d)
        if let pv = found?.bytes {
            let pvFile = tmp.appendingPathComponent("preview.jpg")
            try Data(pv).write(to: pvFile)
            if let (pl, kv) = decodePlanes(file: pvFile, tmp: tmp) {
                refs.append((pl, "preview"))
                pvPlanesSize = (pl.w, pl.h)
                previewClean = kv["FIRST_ERROR_MCU"] == "-1"
                let pinfo = try run(["info", pvFile.path])
                let tpl = thumb.flatMap { decodeYCbCr($0) }
                var pref: URL? = nil
                if pinfo.code == 0, let tpl = tpl {
                    let u = tmp.appendingPathComponent("pref.bin")
                    try writeReference(pv, pinfo.kv, cropToAspect(tpl, width: pl.w, height: pl.h), to: u)
                    pref = u
                }
                // The preview can be damaged in a way that still decodes: its colours drift from some point on.
                // The tiny EXIF thumbnail is checked against it, and a drifted preview is corrected first.
                func recolored(_ file: URL, _ name: String) -> Planes? {
                    guard let pref = pref else { return nil }
                    let out = tmp.appendingPathComponent("\(name)-rc.jpg")
                    guard let st = try? run(["recolor", file.path, pref.path, out.path, "8"]), st.code == 0, st.kv["RECOLOR"] == "ok",
                          (Double(st.kv["CORRECTED_PCT"] ?? "0") ?? 0) >= 1 else { return nil }
                    return decodePlanes(file: out, tmp: tmp)?.0
                }
                if previewClean, let fixed = recolored(pvFile, "preview") {
                    refs[0] = (fixed, "preview")
                    previewClean = false        // so the saved photo gets a fresh preview made from the repair
                }
                if kv["FIRST_ERROR_MCU"] != "-1", let pref = pref {
                    progress("Repairing the built-in preview")
                    var e = pv.count - 2
                    while e > 2 && !(pv[e] == 0xFF && pv[e + 1] == 0xD9) { e -= 1 }
                    let pfix = tmp.appendingPathComponent("preview-fixed.jpg")
                    let pst = try run(["repair", pvFile.path, String(e > 2 ? e : pv.count, radix: 16), pref.path, pfix.path])
                    if pst.code == 0, let fixed = recolored(pfix, "preview-fixed") ?? decodePlanes(file: pfix, tmp: tmp)?.0 {
                        refs.append((fixed, "repaired preview"))
                        previewLostPct = Double(pst.kv["MISSING_PCT"] ?? "0") ?? 0
                    }
                }
            } else if let pl = decodeYCbCr(pv) {
                refs.append((pl, "preview")); pvPlanesSize = (pl.w, pl.h)
            }
        }
        if refs.isEmpty, let th = thumb, let tpl = decodeYCbCr(th) {
            refs.append((cropToAspect(tpl, width: W, height: H), "thumbnail"))
        }
        guard !refs.isEmpty else {
            if scanClean { return try noDamage() }
            return RepairResult(status: .failed, message: "Damage found, but this file has no readable built-in preview to guide the repair.", pixelSize: pixelSize)
        }

        // repair the main image with each reference and keep the best result
        // A preview repaired with its own thumbnail has the right colours; the damaged preview as decoded can
        // have whole stretches in the wrong colour, so it only wins if it recovers clearly more of the photo.
        if let i = refs.firstIndex(where: { $0.1 == "repaired preview" }) { refs.insert(refs.remove(at: i), at: 0) }
        progress(scanClean ? "Checking colors" : "Repairing image data")
        var best: (out: URL, map: URL, kv: [String: String], name: String, ref: URL)? = nil
        if scanClean {
            let ref = tmp.appendingPathComponent("ref0.bin")
            let r = refs[0]   // the repaired preview comes first when the preview was damaged
            try writeReference(d, info.kv, r.0, to: ref)
            best = (mainFile, tmp.appendingPathComponent("none.pgm"), ["MISSING_PCT": "0", "SEGMENTS": "0"], r.1, ref)
        }
        for (n, (pl, name)) in refs.enumerated() where !scanClean {
            if refs.count > 1 { progress("Repairing image data (\(n + 1)/\(refs.count))") }
            let ref = tmp.appendingPathComponent("ref\(n).bin")
            try writeReference(d, info.kv, pl, to: ref)
            let out = tmp.appendingPathComponent("out\(n).jpg"), map = tmp.appendingPathComponent("map\(n).pgm")
            let st = try run(["repair", work.path, String(scanEnd, radix: 16), ref.path, out.path, map.path])
            guard st.code == 0, fm.fileExists(atPath: out.path) else { continue }
            let pct = Double(st.kv["MISSING_PCT"] ?? "100") ?? 100
            let margin = best?.name == "repaired preview" ? 1.0 : 0.0
            if best == nil || pct < (Double(best!.kv["MISSING_PCT"] ?? "100") ?? 100) - margin { best = (out, map, st.kv, name, ref) }
            if pct < 0.01 { break }
        }
        // the preview may belong to another photo (file-system mix-ups) or be too damaged: try the photo's own thumbnail
        if !scanClean, (best.map { (Double($0.kv["MISSING_PCT"] ?? "100") ?? 100) > 1.0 } ?? true), !refs.contains(where: { $0.1 == "thumbnail" }),
           let th = thumb, let tpl = decodeYCbCr(th) {
            progress("Trying the thumbnail as a guide")
            let ref = tmp.appendingPathComponent("ref-thumb.bin")
            try writeReference(d, info.kv, cropToAspect(tpl, width: W, height: H), to: ref)
            let out = tmp.appendingPathComponent("out-thumb.jpg"), map = tmp.appendingPathComponent("map-thumb.pgm")
            let st = try run(["repair", work.path, String(scanEnd, radix: 16), ref.path, out.path, map.path])
            if st.code == 0, fm.fileExists(atPath: out.path) {
                let pct = Double(st.kv["MISSING_PCT"] ?? "100") ?? 100
                if best == nil || pct < (Double(best!.kv["MISSING_PCT"] ?? "100") ?? 100) - 0.5 { best = (out, map, st.kv, "thumbnail", ref) }
            }
        }
        guard let b = best else {
            return RepairResult(status: .failed, message: "The repair engine couldn't process this photo.", pixelSize: pixelSize)
        }

        if let dbg = ProcessInfo.processInfo.environment["PHOTOREPAIR_DEBUG_DIR"] {   // test bench: keep what the engine produced
            let base = URL(fileURLWithPath: dbg).appendingPathComponent(source.deletingPathExtension().lastPathComponent)
            for (u, ext) in [(b.out, "out.jpg"), (b.ref, "ref.bin"), (b.map, "map.pgm")] {
                try? fm.removeItem(at: base.appendingPathExtension(ext)); try? fm.copyItem(at: u, to: base.appendingPathExtension(ext))
            }
            for f in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? [] where f.hasPrefix("preview") || f.hasPrefix("pref") {
                let dst = base.appendingPathExtension(f)
                try? fm.removeItem(at: dst); try? fm.copyItem(at: tmp.appendingPathComponent(f), to: dst)
            }
        }

        // colour drift: damage can leave everything after it tinted or darker while the data itself is intact.
        // Compare with the reference, correct those stretches, smooth garbage at the damage points, and
        // measure what still differs so the result is reported honestly.
        progress("Checking colors")
        var repairedURL = b.out, mapURL = b.map
        var colorPct = 0.0, smoothPct = 0.0, mismatch: Double? = nil
        let rcOut = tmp.appendingPathComponent("recolored.jpg"), rcMap = tmp.appendingPathComponent("recolor.pgm")
        if let st = try? run(["recolor", b.out.path, b.ref.path, rcOut.path, scanClean ? "6" : b.name == "thumbnail" ? "8" : "-1", rcMap.path,
                                scanClean ? "999999999" : (chk.kv["FIRST_ERROR_MCU"] ?? "-1"), scanClean ? "4" : "0"]), st.code == 0,
           st.kv["RECOLOR"] == "ok", fm.fileExists(atPath: rcOut.path) {
            repairedURL = rcOut
            colorPct = Double(st.kv["CORRECTED_PCT"] ?? "0") ?? 0
            smoothPct = Double(st.kv["SMOOTHED_PCT"] ?? "0") ?? 0
            // a thumbnail is too coarse to judge by, and so is a preview that was mostly rebuilt from it
            let coarse = b.name == "thumbnail" || (b.name == "repaired preview" && previewLostPct >= 30)
            if !coarse { mismatch = Double(st.kv["MISMATCH_PCT"] ?? "") }
            let merged = tmp.appendingPathComponent("map-merged.pgm")
            if mergeMaps(lost: b.map, recolor: rcMap, to: merged) { mapURL = merged }
        }
        if scanClean && colorPct < 0.5 && smoothPct < 0.01 { return try noDamage() }
        if scanClean && repairedURL == b.out { return try noDamage() }

        progress("Saving")
        let repaired = [UInt8](try Data(contentsOf: repairedURL))
        var newPreview: [UInt8]? = nil
        if let f = found, f.viaMPF || findMPF(d) != nil {
            newPreview = previewClean ? f.bytes : (regeneratePreview(from: repaired, width: pvPlanesSize.0, height: pvPlanesSize.1) ?? f.bytes)
        }
        let final = assemble(repaired, preview: newPreview)

        progress("Verifying")
        let verifyFile = tmp.appendingPathComponent("verify.jpg")
        try Data(final).write(to: verifyFile)
        let v = try run(["check", verifyFile.path])
        guard v.kv["FIRST_ERROR_MCU"] == "-1" else {
            return RepairResult(status: .failed, message: "The repaired file didn't pass verification.", pixelSize: pixelSize)
        }
        guard let dest = destination(for: source, in: outDir, opts: opts) else {
            return RepairResult(status: .skipped, message: "Skipped: a file with this name is already in the output folder.", pixelSize: pixelSize)
        }
        try write(final, to: dest, from: source, opts: opts)

        let pct = (Double(b.kv["MISSING_PCT"] ?? "0") ?? 0) + smoothPct
        let segs = Int(b.kv["SEGMENTS"] ?? "0") ?? 0
        let off = mismatch ?? 0
        var status = RepairStatus.repaired
        var msg: String
        if off >= 3 && pct < 15 {
            status = .partial
            msg = String(format: "Needs a look: about %.0f%% of the photo doesn't match the camera's preview (orange in Show lost areas).", off)
            if pct >= 0.01 { msg += String(format: " %.2f%% was lost and filled in.", pct) }
        }
        else if pct < 0.01 && off < 0.5 { msg = headerHealed && chk.kv["FIRST_ERROR_MCU"] == "-1" ? "Fully recovered — only the file header was damaged." : "Fully recovered." }
        else if pct < 0.01 { msg = String(format: "Repaired. About %.1f%% of the photo differs slightly from the camera's preview.", off) }
        else if pct < 2 { msg = String(format: "Repaired. %.2f%% of the photo was lost and has been filled in (thin soft strips at 100%% zoom).", pct) }
        else if pct < 15 { status = .partial; msg = String(format: "Mostly repaired. %.1f%% was lost and filled in; some areas will look soft or smeared.", pct) }
        else { status = .partial; msg = String(format: "Heavily damaged. %.0f%% was lost; large areas are rebuilt from the low-res preview.", pct) }
        if b.name == "repaired preview" && previewLostPct >= 30 && status == .repaired {
            status = .partial
            msg = "Repaired, but the colors couldn't be fully checked: the camera's preview was mostly destroyed too, so only the tiny thumbnail could guide the repair. " + msg
        }
        if colorPct >= 0.5 { notes.insert(String(format: "Damage had shifted the colors of %.0f%% of the photo; they were corrected to match the camera's preview.", colorPct), at: 0) }
        if b.name == "thumbnail" {
            msg += found == nil ? " The file has no usable built-in preview, so its small thumbnail guided the repair; filled areas will be soft."
                                : " The built-in preview didn't match this photo, so its small thumbnail guided the repair; filled areas will be soft."
        }
        if b.name == "repaired preview" { notes.append("The built-in preview was damaged too, so it was repaired first.") }
        if !notes.isEmpty { msg += " " + notes.joined(separator: " ") }
        let map = opts.wantMap && (pct > 0 || off > 0) ? damageOverlay(pgm: mapURL, orientation: orientation(of: source)) : nil
        return RepairResult(status: status, message: msg, output: dest, missingPct: pct, mismatchPct: mismatch, colorFixedPct: colorPct,
                            spots: segs, damageMap: map, pixelSize: pixelSize)
    }

    // MARK: file collection
    static func collectJPEGs(_ urls: [URL], skipping skip: URL?) -> [URL] {
        var out: [URL] = []
        let skipPath = skip?.standardizedFileURL.resolvingSymlinksInPath().path
        func skipped(_ u: URL) -> Bool {
            guard let s = skipPath else { return false }
            let p = u.standardizedFileURL.resolvingSymlinksInPath().path
            return p == s || p.hasPrefix(s + "/")
        }
        for u in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if skipped(u) { continue }
                let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
                var found: [URL] = []
                while let f = e?.nextObject() as? URL {
                    if skipped(f) { e?.skipDescendants(); continue }
                    if imageExtensions.contains(f.pathExtension.lowercased()) { found.append(f) }
                }
                out += found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            } else if imageExtensions.contains(u.pathExtension.lowercased()) {
                out.append(u)
            }
        }
        return out
    }
}
