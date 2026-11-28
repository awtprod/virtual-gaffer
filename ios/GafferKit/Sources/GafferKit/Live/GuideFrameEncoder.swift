import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

public enum GuideFrameError: Error, Equatable, LocalizedError {
    case unreadable
    case encodeFailed
    case cannotFit(bytes: Int)

    public var errorDescription: String? {
        switch self {
        case .unreadable: return "The picture couldn't be read."
        case .encodeFailed: return "The picture couldn't be turned into a JPEG."
        case let .cannotFit(bytes): return "The picture is still \(bytes / 1000) KB after shrinking it (limit 300 KB)."
        }
    }
}

/// Makes the small JPEG the live guide sends: long edge ≤ 768 px, ≤ 300 KB (contract "Live guide").
public enum GuideFrameEncoder {
    public static let maxLongEdge = 768
    public static let maxBytes = 300_000

    /// From any image (camera frame, decoded stream frame, demo render).
    public static func jpeg(from image: CGImage, maxLongEdge: Int = maxLongEdge, maxBytes: Int = maxBytes) throws -> Data {
        var edge = min(maxLongEdge, max(image.width, image.height))
        // Quality first, then size: a noisy frame can exceed the cap even at 768 px.
        for _ in 0..<4 {
            let scaled = try downscale(image, maxLongEdge: edge)
            for quality in [0.72, 0.55, 0.4, 0.28] {
                let data = try encode(scaled, quality: quality)
                if data.count <= maxBytes { return data }
            }
            edge = edge * 3 / 4
        }
        let last = try encode(try downscale(image, maxLongEdge: edge), quality: 0.2)
        guard last.count <= maxBytes else { throw GuideFrameError.cannotFit(bytes: last.count) }
        return last
    }

    /// From JPEG/PNG/HEIC bytes (e.g. a photo capture).
    public static func jpeg(fromImageData data: Data, maxLongEdge: Int = maxLongEdge, maxBytes: Int = maxBytes) throws -> Data {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { throw GuideFrameError.unreadable }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxLongEdge,
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { throw GuideFrameError.unreadable }
        return try jpeg(from: img, maxLongEdge: maxLongEdge, maxBytes: maxBytes)
    }

    /// From a decoded video frame (BGRA or 4:2:0 pixel buffer).
    public static func jpeg(from pixelBuffer: CVPixelBuffer, maxLongEdge: Int = maxLongEdge, maxBytes: Int = maxBytes) throws -> Data {
        try jpeg(from: cgImage(from: pixelBuffer), maxLongEdge: maxLongEdge, maxBytes: maxBytes)
    }

    public static func cgImage(from pixelBuffer: CVPixelBuffer) throws -> CGImage {
        var out: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &out)
        guard status == noErr, let out else { throw GuideFrameError.unreadable }
        return out
    }

    /// Full-size JPEG (for the ingest probe's evidence frames).
    public static func fullJPEG(_ image: CGImage, quality: Double = 0.9) throws -> Data {
        try encode(image, quality: quality)
    }

    static func downscale(_ image: CGImage, maxLongEdge: Int) throws -> CGImage {
        let long = max(image.width, image.height)
        guard long > maxLongEdge else { return image }
        let scale = Double(maxLongEdge) / Double(long)
        let w = max(1, Int((Double(image.width) * scale).rounded()))
        let h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw GuideFrameError.encodeFailed
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { throw GuideFrameError.encodeFailed }
        return out
    }

    static func encode(_ image: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw GuideFrameError.encodeFailed
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw GuideFrameError.encodeFailed }
        return data as Data
    }

    /// Pixel size of JPEG bytes (tests, diagnostics).
    public static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }
}
