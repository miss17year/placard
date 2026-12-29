import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// User-facing brightness presets for the automatic dark-wallpaper lift.
///
/// The Lock Screen Liquid Glass highlight on 8-bit SDR wallpapers switches on
/// between an average brightness of 183 and 184. Every preset aims slightly
/// above that line so a lifted wallpaper still triggers after real-device
/// encoding.
enum WallpaperBrightnessStrength: String, CaseIterable, Identifiable, Sendable {
    case light
    case standard
    case strong

    var id: String { rawValue }

    /// Target alpha-weighted average brightness on a 0...255 scale.
    var targetBrightness: Double {
        switch self {
        case .light: 186
        case .standard: 190
        case .strong: 200
        }
    }

    var title: String {
        switch self {
        case .light: String(localized: "Light (186)")
        case .standard: String(localized: "Standard (190)")
        case .strong: String(localized: "Strong (200)")
        }
    }
}

enum WallpaperBrightnessSettings {
    static let enabledKey = "AutoBrightenWallpapersEnabled"
    static let strengthKey = "AutoBrightenWallpaperStrength"

    /// Brightening is opt-in: it stays off until the user turns it on in
    /// Settings. When off, installed wallpapers are left exactly as packaged.
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? false
    }

    static var strength: WallpaperBrightnessStrength {
        guard let raw = UserDefaults.standard.string(forKey: strengthKey),
              let value = WallpaperBrightnessStrength(rawValue: raw) else {
            return .standard
        }
        return value
    }
}

/// Parameters for the hue/saturation-preserving lift.
///
/// 1. Raise HSV brightness (`V`) by `gain`, capping every pixel at `V = 1`
///    so hue and saturation never drift and no channel clips.
/// 2. If even `V = 1` is not bright enough (mostly black or very saturated
///    dark pixels), gently mix toward white by `whiteMix`. Hue is still kept;
///    only saturation softens, just enough to cross the target.
struct BrightnessLiftParameters: Equatable, Sendable {
    let originalBrightness: Double
    let targetBrightness: Double
    let gain: Double
    let whiteMix: Double

    var summary: String {
        if whiteMix > 0.0005 {
            return String(
                format: "%.1f -> %.1f (V x%.2f + white %.0f%%)",
                originalBrightness,
                targetBrightness,
                gain,
                whiteMix * 100
            )
        }
        return String(
            format: "%.1f -> %.1f (V x%.2f)",
            originalBrightness,
            targetBrightness,
            gain
        )
    }
}

/// Histogram-based brightness analysis for straight (non-premultiplied) RGBA8
/// pixels. Building the profile is one linear pass; evaluating any gain is
/// O(256), which keeps parameter solving fast even for 8 MP wallpapers.
struct BrightnessProfile: Sendable {
    private let weights: [Double]
    private let channelSums: [Double]
    let totalWeight: Double
    let totalChannelSum: Double

    init(straightRGBA pixels: [UInt8]) {
        var weights = [Double](repeating: 0, count: 256)
        var channelSums = [Double](repeating: 0, count: 256)
        var totalWeight = 0.0
        var totalChannelSum = 0.0

        var index = 0
        let count = pixels.count
        while index + 3 < count {
            let alphaByte = pixels[index + 3]
            if alphaByte > 0 {
                let alpha = Double(alphaByte) / 255.0
                let r = pixels[index]
                let g = pixels[index + 1]
                let b = pixels[index + 2]
                let maximum = Int(max(r, max(g, b)))
                let channelMean = (Double(r) + Double(g) + Double(b)) / 3.0
                weights[maximum] += alpha
                channelSums[maximum] += channelMean * alpha
                totalWeight += alpha
                totalChannelSum += channelMean * alpha
            }
            index += 4
        }

        self.weights = weights
        self.channelSums = channelSums
        self.totalWeight = totalWeight
        self.totalChannelSum = totalChannelSum
    }

    /// Alpha-weighted average of `(R + G + B) / 3` on a 0...255 scale.
    var brightness: Double {
        totalWeight > 0 ? totalChannelSum / totalWeight : 0
    }

    /// Brightness reached when every non-black pixel is raised to `V = 1`
    /// while keeping its hue and HSV saturation.
    var maxSaturationPreservingBrightness: Double {
        guard totalWeight > 0 else { return 0 }
        var sum = 0.0
        for maximum in 1...255 where weights[maximum] > 0 {
            sum += channelSums[maximum] * (255.0 / Double(maximum))
        }
        return sum / totalWeight
    }

    /// Brightness after scaling HSV `V` by `gain`, capped at `V = 1`.
    func brightness(afterGain gain: Double) -> Double {
        guard totalWeight > 0 else { return 0 }
        var sum = 0.0
        for maximum in 1...255 where weights[maximum] > 0 {
            let scale = min(gain, 255.0 / Double(maximum))
            sum += channelSums[maximum] * scale
        }
        return sum / totalWeight
    }

    /// Solves the lift parameters for `target`. Returns nil when the image is
    /// already close enough to the target, which also makes repeated imports
    /// idempotent.
    func solve(target: Double, tolerance: Double = 0.75) -> BrightnessLiftParameters? {
        guard totalWeight > 0 else { return nil }
        let original = brightness
        guard original < target - tolerance else { return nil }
        let clampedTarget = min(max(target, 0), 255)

        let maxV = maxSaturationPreservingBrightness
        if clampedTarget <= maxV + 0.001 {
            var low = 1.0
            var high = 255.0
            for _ in 0..<22 {
                let mid = (low + high) / 2
                if brightness(afterGain: mid) < clampedTarget {
                    low = mid
                } else {
                    high = mid
                }
            }
            let gain = (low + high) / 2
            return BrightnessLiftParameters(
                originalBrightness: original,
                targetBrightness: clampedTarget,
                gain: gain,
                whiteMix: 0
            )
        }

        let whiteMix = (clampedTarget - maxV) / max(255.0 - maxV, 0.0001)
        return BrightnessLiftParameters(
            originalBrightness: original,
            targetBrightness: clampedTarget,
            gain: 255,
            whiteMix: min(max(whiteMix, 0), 1)
        )
    }

    /// Applies previously solved parameters to straight RGBA8 pixels in place.
    static func apply(_ parameters: BrightnessLiftParameters, toStraightRGBA pixels: inout [UInt8]) {
        let gain = parameters.gain
        let whiteMix = parameters.whiteMix
        var index = 0
        let count = pixels.count
        while index + 3 < count {
            let alpha = pixels[index + 3]
            if alpha > 0 {
                let r = Double(pixels[index]) / 255.0
                let g = Double(pixels[index + 1]) / 255.0
                let b = Double(pixels[index + 2]) / 255.0
                let maximum = max(r, max(g, b))

                var outR = 0.0
                var outG = 0.0
                var outB = 0.0
                if maximum > 0.000_001 {
                    let scale = min(gain, 1.0 / maximum)
                    outR = r * scale
                    outG = g * scale
                    outB = b * scale
                }
                if whiteMix > 0 {
                    outR = outR * (1 - whiteMix) + whiteMix
                    outG = outG * (1 - whiteMix) + whiteMix
                    outB = outB * (1 - whiteMix) + whiteMix
                }
                pixels[index] = UInt8(clamping: Int((outR * 255.0).rounded()))
                pixels[index + 1] = UInt8(clamping: Int((outG * 255.0).rounded()))
                pixels[index + 2] = UInt8(clamping: Int((outB * 255.0).rounded()))
            }
            index += 4
        }
    }
}

// MARK: - Core Animation layer document parsing

struct CAMLLayerBounds: Equatable, Sendable {
    let width: Double
    let height: Double

    init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    init?(string: String) {
        let parts = string.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
        guard parts.count >= 4,
              let width = Double(parts[2]),
              let height = Double(parts[3]),
              width.isFinite,
              height.isFinite else {
            return nil
        }
        self.width = width
        self.height = height
    }

    /// Treats a layer as covering the canvas when both dimensions are within 15%.
    func covers(_ root: CAMLLayerBounds, tolerance: Double = 0.85) -> Bool {
        guard root.width > 0, root.height > 0 else { return false }
        return width >= root.width * tolerance && height >= root.height * tolerance
    }
}

struct CAMLLayerRecord: Equatable, Sendable {
    let id: String?
    let name: String?
    let bounds: CAMLLayerBounds
    let opacity: Double
    let hidden: Bool
    let backgroundColor: String?
    let imageSources: [String]

    func isFullScreen(relativeTo root: CAMLLayerBounds) -> Bool {
        !hidden && opacity > 0.01 && bounds.covers(root)
    }
}

struct CAMLDocument: Sendable {
    let rootBounds: CAMLLayerBounds
    let layers: [CAMLLayerRecord]

    /// Full-screen, visible image layers in document order, de-duplicated.
    func fullScreenImageSources() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for layer in layers where layer.isFullScreen(relativeTo: rootBounds) {
            for source in layer.imageSources where seen.insert(source).inserted {
                result.append(source)
            }
        }
        return result
    }

    /// Full-screen solid background colors in document order, de-duplicated.
    func fullScreenBackgroundColors() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for layer in layers where layer.isFullScreen(relativeTo: rootBounds) {
            if let color = layer.backgroundColor, seen.insert(color).inserted {
                result.append(color)
            }
        }
        return result
    }
}

enum CAMLParser {
    static func parse(data: Data) -> CAMLDocument? {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), let rootBounds = delegate.rootBounds else { return nil }
        return CAMLDocument(rootBounds: rootBounds, layers: delegate.finishedLayers)
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        struct Frame {
            var id: String?
            var name: String?
            var bounds: CAMLLayerBounds
            var opacity: Double
            var hidden: Bool
            var backgroundColor: String?
            var imageSources: [String]
        }

        var frames: [Frame] = []
        var finishedLayers: [CAMLLayerRecord] = []
        var rootBounds: CAMLLayerBounds?

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if elementName == "CALayer" {
                let bounds = attributeDict["bounds"].flatMap(CAMLLayerBounds.init(string:))
                    ?? CAMLLayerBounds(width: 0, height: 0)
                let opacity = attributeDict["opacity"].flatMap(Double.init) ?? 1
                let hidden = attributeDict["hidden"].map { $0 != "0" && $0.lowercased() != "false" } ?? false
                if rootBounds == nil, bounds.width > 0, bounds.height > 0 {
                    rootBounds = bounds
                }
                frames.append(
                    Frame(
                        id: attributeDict["id"],
                        name: attributeDict["name"],
                        bounds: bounds,
                        opacity: opacity,
                        hidden: hidden,
                        backgroundColor: attributeDict["backgroundColor"],
                        imageSources: []
                    )
                )
            } else if elementName == "CGImage" {
                guard let source = attributeDict["src"], !frames.isEmpty else { return }
                frames[frames.count - 1].imageSources.append(source)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard elementName == "CALayer", let frame = frames.popLast() else { return }
            finishedLayers.append(
                CAMLLayerRecord(
                    id: frame.id,
                    name: frame.name,
                    bounds: frame.bounds,
                    opacity: frame.opacity,
                    hidden: frame.hidden,
                    backgroundColor: frame.backgroundColor,
                    imageSources: frame.imageSources
                )
            )
        }
    }
}

// MARK: - Solid backgroundColor parsing / rewriting

enum WallpaperBrightnessColor {
    /// Parses a Core Animation `backgroundColor` string such as
    /// `"0.898 0.9059 0.9216"` (components are normally 0...1).
    static func brightness(of colorString: String) -> Double? {
        guard let components = components(of: colorString) else { return nil }
        let alpha = components.count >= 4 ? min(max(components[3], 0), 1) : 1
        guard alpha > 0.01 else { return nil }
        let brightness = (components[0] + components[1] + components[2]) / 3.0 * 255.0
        return brightness
    }

    /// Returns the rewritten color (keeping the original component count and
    /// alpha text) when the color is darker than `target`.
    static func adjustedColorString(_ colorString: String, target: Double) -> (old: Double, new: Double, replacement: String)? {
        guard let components = components(of: colorString), components.count >= 3 else { return nil }
        let alpha = components.count >= 4 ? components[3] : 1
        guard alpha > 0.01 else { return nil }
        let oldBrightness = (components[0] + components[1] + components[2]) / 3.0 * 255.0
        guard oldBrightness < target - 0.75 else { return nil }

        let bytes: [UInt8] = [
            UInt8(clamping: Int((min(max(components[0], 0), 1) * 255).rounded())),
            UInt8(clamping: Int((min(max(components[1], 0), 1) * 255).rounded())),
            UInt8(clamping: Int((min(max(components[2], 0), 1) * 255).rounded())),
            255
        ]
        let profile = BrightnessProfile(straightRGBA: bytes)
        guard let parameters = profile.solve(target: target) else { return nil }
        var adjusted = bytes
        BrightnessProfile.apply(parameters, toStraightRGBA: &adjusted)

        let newComponents = [
            max(min(Double(adjusted[0]) / 255.0, 1), 0),
            max(min(Double(adjusted[1]) / 255.0, 1), 0),
            max(min(Double(adjusted[2]) / 255.0, 1), 0)
        ]
        let newBrightness = (newComponents[0] + newComponents[1] + newComponents[2]) / 3.0 * 255.0
        var replacement = newComponents.map { String(format: "%.4f", $0) }.joined(separator: " ")
        if components.count >= 4 {
            replacement += " " + formattedComponent(components[3])
        }
        return (oldBrightness, newBrightness, replacement)
    }

    /// Rewrites dark full-screen `backgroundColor` attributes in a main.caml
    /// document. Used for solid color wallpapers that have no background image.
    static func adjustSolidBackgrounds(in mainCAML: String, target: Double) -> (text: String, changes: [String]) {
        guard let document = CAMLParser.parse(data: Data(mainCAML.utf8)) else {
            return (mainCAML, [])
        }
        var replacements: [String: String] = [:]
        var changes: [String] = []
        for colorString in document.fullScreenBackgroundColors() {
            guard replacements[colorString] == nil,
                  let adjusted = adjustedColorString(colorString, target: target) else {
                continue
            }
            replacements[colorString] = adjusted.replacement
            changes.append(
                String(
                    format: "backgroundColor %.1f -> %.1f",
                    adjusted.old,
                    adjusted.new
                )
            )
        }
        guard !replacements.isEmpty else { return (mainCAML, []) }

        var text = mainCAML
        for (old, new) in replacements {
            text = text.replacingOccurrences(
                of: "backgroundColor=\"\(old)\"",
                with: "backgroundColor=\"\(new)\""
            )
        }
        return (text, changes)
    }

    private static func components(of string: String) -> [Double]? {
        let parts = string.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
        guard parts.count >= 3 else { return nil }
        let values = parts.compactMap { Double($0) }
        guard values.count == parts.count else { return nil }
        return values
    }

    private static func formattedComponent(_ value: Double) -> String {
        String(format: "%.4f", value)
    }
}
