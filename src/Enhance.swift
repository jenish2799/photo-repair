// Enhance.swift — quality fixes with Core Image: auto light & colour, noise, sharpness, faded colours,
// rotation/flip, and a clean sRGB colour profile. Offline; classic filters, not AI.
import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers

struct EnhanceSettings: Equatable {
    var autoAdjust = false
    var denoise: Double = 0        // 0…1
    var sharpen: Double = 0        // 0…1
    var restoreColor: Double = 0   // 0…1
    var rotation = 0               // quarter turns clockwise
    var flip = false
    var isIdentity: Bool { !autoAdjust && denoise == 0 && sharpen == 0 && restoreColor == 0 && rotation % 4 == 0 && !flip }
}

enum Enhancer {
    static let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                             .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])

    static func load(_ url: URL, maxPixel: Int?) -> CIImage? {
        if let m = maxPixel {
            guard let s = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let t = Engine.thumbnail(s, maxPixel: m, transform: true) else { return nil }
            return CIImage(cgImage: t)
        }
        return CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
    }

    static func apply(_ input: CIImage, _ s: EnhanceSettings) -> CIImage {
        var img = input
        let scale = max(1, Double(max(input.extent.width, input.extent.height)) / 2000)   // keep effects consistent between preview and full size
        if s.autoAdjust {
            for f in img.autoAdjustmentFilters(options: [.redEye: false]) {
                f.setValue(img, forKey: kCIInputImageKey)
                if let o = f.outputImage { img = o }
            }
        }
        if s.denoise > 0 {
            let f = CIFilter.noiseReduction()
            f.inputImage = img
            f.noiseLevel = Float(0.005 + 0.045 * s.denoise)
            f.sharpness = Float(0.4 * (1 - s.denoise))
            if let o = f.outputImage { img = o }
        }
        if s.restoreColor > 0 {
            let v = CIFilter.vibrance(); v.inputImage = img; v.amount = Float(0.9 * s.restoreColor)
            if let o = v.outputImage { img = o }
            let c = CIFilter.colorControls(); c.inputImage = img
            c.saturation = Float(1 + 0.25 * s.restoreColor); c.contrast = Float(1 + 0.12 * s.restoreColor); c.brightness = 0
            if let o = c.outputImage { img = o }
        }
        if s.sharpen > 0 {
            let f = CIFilter.unsharpMask(); f.inputImage = img
            f.radius = Float(1.6 * scale); f.intensity = Float(0.9 * s.sharpen)
            if let o = f.outputImage { img = o }
        }
        img = img.cropped(to: input.extent)
        let turns = ((s.rotation % 4) + 4) % 4
        let orientations: [CGImagePropertyOrientation] = s.flip ? [.upMirrored, .rightMirrored, .downMirrored, .leftMirrored] : [.up, .right, .down, .left]
        if turns != 0 || s.flip { img = img.oriented(orientations[turns]) }
        return img
    }

    static func render(_ img: CIImage) -> CGImage? { context.createCGImage(img, from: img.extent) }

    /// Full-resolution enhanced copy next to `dest`, keeping EXIF/GPS, orientation baked in, sRGB profile.
    static func save(from url: URL, settings: EnhanceSettings, to dest: URL, keepDatesFrom original: URL?) throws -> URL {
        guard let base = load(url, maxPixel: nil) else {
            throw NSError(domain: "PhotoRepair", code: 10, userInfo: [NSLocalizedDescriptionKey: "Couldn't read the photo"])
        }
        let out = apply(base, settings)
        guard let cg = render(out) else {
            throw NSError(domain: "PhotoRepair", code: 11, userInfo: [NSLocalizedDescriptionKey: "Couldn't render the enhanced photo"])
        }
        let type = UTType.jpeg.identifier
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let d = CGImageDestinationCreateWithURL(dest as CFURL, type as CFString, 1, nil) else {
            throw NSError(domain: "PhotoRepair", code: 12, userInfo: [NSLocalizedDescriptionKey: "Couldn't create the output file"])
        }
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95, kCGImagePropertyOrientation: 1]
        if let s = CGImageSourceCreateWithURL(url as CFURL, nil), let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] {
            for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] { if let v = p[key] { props[key] = v } }
            if var tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] { tiff[kCGImagePropertyTIFFOrientation] = 1; props[kCGImagePropertyTIFFDictionary] = tiff }
        }
        CGImageDestinationAddImage(d, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(d) else {
            throw NSError(domain: "PhotoRepair", code: 13, userInfo: [NSLocalizedDescriptionKey: "Couldn't save the enhanced photo"])
        }
        if let o = original, let attrs = try? FileManager.default.attributesOfItem(atPath: o.path) {
            var keep: [FileAttributeKey: Any] = [:]
            if let m = attrs[.modificationDate] { keep[.modificationDate] = m }
            if let c = attrs[.creationDate] { keep[.creationDate] = c }
            try? FileManager.default.setAttributes(keep, ofItemAtPath: dest.path)
        }
        return dest
    }
}
