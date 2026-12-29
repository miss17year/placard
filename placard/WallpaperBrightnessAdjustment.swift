import CoreGraphics
import Foundation
import ImageIO
import OSLog

nonisolated private let brightnessLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Placard",
    category: "WallpaperBrightnessAdjustment"
)

/// Automatically lifts dark wallpaper background layers so 8-bit SDR
/// wallpapers cross the Lock Screen Liquid Glass highlight threshold.
///
/// Only the visible base layer is touched:
/// - Background `.ca` full-screen opaque images, when present.
/// - Otherwise full-screen opaque images in the floating layer (packages
///   whose artwork lives in the floating layer, e.g. comics or AOD cards).
/// - Otherwise a full-screen solid `backgroundColor` in `main.caml`.
///
/// Foreground subjects, decorations, animations, plists and file names stay
/// untouched. Bright wallpapers are left byte-for-byte unchanged, and a
/// failure on one image is logged and skipped instead of blocking install.
enum WallpaperBrightnessAdjustment {
    private struct ThumbnailInfo {
        let width: Int
        let height: Int
        let coverage: Double
        let brightness: Double
        let isSupported: Bool
    }

    /// Adjusts every wallpaper bundle inside one extracted descriptor.
    /// - Returns: Human-readable change summaries for logging.
    @discardableResult
    static func adjustDarkBackground(
        in descriptor: URL,
        target: Double,
        fileManager: FileManager = .default
    ) -> [String] {
        var changes: [String] = []
        var infoCache: [String: ThumbnailInfo] = [:]
        for bundle in wallpaperBundles(in: descriptor, fileManager: fileManager) {
            changes += adjustBundle(
                bundle,
                target: target,
                fileManager: fileManager,
                infoCache: &infoCache
            )
        }
        return changes
    }

    // MARK: - Bundle planning

    private static func adjustBundle(
        _ bundle: URL,
        target: Double,
        fileManager: FileManager,
        infoCache: inout [String: ThumbnailInfo]
    ) -> [String] {
        let roles = layerRoles(in: bundle, fileManager: fileManager)
        guard !roles.background.isEmpty || !roles.overlay.isEmpty else { return [] }

        var changes: [String] = []

        let backgroundCandidates = imageCandidates(
            in: roles.background,
            fileManager: fileManager,
            infoCache: &infoCache
        )
        if !backgroundCandidates.isEmpty {
            for imageURL in backgroundCandidates {
                if let change = adjustImage(
                    at: imageURL,
                    target: target,
                    fileManager: fileManager,
                    infoCache: &infoCache
                ) {
                    changes.append("\(imageURL.lastPathComponent): \(change)")
                }
            }
            return changes
        }

        let overlayCandidates = imageCandidates(
            in: roles.overlay,
            fileManager: fileManager,
            infoCache: &infoCache
        )
        if !overlayCandidates.isEmpty {
            for imageURL in overlayCandidates {
                if let change = adjustImage(
                    at: imageURL,
                    target: target,
                    fileManager: fileManager,
                    infoCache: &infoCache
                ) {
                    changes.append("\(imageURL.lastPathComponent): \(change)")
                }
            }
            return changes
        }

        // Solid-color wallpapers: rewrite the root backgroundColor in main.caml.
        for layerURL in roles.background + roles.overlay {
            let mainURL = layerURL.appending(path: "main.caml")
            guard let data = try? Data(contentsOf: mainURL),
                  let text = String(data: data, encoding: .utf8) else {
                continue
            }
            let adjusted = WallpaperBrightnessColor.adjustSolidBackgrounds(in: text, target: target)
            guard !adjusted.changes.isEmpty else { continue }
            do {
                try Data(adjusted.text.utf8).write(to: mainURL, options: .atomic)
                changes += adjusted.changes.map { "\(layerURL.lastPathComponent): \($0)" }
            } catch {
                brightnessLogger.error(
                    "Failed to rewrite solid background in \(layerURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        return changes
    }

    private static func wallpaperBundles(in root: URL, fileManager: FileManager) -> [URL] {
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var bundles: [URL] = []
        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "wallpaper" else { continue }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if isDirectory {
                bundles.append(url)
                enumerator.skipDescendants()
            }
        }
        return bundles
    }

    /// Resolves which `.ca` folders are background layers and which are
    /// floating/foreground overlays, using Wallpaper.plist first and folder
    /// names as a fallback.
    private static func layerRoles(
        in bundle: URL,
        fileManager: FileManager
    ) -> (background: [URL], overlay: [URL]) {
        let caDirectories = ((try? fileManager.contentsOfDirectory(
            at: bundle,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []).filter {
            $0.pathExtension.lowercased() == "ca"
                && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }

        var backgroundNames: [String] = []
        var overlayNames: [String] = []
        let plistURL = bundle.appending(path: "Wallpaper.plist")
        if let data = try? Data(contentsOf: plistURL),
           let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            collectLayerNames(from: object, background: &backgroundNames, overlay: &overlayNames)
        }

        var background: [URL] = []
        var overlay: [URL] = []
        var matched = Set<String>()

        func match(_ name: String) -> URL? {
            if let exact = caDirectories.first(where: { $0.lastPathComponent == name }) {
                return exact
            }
            return caDirectories.first {
                $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame
            }
        }

        for name in backgroundNames {
            guard let url = match(name), matched.insert(url.lastPathComponent).inserted else { continue }
            background.append(url)
        }
        for name in overlayNames {
            guard let url = match(name), matched.insert(url.lastPathComponent).inserted else { continue }
            overlay.append(url)
        }
        for directory in caDirectories where !matched.contains(directory.lastPathComponent) {
            let lower = directory.lastPathComponent.lowercased()
            if lower.contains("background") {
                background.append(directory)
            } else {
                overlay.append(directory)
            }
        }
        return (background, overlay)
    }

    private static func collectLayerNames(
        from object: Any,
        background: inout [String],
        overlay: inout [String]
    ) {
        if let dictionary = object as? [String: Any] {
            for (key, value) in dictionary {
                if let string = value as? String {
                    let lowerKey = key.lowercased()
                    if lowerKey == "backgroundanimationfilename" {
                        background.append(string)
                    } else if lowerKey.contains("floatinganimationfilename")
                                || lowerKey.contains("foregroundanimationfilename") {
                        overlay.append(string)
                    }
                } else {
                    collectLayerNames(from: value, background: &background, overlay: &overlay)
                }
            }
        } else if let array = object as? [Any] {
            for value in array {
                collectLayerNames(from: value, background: &background, overlay: &overlay)
            }
        }
    }

    // MARK: - Candidate selection

    private static func imageCandidates(
        in layerDirectories: [URL],
        fileManager: FileManager,
        infoCache: inout [String: ThumbnailInfo]
    ) -> [URL] {
        var candidates: [URL] = []
        var seen = Set<String>()

        for layerURL in layerDirectories {
            let mainURL = layerURL.appending(path: "main.caml")
            guard let data = try? Data(contentsOf: mainURL),
                  let document = CAMLParser.parse(data: data) else {
                continue
            }
            for source in document.fullScreenImageSources() {
                guard let fileURL = assetURL(for: source, in: layerURL),
                      fileManager.fileExists(atPath: fileURL.path) else {
                    continue
                }
                let key = fileURL.standardizedFileURL.path
                guard seen.insert(key).inserted else { continue }
                guard let info = thumbnailInfo(for: fileURL, cache: &infoCache),
                      info.isSupported,
                      info.coverage >= 0.85 else {
                    continue
                }
                candidates.append(fileURL)
            }
        }
        return candidates
    }

    /// Resolves an asset path inside a `.ca` bundle, rejecting traversal.
    private static func assetURL(for source: String, in layerURL: URL) -> URL? {
        guard !source.hasPrefix("/") else { return nil }
        let base = layerURL.standardizedFileURL
        let candidate = base.appending(path: source).standardizedFileURL
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard candidate.path.hasPrefix(prefix) else { return nil }
        return candidate
    }

    // MARK: - Image inspection

    private static func thumbnailInfo(
        for url: URL,
        cache: inout [String: ThumbnailInfo]
    ) -> ThumbnailInfo? {
        let key = url.standardizedFileURL.path
        if let cached = cache[key] { return cached }
        guard let info = loadThumbnailInfo(url: url) else { return nil }
        cache[key] = info
        return info
    }

    private static func loadThumbnailInfo(url: URL) -> ThumbnailInfo? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        let depth = (properties?[kCGImagePropertyDepth as String] as? NSNumber)?.intValue ?? 8
        let isSupported = depth <= 8
        guard isSupported else {
            return ThumbnailInfo(
                width: 0,
                height: 0,
                coverage: 0,
                brightness: 0,
                isSupported: false
            )
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 256
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            return nil
        }
        guard let decoded = straightRGBAPixels(from: thumbnail, maximumDimension: nil) else {
            return nil
        }
        let profile = BrightnessProfile(straightRGBA: decoded.pixels)
        return ThumbnailInfo(
            width: thumbnail.width,
            height: thumbnail.height,
            coverage: alphaCoverage(of: decoded.pixels),
            brightness: profile.brightness,
            isSupported: true
        )
    }

    private static func alphaCoverage(of pixels: [UInt8]) -> Double {
        var visible = 0
        var total = 0
        var index = 3
        while index < pixels.count {
            total += 1
            if pixels[index] > 8 { visible += 1 }
            index += 4
        }
        return total > 0 ? Double(visible) / Double(total) : 0
    }

    // MARK: - Pixel I/O

    /// Draws a CGImage into an 8-bit sRGB RGBA buffer and converts it to
    /// straight (non-premultiplied) RGBA8.
    private static func straightRGBAPixels(
        from image: CGImage,
        maximumDimension: Int?
    ) -> (pixels: [UInt8], width: Int, height: Int)? {
        let sourceWidth = image.width
        let sourceHeight = image.height
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }

        var width = sourceWidth
        var height = sourceHeight
        if let maximumDimension, maximumDimension > 0,
           max(width, height) > maximumDimension {
            let scale = Double(maximumDimension) / Double(max(width, height))
            width = max(1, Int((Double(width) * scale).rounded()))
            height = max(1, Int((Double(height) * scale).rounded()))
        }

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        let drawn: Bool = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        unpremultiplyInPlace(&pixels, pixelCount: width * height)
        return (pixels, width, height)
    }

    private static func unpremultiplyInPlace(_ pixels: inout [UInt8], pixelCount: Int) {
        var index = 0
        while index < pixelCount {
            let base = index * 4
            let alpha = Int(pixels[base + 3])
            if alpha == 0 {
                pixels[base] = 0
                pixels[base + 1] = 0
                pixels[base + 2] = 0
            } else if alpha < 255 {
                for channel in 0..<3 {
                    let value = (Int(pixels[base + channel]) * 255 + alpha / 2) / alpha
                    pixels[base + channel] = UInt8(clamping: min(value, 255))
                }
            }
            index += 1
        }
    }

    private static func premultiplyInPlace(_ pixels: inout [UInt8], pixelCount: Int) {
        var index = 0
        while index < pixelCount {
            let base = index * 4
            let alpha = Int(pixels[base + 3])
            if alpha == 0 {
                pixels[base] = 0
                pixels[base + 1] = 0
                pixels[base + 2] = 0
            } else if alpha < 255 {
                let factor = Double(alpha) / 255.0
                for channel in 0..<3 {
                    pixels[base + channel] = UInt8(
                        clamping: Int((Double(pixels[base + channel]) * factor).rounded())
                    )
                }
            }
            index += 1
        }
    }

    private static func makeCGImage(
        pixels: [UInt8],
        width: Int,
        height: Int
    ) -> CGImage? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(pixels) as CFData) else {
            return nil
        }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    // MARK: - Image adjustment

    private static func adjustImage(
        at url: URL,
        target: Double,
        fileManager: FileManager,
        infoCache: inout [String: ThumbnailInfo]
    ) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let sourceType = CGImageSourceGetType(source),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        guard image.bitsPerComponent <= 8,
              image.width > 0,
              image.height > 0,
              image.width * image.height <= 40_000_000 else {
            brightnessLogger.notice(
                "Skipping unsupported image \(url.lastPathComponent, privacy: .public)"
            )
            return nil
        }

        guard let decoded = straightRGBAPixels(from: image, maximumDimension: nil) else {
            return nil
        }
        var pixels = decoded.pixels
        let profile = BrightnessProfile(straightRGBA: pixels)
        guard let parameters = profile.solve(target: target) else {
            return nil
        }

        BrightnessProfile.apply(parameters, toStraightRGBA: &pixels)
        let adjustedBrightness = BrightnessProfile(straightRGBA: pixels).brightness
        let pixelCount = decoded.width * decoded.height
        premultiplyInPlace(&pixels, pixelCount: pixelCount)

        guard let outputImage = makeCGImage(
            pixels: pixels,
            width: decoded.width,
            height: decoded.height
        ) else {
            return nil
        }

        let temporaryURL = url.deletingLastPathComponent()
            .appending(path: ".\(url.lastPathComponent).bright-\(UUID().uuidString).tmp")
        guard let destination = CGImageDestinationCreateWithURL(
            temporaryURL as CFURL,
            sourceType,
            1,
            nil
        ) else {
            brightnessLogger.notice(
                "No encoder for \(url.lastPathComponent, privacy: .public); leaving untouched"
            )
            return nil
        }

        var destinationProperties: [CFString: Any] = [:]
        if (sourceType as String).lowercased().contains("jpeg") {
            destinationProperties[kCGImageDestinationLossyCompressionQuality] = 0.92
        }
        let encodedProperties: CFDictionary? = destinationProperties.isEmpty
            ? nil
            : (destinationProperties as CFDictionary)
        CGImageDestinationAddImage(destination, outputImage, encodedProperties)
        guard CGImageDestinationFinalize(destination) else {
            try? fileManager.removeItem(at: temporaryURL)
            brightnessLogger.error(
                "Failed to encode \(url.lastPathComponent, privacy: .public); leaving untouched"
            )
            return nil
        }

        do {
            _ = try fileManager.replaceItemAt(url, withItemAt: temporaryURL)
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            brightnessLogger.error(
                "Failed to replace \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }

        infoCache[url.standardizedFileURL.path] = ThumbnailInfo(
            width: decoded.width,
            height: decoded.height,
            coverage: 1,
            brightness: adjustedBrightness,
            isSupported: true
        )

        if parameters.whiteMix > 0.0005 {
            return String(
                format: "%.1f -> %.1f (V x%.2f + white %.0f%%)",
                parameters.originalBrightness,
                adjustedBrightness,
                parameters.gain,
                parameters.whiteMix * 100
            )
        }
        return String(
            format: "%.1f -> %.1f (V x%.2f)",
            parameters.originalBrightness,
            adjustedBrightness,
            parameters.gain
        )
    }
}
