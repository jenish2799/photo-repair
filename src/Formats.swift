// Formats.swift — non-JPEG and non-baseline files: salvage what macOS can still read,
// and rescue the full-size JPEG that cameras embed inside RAW files.
import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

let rawExtensions: Set<String> = ["dng", "cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf", "rw2",
                                  "pef", "srw", "3fr", "iiq", "rwl", "x3f", "erf", "kdc", "mos", "mrw"]
let otherImageExtensions: Set<String> = ["heic", "heif", "hif", "png", "tif", "tiff", "webp", "gif", "bmp", "jp2", "avif"]
let imageExtensions: Set<String> = jpegExtensions.union(rawExtensions).union(otherImageExtensions)

enum FileKind { case jpeg, raw, other }

extension Engine {
    static func kind(of url: URL, head: [UInt8]) -> FileKind {
        let ext = url.pathExtension.lowercased()
        if rawExtensions.contains(ext) { return .raw }
        if head.count >= 3, head[0] == 0xFF, head[1] == 0xD8, head[2] == 0xFF { return .jpeg }
        if jpegExtensions.contains(ext) { return .jpeg }   // claims to be JPEG but the start is destroyed
        return .other
    }

    /// Bottom rows that are a single flat colour usually mean the decoder ran out of data there.
    static func readableFraction(_ img: CGImage) -> Double {
        let w = min(img.width, 400), h = max(1, Int(Double(img.height) * Double(w) / Double(max(1, img.width))))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 1 }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        func flat(_ y: Int) -> Bool {
            let r = y * w * 4
            for x in 1..<w { for c in 0..<4 where abs(Int(px[r + 4 * x + c]) - Int(px[r + c])) > 3 { return false } }
            return true
        }
        // CGContext rows start at the top of the buffer
        var y = h - 1
        while y > 0 && flat(y) { y -= 1 }
        return Double(y + 1) / Double(h)
    }

    /// Largest JPEG embedded anywhere in the file (RAW previews, HEIC/TIFF thumbnails, damaged containers).
    static func largestEmbeddedJPEG(_ d: [UInt8], skipStart: Bool) -> (offset: Int, bytes: [UInt8], pixels: Int)? {
        var best: (Int, [UInt8], Int)? = nil
        var i = skipStart ? 4 : 0
        let n = d.count
        while i < n - 4 {
            if d[i] == 0xFF && d[i + 1] == 0xD8 && d[i + 2] == 0xFF && (d[i + 3] & 0xF0) >= 0xC0 {
                let tail = Array(d[i...])
                if let s = CGImageSourceCreateWithData(Data(tail) as CFData, nil),
                   let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any],
                   let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int, w >= 64 {
                    if best == nil || w * h > best!.2 { best = (i, tail, w * h) }
                    // skip past this image's header so nested thumbnails are still considered
                    i += 64
                    continue
                }
            }
            i += 1
        }
        return best.map { ($0.0, $0.1, $0.2) }
    }

    static func writeImage(_ img: CGImage, like source: CGImageSource?, sourceURL: URL, to dest: URL, preferredType: String?, opts: RepairOptions) throws -> URL {
        let writable = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        var type = preferredType ?? UTType.jpeg.identifier
        if !writable.contains(type) { type = UTType.jpeg.identifier }
        var dest = dest
        if let ext = UTType(type)?.preferredFilenameExtension, dest.pathExtension.lowercased() != ext,
           !(type == UTType.jpeg.identifier && jpegExtensions.contains(dest.pathExtension.lowercased())) {
            dest = dest.deletingPathExtension().appendingPathExtension(ext)
        }
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("pr-out-\(UUID().uuidString).\(dest.pathExtension)")
        defer { try? FileManager.default.removeItem(at: staging) }
        guard let out = CGImageDestinationCreateWithURL(staging as CFURL, type as CFString, 1, nil) else {
            throw NSError(domain: "PhotoRepair", code: 2, userInfo: [NSLocalizedDescriptionKey: "Can't write this image type"])
        }
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95]
        if let s = source, let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] {
            for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary, kCGImagePropertyTIFFDictionary] {
                if let v = p[key] { props[key] = v }
            }
            if let o = p[kCGImagePropertyOrientation] { props[kCGImagePropertyOrientation] = o }
        }
        CGImageDestinationAddImage(out, img, props as CFDictionary)
        guard CGImageDestinationFinalize(out) else {
            if type != UTType.jpeg.identifier {   // e.g. HEIC encoder refuses a partial image: save as JPEG instead
                return try writeImage(img, like: source, sourceURL: sourceURL, to: dest.deletingPathExtension().appendingPathExtension("jpg"),
                                      preferredType: UTType.jpeg.identifier, opts: opts)
            }
            throw NSError(domain: "PhotoRepair", code: 3, userInfo: [NSLocalizedDescriptionKey: "Couldn't save the recovered image"])
        }
        if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
        try FileManager.default.moveItem(at: staging, to: dest)
        if opts.keepDates, let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path) {
            var keep: [FileAttributeKey: Any] = [:]
            if let m = attrs[.modificationDate] { keep[.modificationDate] = m }
            if let c = attrs[.creationDate] { keep[.creationDate] = c }
            try? FileManager.default.setAttributes(keep, ofItemAtPath: dest.path)
        }
        return dest
    }

    // MARK: generic salvage (HEIC, PNG, TIFF, WebP, progressive JPEG, …)

    static func salvage(source: URL, outDir: URL, opts: RepairOptions, progress: (String) -> Void, reason: String? = nil) throws -> RepairResult {
        progress("Reading image")
        let data = try Data(contentsOf: source)
        let bytes = [UInt8](data)
        let src = CGImageSourceCreateWithData(data as CFData, nil)
        let status = src.map { CGImageSourceGetStatus($0) } ?? .statusInvalidData
        let type = src.flatMap { CGImageSourceGetType($0) as String? }
        let full = src.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        let size = full.map { "\($0.width) × \($0.height)" }

        if let img = full, status == .statusComplete {
            let frac = readableFraction(img)
            if frac > 0.995 {
                if opts.copyUndamaged, let dest = destination(for: source, in: outDir, opts: opts) {
                    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.copyItem(at: source, to: dest)
                    return RepairResult(status: .ok, message: "No damage found — copied unchanged.", output: dest, pixelSize: size)
                }
                if let r = reason, r.contains("Progressive") {
                    return RepairResult(status: .ok, message: "Opens, but progressive JPEGs can't be checked for hidden damage yet. If parts look blocky or discoloured, that damage can't be repaired.", pixelSize: size)
                }
                return RepairResult(status: .ok, message: "No damage found — this image opens normally.", pixelSize: size)
            }
        }
        guard let dest0 = destination(for: source, in: outDir, opts: opts) else {
            return RepairResult(status: .skipped, message: "Skipped: a file with this name is already in the output folder.")
        }

        // 1) whatever the decoder can still produce (truncated PNG/JPEG/TIFF decode partially)
        if let img = full, readableFraction(img) >= 0.03 {
            progress("Saving the readable part")
            let frac = readableFraction(img)
            let dest = try writeImage(img, like: src, sourceURL: source, to: dest0, preferredType: type, opts: opts)
            let pct = max(0, (1 - frac) * 100)
            let msg = pct < 0.5 ? "Recovered — the file was damaged but the whole picture could still be read and has been saved as a clean file."
                                : String(format: "Recovered the readable %.0f%% of the picture; the rest of the file is missing or unreadable.", frac * 100)
            return RepairResult(status: pct < 2 ? .repaired : .partial, message: msg, output: dest, missingPct: pct, spots: 1, pixelSize: size)
        }

        // 2) the file's own embedded thumbnail / preview
        progress("Looking for an embedded preview")
        if let s = src, let t = CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                                                                          kCGImageSourceCreateThumbnailWithTransform: false] as CFDictionary), t.width >= 160 {
            let dest = try writeImage(t, like: src, sourceURL: source, to: dest0, preferredType: UTType.jpeg.identifier, opts: opts)
            return RepairResult(status: .partial, message: "The main image couldn't be read, but its embedded preview (\(t.width) × \(t.height)) was recovered.",
                                output: dest, missingPct: 100, spots: 0, pixelSize: "\(t.width) × \(t.height)")
        }

        // 3) any JPEG hidden in the bytes (containers with a broken structure)
        if let e = largestEmbeddedJPEG(bytes, skipStart: false) {
            return try repairEmbeddedJPEG(e.bytes, source: source, outDir: outDir, opts: opts, progress: progress,
                                          note: "The file's structure was damaged; recovered the image stored inside it.")
        }
        return RepairResult(status: .failed, message: "Nothing readable was found in this file. It may be empty, encrypted, or overwritten.")
    }

    /// Run the full JPEG repair on JPEG bytes found inside another file; the result is saved as <name>.jpg.
    static func repairEmbeddedJPEG(_ jpeg: [UInt8], source: URL, outDir: URL, opts: RepairOptions, progress: (String) -> Void, note: String) throws -> RepairResult {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("photorepair-emb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let f = tmp.appendingPathComponent(source.deletingPathExtension().lastPathComponent + ".jpg")
        try Data(jpeg).write(to: f)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: source.path), let m = attrs[.modificationDate] {
            try? FileManager.default.setAttributes([.modificationDate: m], ofItemAtPath: f.path)
        }
        var o = opts
        o.copyUndamaged = true      // a clean embedded JPEG is exactly what we want to hand back
        var r = try repairThrowing(source: f, outDir: outDir, opts: o, progress: progress)
        if r.status == .ok { r.status = .repaired; r.message = "Fully recovered." }
        r.message += " " + note
        return r
    }

    // MARK: RAW files

    static func rescueRAW(source: URL, outDir: URL, opts: RepairOptions, progress: (String) -> Void) throws -> RepairResult {
        progress("Reading RAW file")
        let data = try Data(contentsOf: source)
        let src = CGImageSourceCreateWithData(data as CFData, nil)
        let decodes = src.map { CGImageSourceGetStatus($0) == .statusComplete && CGImageSourceCreateImageAtIndex($0, 0, nil) != nil } ?? false
        progress("Looking for the full-size JPEG inside")
        let bytes = [UInt8](data)
        let emb = largestEmbeddedJPEG(bytes, skipStart: false)
        if decodes {
            if opts.copyUndamaged, let dest = destination(for: source, in: outDir, opts: opts) {
                try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: source, to: dest)
                return RepairResult(status: .ok, message: "No damage found — copied unchanged.", output: dest)
            }
            // the RAW itself opens; still check its embedded JPEG, which is what most viewers show
            if let e = emb {
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pr-raw-\(UUID().uuidString).jpg")
                try Data(e.bytes).write(to: tmp)
                defer { try? FileManager.default.removeItem(at: tmp) }
                if let c = try? run(["check", tmp.path]), c.code == 0, c.kv["FIRST_ERROR_MCU"] != "-1" {
                    return try repairEmbeddedJPEG(e.bytes, source: source, outDir: outDir, opts: opts, progress: progress,
                                                  note: "The RAW data opens, but the JPEG preview inside it was damaged; saved the repaired preview as a JPEG.")
                }
            }
            return RepairResult(status: .ok, message: "No damage found — this RAW file opens normally.")
        }
        if let e = emb {
            return try repairEmbeddedJPEG(e.bytes, source: source, outDir: outDir, opts: opts, progress: progress,
                                          note: "The RAW data itself is damaged; this is the full-size JPEG the camera stored inside it.")
        }
        return RepairResult(status: .failed, message: "The RAW data is damaged and no usable JPEG preview was found inside the file.")
    }
}
