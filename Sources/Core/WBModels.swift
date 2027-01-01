import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Domain Models

struct WBDisplayCalibration: Equatable, Sendable {
    var lo: Int
    var hi: Int
    var gamma: Double
    var inv: Bool
    var bg: Int
    var round: Bool
    var rounding: [Int16]?
}

struct WBDisplaySnapshot: Equatable, Sendable {
    var lo: Int
    var hi: Int
    var inv: Bool
    var midtone: Int // Preserves exact `.magicwb` `bg` range (-100...100)
    var useCalibration: Bool
}

struct WBLane: Identifiable, Equatable, Sendable, Codable {
    var id: UUID = UUID()
    var x: Double
    var end: Double
    var name: String
    var sample: String

    enum CodingKeys: String, CodingKey { case x, end, name, sample }

    init(id: UUID = UUID(), x: Double, end: Double, name: String = "", sample: String = "") {
        self.id = id
        self.x = x
        self.end = end
        self.name = name
        self.sample = sample
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID()
        self.x = try c.decode(Double.self, forKey: .x)
        self.end = try c.decode(Double.self, forKey: .end)
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.sample = try c.decodeIfPresent(String.self, forKey: .sample) ?? ""
    }
}

struct WBMarker: Equatable, Sendable {
    var name: String
    var sourceName: String
    var width: Int
    var height: Int
    var bits: Int
    // Copies made for undo and redo share this immutable allocation.
    let pixelStorageID = UUID()
    let rawPixels: [UInt16]
    var lo: Int
    var hi: Int
    var inv: Bool
    var midtone: Int
    var calibration: WBDisplayCalibration?
    var useCalibration: Bool
    var x: Double
    var y: Double
    var scale: Double
    var alpha: Double // 0...100
    var show: Bool
    var isDerived: Bool
    var sourceHash: String?

    static func maxCenteredScale(width: Int) -> Double { 2e7 / Double(max(1, width)) }

    static func centered(width: Int, height: Int, inWidth: Int, inHeight: Int) -> (scale: Double, x: Double, y: Double) {
        // Fit by height unless that would push the centered origin outside project bounds.
        let scale = min(Double(inHeight) / Double(max(1, height)), maxCenteredScale(width: width))
        return (scale, (Double(inWidth) - Double(width) * scale) / 2,
                (Double(inHeight) - Double(height) * scale) / 2)
    }
}

final class WBContainerSource: Sendable {
    let id = UUID()
    let name: String
    let fileExtension: String
    let bytes: Data
    let sha256: String
    let channelCount: Int
    let decodedBytes: Int
    let isDerived: Bool

    init(name: String, bytes: Data, sha256: String, channelCount: Int, decodedBytes: Int, isDerived: Bool) {
        self.name = name
        self.fileExtension = (name as NSString).pathExtension.lowercased()
        self.bytes = bytes
        self.sha256 = sha256
        self.channelCount = channelCount
        self.decodedBytes = decodedBytes
        self.isDerived = isDerived
    }
}

final class WBZipSource: Sendable {
    let id = UUID()
    let name: String
    let bytes: Data
    let entryCount: Int
    let expandedBytes: Int
    let frameCount: Int
    let decodedBytes: Int
    let skippedForLimits: Bool
    let needsFullRecount: Bool

    init(name: String, bytes: Data, entries: [ZipEntry], frameCount: Int, decodedBytes: Int,
         skippedForLimits: Bool, importBudget: Int) {
        self.name = name
        self.bytes = bytes
        self.entryCount = entries.count
        self.expandedBytes = entries.reduce(0) { $0 + $1.bytes.count }
        self.frameCount = frameCount
        self.decodedBytes = decodedBytes
        self.skippedForLimits = skippedForLimits
        self.needsFullRecount = skippedForLimits && importBudget < WBFileLoader.maxSharedDecodedBytes
    }

    func bundleLimitMessage(results: Int) -> String? {
        if let message = ZipArchive.bundleLimitMessage(sourceFiles: entryCount, results: results) { return message }
        if skippedForLimits && !needsFullRecount {
            return L10n.tr("原压缩包中有图像因容量限制未载入，无法保证重新打开全部结果，请单独导出。")
        }
        if frameCount + results > WBFileLoader.maxWorkspaceFrames {
            return L10n.fmt("原压缩包全部通道和结果图合计超过 %lld 张，请单独导出。", WBFileLoader.maxWorkspaceFrames)
        }
        return nil
    }
}

enum WBAppVersion {
    static var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.1.2"
    }
}

struct WBLaneAnchor: Equatable, Sendable {
    let width: Int
    let lanes: [WBLane]
    let rotationDegrees: Double

    init(width: Int, lanes: [WBLane], rotationDegrees: Double = 0.0) {
        self.width = width
        self.lanes = lanes
        self.rotationDegrees = rotationDegrees
    }
}

struct WBMarkerAnchor: Equatable, Sendable {
    let width: Int
    let height: Int
    let x: Double
    let y: Double
}

struct WBUndoSnapshot: Equatable, Sendable {
    let stateID: Int
    let lo: Int
    let hi: Int
    let inv: Bool
    let midtone: Int
    let useCalibration: Bool
    let rotationDegrees: Double
    let laneAnchor: WBLaneAnchor?
    let markerAnchor: WBMarkerAnchor?
    let marker: WBMarker?
    let lanes: [WBLane]
}

/// Distribution-adaptive monotonic mapping between 16-bit grayscale levels (`0...65535`)
/// and normalized UI slider/histogram positions (`0...1`).
///
/// Regions with denser grayscale pixel population receive proportionally more slider travel
/// for finer precision, while sparse/empty ranges are compressed yet remain fully reachable.
struct WBLevelScale: Equatable, Sendable {
    static let stepCount = 1024
    /// Strictly increasing grayscale levels at uniform positions `k / stepCount` (`0...stepCount`).
    /// `levels[0] == 0.0` and `levels[stepCount] == 65_535.0`.
    let levels: [Double]

    static let linear = WBLevelScale(
        levels: (0...stepCount).map { 65_535.0 * Double($0) / Double(stepCount) }
    )

    static func make(counts: [UInt32], bits: Int, autoLo: Int, autoHi: Int) -> WBLevelScale {
        guard counts.count == 65_536 else { return .linear }
        var totalPixels: UInt64 = 0
        var firstNonZero = -1
        var lastNonZero = -1
        var distinctCount = 0
        for i in 0..<65_536 {
            let c = counts[i]
            if c > 0 {
                totalPixels &+= UInt64(c)
                if firstNonZero < 0 { firstNonZero = i }
                lastNonZero = i
                distinctCount += 1
            }
        }
        guard totalPixels > 0, distinctCount > 1 else { return .linear }

        let activeSpan = autoLo < autoHi ? (autoHi - autoLo) : max(1, lastNonZero - firstNonZero)
        // Bridge 8-bit quantization spacing (257) while preserving fine structure in dim 16-bit exposures.
        let minRadius = bits == 8 ? 129 : 4
        let radius = max(minRadius, min(256, activeSpan / 32))

        var prefix = [UInt64](repeating: 0, count: 65_537)
        for i in 0..<65_536 {
            prefix[i + 1] = prefix[i] &+ UInt64(counts[i])
        }

        let invTotal = 1.0 / Double(totalPixels)
        var raw = [Double](repeating: 0, count: 65_535)
        var rawSum = 0.0
        for i in 0..<65_535 {
            let a = max(0, i - radius)
            let b = min(65_535, i + 1 + radius)
            let localMass = Double(prefix[b + 1] &- prefix[a]) * invTotal
            let localDensity = localMass / Double(b - a + 1)
            let w = localDensity.squareRoot()
            raw[i] = w
            rawSum += w
        }
        guard rawSum > 0 else { return .linear }

        // 88% pixel-density-weighted travel + at least 12% uniform floor across 0...65535.
        // Per-step cap (0.4%) prevents narrow spikes or black borders from creating sticky dead zones.
        let linearFloor = 0.12
        let densityShare = 1.0 - linearFloor
        let maxStepWeight = 0.004
        let scaleFactor = densityShare / rawSum

        var weighted = [Double](repeating: 0, count: 65_535)
        var usedWeight = 0.0
        for i in 0..<65_535 {
            let w = min(raw[i] * scaleFactor, maxStepWeight)
            weighted[i] = w
            usedWeight += w
        }
        let remainder = max(linearFloor, 1.0 - usedWeight)
        let uniformStep = remainder / 65_535.0
        let totalWeight = usedWeight + remainder

        var pos = [Double](repeating: 0, count: 65_536)
        var acc = 0.0
        for i in 0..<65_535 {
            acc += weighted[i] + uniformStep
            pos[i + 1] = acc / totalWeight
        }
        pos[65_535] = 1.0

        var knots = [Double](repeating: 0, count: stepCount + 1)
        knots[0] = 0.0
        knots[stepCount] = 65_535.0
        var j = 0
        for k in 1..<stepCount {
            let t = Double(k) / Double(stepCount)
            while j < 65_534 && pos[j + 1] < t {
                j += 1
            }
            let seg = pos[j + 1] - pos[j]
            let frac = seg > 0 ? min(1.0, max(0.0, (t - pos[j]) / seg)) : 0.0
            knots[k] = Double(j) + frac
        }
        return WBLevelScale(levels: knots)
    }

    func continuousLevel(for position: Double) -> Double {
        guard position > 0 else { return 0 }
        guard position < 1 else { return 65_535 }
        let u = position * Double(Self.stepCount)
        let idx = min(Self.stepCount - 1, max(0, Int(u)))
        let frac = u - Double(idx)
        return levels[idx] + frac * (levels[idx + 1] - levels[idx])
    }

    func level(for position: Double) -> Int {
        min(65_535, max(0, Int(continuousLevel(for: position).rounded())))
    }

    func position(for level: Int) -> Double {
        let v = Double(min(65_535, max(0, level)))
        guard v > 0 else { return 0 }
        guard v < 65_535 else { return 1 }
        var lo = 0
        var hi = Self.stepCount
        while lo < hi {
            let mid = (lo + hi) >> 1
            if levels[mid] < v {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        guard lo > 0 else { return 0 }
        let a = levels[lo - 1]
        let b = levels[lo]
        let frac = b > a ? (v - a) / (b - a) : 0.0
        return min(1.0, max(0.0, (Double(lo - 1) + frac) / Double(Self.stepCount)))
    }
}

/// Immutable raw pixels + non-destructive global display, marker, and lane annotations.
/// Local pixel editing (dodge/burn brushes) is intentionally absent.
struct WBFrame: Identifiable, Sendable {
    let id: UUID
    let name: String
    let sourceName: String
    let sourceURL: URL?
    let formatLabel: String
    let width: Int
    let height: Int
    let bits: Int
    /// Immutable sensor or imported grayscale samples (0...65535). Never mutated in place.
    let rawPixels: [UInt16]
    let borderFillValue: UInt16
    let histogramBins: [Double] // 128 adaptive bins aligned to `levelScale`
    let levelScale: WBLevelScale
    let autoLo: Int
    let autoHi: Int
    let initialDisplay: WBDisplaySnapshot
    let calibration: WBDisplayCalibration?
    let container: WBContainerSource?
    fileprivate(set) var archive: WBZipSource?
    let channelIndex: Int
    let originalArchivePath: String?
    let isDerived: Bool
    let isUnmodifiedSensorSource: Bool
    let canExportDerivedFCZ: Bool
    let sourceHash: String?

    var lo: Int
    var hi: Int
    var displayInverted: Bool
    var midtone: Int // -100...100
    var useCalibration: Bool
    /// Continuous clockwise rotation angle in `[-180.0, 180.0]` degrees (`0.1°` precision).
    /// Exact multiples of 90° (`0°, ±90°, ±180°`) execute lossless pixel permutation.
    var rotationDegrees: Double = 0.0
    /// Unclipped lane baseline preserved across repeated discrete or continuous rotations.
    var laneAnchor: WBLaneAnchor? = nil
    /// Unclipped marker position baseline preserved across repeated rotations.
    var markerAnchor: WBMarkerAnchor? = nil
    var marker: WBMarker?
    var lanes: [WBLane]
    var stateID: Int = 0
    var savedStateID: Int = 0
    var past: [WBUndoSnapshot] = []
    var future: [WBUndoSnapshot] = []

    var isDirty: Bool { stateID != savedStateID }

    var isRotated: Bool {
        WBDisplayEngine.normalizeRotation(rotationDegrees) != 0.0
    }

    var isLosslessRotation: Bool {
        WBDisplayEngine.exactQuarterTurns(for: rotationDegrees) != nil
    }

    var displaySize: (width: Int, height: Int) {
        WBDisplayEngine.rotatedSize(
            width: width,
            height: height,
            rotationDegrees: rotationDegrees
        )
    }

    var displayWidth: Int { displaySize.width }
    var displayHeight: Int { displaySize.height }

    /// Canonical signed clockwise rotation angle in `(-180, 180]` degrees (`0.1°` precision).
    var totalRotationDegrees: Double {
        let d = WBDisplayEngine.normalizeRotation(rotationDegrees)
        return d == -180.0 ? 180.0 : d
    }

    var formattedTotalRotation: String {
        let deg = totalRotationDegrees
        if abs(deg - deg.rounded()) < 0.05 {
            return "\(Int(deg.rounded()))°"
        }
        return String(format: "%.1f°", deg)
    }

    var unrotatedDisplaySignature: String {
        "\(lo):\(hi):\(displayInverted):\(midtone):\(useCalibration)"
    }

    var displaySignature: String {
        let rotKey = Int((totalRotationDegrees * 10.0).rounded())
        return "\(unrotatedDisplaySignature):\(rotKey)"
    }

    func snapshot() -> WBUndoSnapshot {
        WBUndoSnapshot(
            stateID: stateID,
            lo: lo,
            hi: hi,
            inv: displayInverted,
            midtone: midtone,
            useCalibration: useCalibration,
            rotationDegrees: rotationDegrees,
            laneAnchor: laneAnchor,
            markerAnchor: markerAnchor,
            marker: marker,
            lanes: lanes
        )
    }

    mutating func restore(_ snap: WBUndoSnapshot) {
        stateID = snap.stateID
        lo = snap.lo
        hi = snap.hi
        displayInverted = snap.inv
        midtone = snap.midtone
        useCalibration = snap.useCalibration
        rotationDegrees = snap.rotationDegrees
        laneAnchor = snap.laneAnchor
        markerAnchor = snap.markerAnchor
        marker = snap.marker
        lanes = snap.lanes
    }

    func currentViewCalibration() -> WBDisplayCalibration {
        let s = calibration
        let changed = s == nil || !useCalibration || lo != s!.lo || hi != s!.hi || midtone != 0 || displayInverted != s!.inv
        return WBDisplayCalibration(
            lo: lo,
            hi: hi,
            gamma: (s != nil && useCalibration) ? s!.gamma : 1.0,
            inv: displayInverted,
            bg: midtone,
            round: (s?.round ?? false) || changed,
            rounding: nil
        )
    }
}

struct WBImportResult: Sendable {
    var frames: [WBFrame]
    var warnings: [String]
    var skippedLocalEditsCount: Int = 0
    var skippedSimulationCount: Int = 0
    var mustSaveAsNewProject: Bool = false
    var isExperimentalCLX: Bool { frames.contains { $0.container?.fileExtension == "clx" } }
}

// MARK: - Display Pipeline & Rendering

enum WBDisplayEngine {
    static func computeDistribution(_ pixels: [UInt16], bits: Int = 16) -> (lo: Int, hi: Int, bins: [Double], scale: WBLevelScale) {
        var counts = [UInt32](repeating: 0, count: 65_536)
        for v in pixels {
            counts[Int(v)] &+= 1
        }
        let cut = UInt32(Double(pixels.count) * 0.001)
        var lo = 0
        var sum: UInt32 = 0
        while lo < 65_535 {
            sum &+= counts[lo]
            if sum > cut { break }
            lo += 1
        }
        var hi = 65_535
        sum = 0
        while hi > 0 {
            sum &+= counts[hi]
            if sum > cut { break }
            hi -= 1
        }
        if lo >= hi {
            lo = 0
            hi = 65_535
        }
        let scale = WBLevelScale.make(counts: counts, bits: bits, autoLo: lo, autoHi: hi)
        var prefix = [UInt64](repeating: 0, count: 65_537)
        for i in 0..<65_536 {
            prefix[i + 1] = prefix[i] &+ UInt64(counts[i])
        }
        var edges = [Int](repeating: 0, count: 129)
        edges[0] = 0
        edges[128] = 65_536
        for b in 1..<128 {
            let rawEdge = Int(scale.continuousLevel(for: Double(b) / 128.0).rounded())
            edges[b] = max(edges[b - 1] + 1, min(65_536 - (128 - b), rawEdge))
        }
        var bins = [Double](repeating: 0, count: 128)
        for b in 0..<128 {
            var loIdx = edges[b]
            var hiExclusive = edges[b + 1]
            if bits == 8 && (hiExclusive - loIdx) < 257 {
                let mid = (loIdx + hiExclusive) / 2
                loIdx = max(0, min(65_536 - 257, mid - 128))
                hiExclusive = loIdx + 257
            }
            let countInRange = prefix[hiExclusive] &- prefix[loIdx]
            let width = Double(max(1, hiExclusive - loIdx))
            bins[b] = (Double(countInRange) / width) * 512.0
        }
        return (lo, hi, bins, scale)
    }

    /// Exact Magic WB monotonic display pipeline:
    /// 1. Window normalize [lo, hi] -> [0, 1]
    /// 2. Instrument gamma (when active)
    /// 3. Polarity invert (when active)
    /// 4. Global midtone curve 2^(-midtone / 70)
    static func grayMap(
        lo: Int,
        hi: Int,
        inv: Bool,
        midtone: Int,
        calibration: WBDisplayCalibration?,
        useCalibration: Bool
    ) -> [UInt16] {
        var out = [UInt16](repeating: 0, count: 65_536)
        let span = Double(max(1, hi - lo))
        let instGamma = (useCalibration ? calibration?.gamma : nil) ?? 1.0
        let midGamma = pow(2.0, -Double(midtone) / 70.0)
        for i in 0..<65_536 {
            var v = min(1.0, max(0.0, Double(i - lo) / span))
            if instGamma != 1.0 { v = pow(v, instGamma) }
            if inv { v = 1.0 - v }
            if midGamma != 1.0 { v = pow(v, midGamma) }
            out[i] = UInt16(min(65535.0, max(0.0, (65535.0 * v).rounded())))
        }
        return out
    }

    static func grayMap(for frame: WBFrame, original: Bool = false) -> [UInt16] {
        if original {
            let initD = frame.initialDisplay
            return grayMap(
                lo: initD.lo,
                hi: initD.hi,
                inv: initD.inv,
                midtone: initD.midtone,
                calibration: frame.calibration,
                useCalibration: frame.calibration != nil
            )
        }
        return grayMap(
            lo: frame.lo,
            hi: frame.hi,
            inv: frame.displayInverted,
            midtone: frame.midtone,
            calibration: frame.calibration,
            useCalibration: frame.useCalibration
        )
    }

    static func grayMap(for marker: WBMarker) -> [UInt16] {
        grayMap(
            lo: marker.lo,
            hi: marker.hi,
            inv: marker.inv,
            midtone: marker.midtone,
            calibration: marker.calibration,
            useCalibration: marker.useCalibration
        )
    }

    static func screenMap(
        lo: Int,
        hi: Int,
        inv: Bool,
        midtone: Int,
        bits: Int,
        hasContainer: Bool,
        calibration: WBDisplayCalibration?,
        useCalibration: Bool,
        grayMap lut: [UInt16]
    ) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 65_536)
        let useAnchors = calibration != nil &&
            !calibration!.round &&
            useCalibration &&
            lo == calibration!.lo &&
            hi == calibration!.hi &&
            midtone == 0 &&
            inv == calibration!.inv

        if !useAnchors {
            for i in 0..<65_536 {
                out[i] = UInt8((Int(lut[i]) + 128) / 257)
            }
        } else if let s = calibration {
            let anchors = s.rounding
            var last = s.inv ? 255 : 0
            var first = 0
            for i in 0..<65_536 {
                if let a = anchors?[i], a >= 0 {
                    let g = Int(a)
                    out[i] = UInt8(g)
                    last = g
                    first = i + 1
                } else {
                    let level = FCZCodec.calibratedLevel(i, calibration: s) >> 8
                    let g = s.inv ? min(last, level) : max(last, level)
                    out[i] = UInt8(min(255, max(0, g)))
                }
            }
            if let anchors {
                var next = s.inv ? 0 : 255
                var i = first - 1
                while i >= 0 {
                    let a = anchors[i]
                    if a >= 0 {
                        next = Int(a)
                    } else {
                        let cur = Int(out[i])
                        out[i] = UInt8(s.inv ? max(next, cur) : min(next, cur))
                    }
                    i -= 1
                }
            }
        }

        if bits == 8 && hasContainer {
            var snapped = [UInt8](repeating: 0, count: 65_536)
            for i in 0..<65_536 {
                let idx = min(65_535, ((i + 128) / 257) * 257)
                snapped[i] = out[idx]
            }
            out = snapped
        }
        return out
    }

    static func screenMap(for frame: WBFrame, grayMap lut: [UInt16], original: Bool = false) -> [UInt8] {
        let d = original ? frame.initialDisplay : WBDisplaySnapshot(
            lo: frame.lo, hi: frame.hi, inv: frame.displayInverted, midtone: frame.midtone, useCalibration: frame.useCalibration
        )
        return screenMap(
            lo: d.lo,
            hi: d.hi,
            inv: d.inv,
            midtone: d.midtone,
            bits: frame.bits,
            hasContainer: frame.container != nil,
            calibration: frame.calibration,
            useCalibration: original ? (frame.calibration != nil) : d.useCalibration,
            grayMap: lut
        )
    }

    static func renderCGImage(width w: Int, height h: Int, pixels: [UInt16], screen: [UInt8]) -> CGImage? {
        guard w > 0, h > 0, pixels.count == w * h else { return nil }
        var bytes = Data(count: w * h)
        bytes.withUnsafeMutableBytes { buf in
            let dst = buf.bindMemory(to: UInt8.self)
            for i in 0..<pixels.count {
                dst[i] = screen[Int(pixels[i])]
            }
        }
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        let cs = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2) ?? CGColorSpaceCreateDeviceGray()
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: w,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    // MARK: - Non-Destructive Free Rotation Geometry & 16-bit Resampling

    /// Normalizes any finite clockwise angle into `[-180.0, 180.0]` at `0.1°` precision,
    /// preserving `-180.0` when directly specified so full-range sliders never jump across endpoints.
    static func normalizeRotation(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0.0 }
        var d = degrees.truncatingRemainder(dividingBy: 360.0)
        if d > 180.0 { d -= 360.0 }
        if d < -180.0 { d += 360.0 }
        let rounded = (d * 10.0).rounded() / 10.0
        if abs(rounded) < 0.05 { return 0.0 }
        if abs(rounded - 180.0) < 0.05 { return 180.0 }
        if abs(rounded + 180.0) < 0.05 { return -180.0 }
        return rounded
    }

    /// Returns `0, 1, 2, 3` (clockwise 90° turns) when `degrees` is an exact orthogonal multiple, else `nil`.
    static func exactQuarterTurns(for degrees: Double) -> Int? {
        let d = normalizeRotation(degrees)
        if d == 0.0 { return 0 }
        if d == 90.0 { return 1 }
        if d == 180.0 || d == -180.0 { return 2 }
        if d == -90.0 { return 3 }
        return nil
    }

    /// Computes median of outer perimeter pixels so arbitrary-angle corner fill blends naturally
    /// with either bright-background or dark-chemiluminescence membranes across invert/level changes.
    static func computeBorderMedian(width w: Int, height h: Int, pixels: [UInt16]) -> UInt16 {
        guard w > 0, h > 0, pixels.count == w * h else { return 0 }
        var samples: [UInt16] = []
        let stepX = max(1, w / 512)
        let stepY = max(1, h / 512)
        samples.reserveCapacity(min(2048, 2 * (w / stepX + h / stepY) + 4))
        for x in stride(from: 0, to: w, by: stepX) {
            samples.append(pixels[x])
            if h > 1 { samples.append(pixels[(h - 1) * w + x]) }
        }
        if h > 2 {
            for y in stride(from: 1, to: h - 1, by: stepY) {
                samples.append(pixels[y * w])
                if w > 1 { samples.append(pixels[y * w + (w - 1)]) }
            }
        }
        guard !samples.isEmpty else { return 0 }
        samples.sort()
        return samples[samples.count / 2]
    }

    /// Projects unclipped anchor lanes cleanly to `toWidth` without cumulative rounding drift.
    /// Mirrors horizontal lane positions when the net rotation crosses beyond 90° (e.g., 180° flips
    /// or 5° followed by 180°) so left/right sample identities stay aligned with pixels.
    static func projectLanes(
        _ lanes: [WBLane],
        fromWidth: Int,
        toWidth: Int,
        fromRotation: Double = 0.0,
        toRotation: Double = 0.0
    ) -> [WBLane] {
        guard !lanes.isEmpty else { return [] }
        let delta = normalizeRotation(toRotation - fromRotation)
        let flipHorizontal = abs(delta) > 90.0 + 1e-6
        guard toWidth != fromWidth || flipHorizontal else { return lanes }
        let maxW = Double(toWidth)
        let dx = Double(toWidth - fromWidth) / 2.0
        var projected: [WBLane] = lanes.compactMap { lane in
            let span = min(maxW, max(2.0, lane.end - lane.x))
            let unflippedX = min(maxW - span, max(0.0, (lane.x + dx).rounded()))
            let unflippedEnd = min(maxW, unflippedX + span)
            let shiftedX = flipHorizontal ? (maxW - unflippedEnd) : unflippedX
            let shiftedEnd = flipHorizontal ? (maxW - unflippedX) : unflippedEnd
            guard shiftedEnd - shiftedX >= 2.0 else { return nil }
            var updated = lane
            updated.x = shiftedX
            updated.end = shiftedEnd
            return updated
        }
        if flipHorizontal {
            projected.sort { $0.x < $1.x }
        }
        return projected
    }

    /// Returns the exact bounding box for `rotationDegrees`, or `nil` if the rotated canvas
    /// exceeds the 65,536-px side limit or `RasterCodec.maxGrayPixels` memory budget.
    static func validatedRotatedSize(width w: Int, height h: Int, rotationDegrees: Double) -> (width: Int, height: Int)? {
        guard w > 0, h > 0, w <= 65_536, h <= 65_536, w * h <= RasterCodec.maxGrayPixels else { return nil }
        let deg = normalizeRotation(rotationDegrees)
        if let turns = exactQuarterTurns(for: deg) {
            return (turns % 2 == 1) ? (h, w) : (w, h)
        }
        let rad = abs(deg) * .pi / 180.0
        let c = abs(cos(rad))
        let s = abs(sin(rad))
        let outW = max(1, Int(ceil(Double(w) * c + Double(h) * s)))
        let outH = max(1, Int(ceil(Double(w) * s + Double(h) * c)))
        guard outW <= 65_536, outH <= 65_536, outW * outH <= RasterCodec.maxGrayPixels else {
            return nil
        }
        return (outW, outH)
    }

    static func rotatedSize(width w: Int, height h: Int, rotationDegrees: Double) -> (width: Int, height: Int) {
        validatedRotatedSize(width: w, height: h, rotationDegrees: rotationDegrees) ?? (w, h)
    }

    /// Maps a display coordinate `(dx, dy)` in the rotated frame back to source pixel `(sx, sy)`,
    /// or `nil` when pointing at an exposed corner fill region outside the original membrane.
    static func sourceCoordinate(
        displayX dx: Int,
        displayY dy: Int,
        width w: Int,
        height h: Int,
        rotationDegrees: Double
    ) -> (x: Int, y: Int)? {
        let deg = normalizeRotation(rotationDegrees)
        let size = rotatedSize(width: w, height: h, rotationDegrees: deg)
        guard dx >= 0, dx < size.width, dy >= 0, dy < size.height else { return nil }
        if let turns = exactQuarterTurns(for: deg) {
            switch turns {
            case 0: return (dx, dy)
            case 1: return (dy, h - 1 - dx)
            case 2: return (w - 1 - dx, h - 1 - dy)
            default: return (w - 1 - dy, dx)
            }
        }
        let rad = deg * .pi / 180.0
        let cosA = cos(rad)
        let sinA = sin(rad)
        let fx = Double(dx) - Double(size.width - 1) * 0.5
        let fy = Double(dy) - Double(size.height - 1) * 0.5
        let sx = Int((Double(w - 1) * 0.5 + fx * cosA + fy * sinA).rounded())
        let sy = Int((Double(h - 1) * 0.5 - fx * sinA + fy * cosA).rounded())
        guard sx >= 0, sx < w, sy >= 0, sy < h else { return nil }
        return (sx, sy)
    }

    /// Non-destructively rotates 16-bit raw pixels directly from immutable source data.
    /// Exact 90° multiples use lossless integer permutation; arbitrary angles use 16-bit bilinear sampling
    /// with anti-aliased blending against `borderFill` at the outer boundary.
    static func rotatedRawPixels(
        width w: Int,
        height h: Int,
        pixels: [UInt16],
        rotationDegrees: Double,
        borderFill: UInt16
    ) -> (width: Int, height: Int, pixels: [UInt16]) {
        guard w > 0, h > 0, pixels.count == w * h else { return (w, h, pixels) }
        let deg = normalizeRotation(rotationDegrees)
        if deg == 0.0 {
            return (w, h, pixels)
        }
        let (outW, outH) = rotatedSize(width: w, height: h, rotationDegrees: deg)
        var out = [UInt16](repeating: borderFill, count: outW * outH)

        pixels.withUnsafeBufferPointer { srcBuf in
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                if let turns = exactQuarterTurns(for: deg) {
                    switch turns {
                    case 1: // 90° CW: (dx, dy) <- (dy, h - 1 - dx)
                        for dy in 0..<outH {
                            let rowOff = dy * outW
                            for dx in 0..<outW {
                                dst[rowOff + dx] = src[(h - 1 - dx) * w + dy]
                            }
                        }
                    case 2: // 180°
                        let last = w * h - 1
                        for i in 0..<(w * h) {
                            dst[i] = src[last - i]
                        }
                    default: // 270° CW (90° CCW): (dx, dy) <- (w - 1 - dy, dx)
                        for dy in 0..<outH {
                            let rowOff = dy * outW
                            let sx = w - 1 - dy
                            for dx in 0..<outW {
                                dst[rowOff + dx] = src[dx * w + sx]
                            }
                        }
                    }
                    return
                }

                let rad = deg * .pi / 180.0
                let cosA = cos(rad)
                let sinA = sin(rad)
                let srcCx = Double(w - 1) * 0.5
                let srcCy = Double(h - 1) * 0.5
                let dstCx = Double(outW - 1) * 0.5
                let dstCy = Double(outH - 1) * 0.5
                let fillD = Double(borderFill)
                let wm1 = w - 1
                let hm1 = h - 1

                for dy in 0..<outH {
                    let fy = Double(dy) - dstCy
                    var sx = srcCx - dstCx * cosA + fy * sinA
                    var sy = srcCy + dstCx * sinA + fy * cosA
                    let rowOff = dy * outW
                    for dx in 0..<outW {
                        let x0 = Int(floor(sx))
                        let y0 = Int(floor(sy))
                        if x0 >= 0 && x0 < wm1 && y0 >= 0 && y0 < hm1 {
                            let tx = sx - Double(x0)
                            let ty = sy - Double(y0)
                            let p0 = y0 * w + x0
                            let top = Double(src[p0]) + tx * (Double(src[p0 + 1]) - Double(src[p0]))
                            let bot = Double(src[p0 + w]) + tx * (Double(src[p0 + w + 1]) - Double(src[p0 + w]))
                            let v = top + ty * (bot - top)
                            dst[rowOff + dx] = UInt16(min(65_535.0, max(0.0, v.rounded())))
                        } else if x0 >= -1 && x0 <= wm1 && y0 >= -1 && y0 <= hm1 {
                            let tx = sx - Double(x0)
                            let ty = sy - Double(y0)
                            let s00 = (x0 >= 0 && y0 >= 0) ? Double(src[y0 * w + x0]) : fillD
                            let s10 = (x0 + 1 < w && y0 >= 0) ? Double(src[y0 * w + x0 + 1]) : fillD
                            let s01 = (x0 >= 0 && y0 + 1 < h) ? Double(src[(y0 + 1) * w + x0]) : fillD
                            let s11 = (x0 + 1 < w && y0 + 1 < h) ? Double(src[(y0 + 1) * w + x0 + 1]) : fillD
                            let top = s00 + tx * (s10 - s00)
                            let bot = s01 + tx * (s11 - s01)
                            let v = top + ty * (bot - top)
                            dst[rowOff + dx] = UInt16(min(65_535.0, max(0.0, v.rounded())))
                        }
                        sx += cosA
                        sy -= sinA
                    }
                }
            }
        }
        return (outW, outH, out)
    }

    static func renderRotatedCGImage(
        width w: Int,
        height h: Int,
        pixels: [UInt16],
        screen: [UInt8],
        rotationDegrees: Double,
        borderFill: UInt16
    ) -> CGImage? {
        let deg = normalizeRotation(rotationDegrees)
        if deg == 0.0 {
            return renderCGImage(width: w, height: h, pixels: pixels, screen: screen)
        }
        guard w > 0, h > 0, pixels.count == w * h else { return nil }
        let (outW, outH) = rotatedSize(width: w, height: h, rotationDegrees: deg)
        var bytes = Data(count: outW * outH)
        let fillByte = screen[Int(borderFill)]
        bytes.withUnsafeMutableBytes { buf in
            let dst = buf.bindMemory(to: UInt8.self)
            pixels.withUnsafeBufferPointer { srcBuf in
                screen.withUnsafeBufferPointer { lutBuf in
                    guard let src = srcBuf.baseAddress, let lut = lutBuf.baseAddress, let dstBase = dst.baseAddress else { return }
                    if let turns = exactQuarterTurns(for: deg) {
                        switch turns {
                        case 1:
                            for dy in 0..<outH {
                                let rowOff = dy * outW
                                for dx in 0..<outW {
                                    dstBase[rowOff + dx] = lut[Int(src[(h - 1 - dx) * w + dy])]
                                }
                            }
                        case 2:
                            let last = w * h - 1
                            for i in 0..<(w * h) {
                                dstBase[i] = lut[Int(src[last - i])]
                            }
                        default:
                            for dy in 0..<outH {
                                let rowOff = dy * outW
                                let sx = w - 1 - dy
                                for dx in 0..<outW {
                                    dstBase[rowOff + dx] = lut[Int(src[dx * w + sx])]
                                }
                            }
                        }
                        return
                    }

                    let rad = deg * .pi / 180.0
                    let cosA = cos(rad)
                    let sinA = sin(rad)
                    let srcCx = Double(w - 1) * 0.5
                    let srcCy = Double(h - 1) * 0.5
                    let dstCx = Double(outW - 1) * 0.5
                    let dstCy = Double(outH - 1) * 0.5
                    let fillD = Double(borderFill)
                    let wm1 = w - 1
                    let hm1 = h - 1

                    for dy in 0..<outH {
                        let fy = Double(dy) - dstCy
                        var sx = srcCx - dstCx * cosA + fy * sinA
                        var sy = srcCy + dstCx * sinA + fy * cosA
                        let rowOff = dy * outW
                        for dx in 0..<outW {
                            let x0 = Int(floor(sx))
                            let y0 = Int(floor(sy))
                            if x0 >= 0 && x0 < wm1 && y0 >= 0 && y0 < hm1 {
                                let tx = sx - Double(x0)
                                let ty = sy - Double(y0)
                                let p0 = y0 * w + x0
                                let top = Double(src[p0]) + tx * (Double(src[p0 + 1]) - Double(src[p0]))
                                let bot = Double(src[p0 + w]) + tx * (Double(src[p0 + w + 1]) - Double(src[p0 + w]))
                                let v = top + ty * (bot - top)
                                dstBase[rowOff + dx] = lut[min(65_535, max(0, Int(v.rounded())))]
                            } else if x0 >= -1 && x0 <= wm1 && y0 >= -1 && y0 <= hm1 {
                                let tx = sx - Double(x0)
                                let ty = sy - Double(y0)
                                let s00 = (x0 >= 0 && y0 >= 0) ? Double(src[y0 * w + x0]) : fillD
                                let s10 = (x0 + 1 < w && y0 >= 0) ? Double(src[y0 * w + x0 + 1]) : fillD
                                let s01 = (x0 >= 0 && y0 + 1 < h) ? Double(src[(y0 + 1) * w + x0]) : fillD
                                let s11 = (x0 + 1 < w && y0 + 1 < h) ? Double(src[(y0 + 1) * w + x0 + 1]) : fillD
                                let top = s00 + tx * (s10 - s00)
                                let bot = s01 + tx * (s11 - s01)
                                let v = top + ty * (bot - top)
                                dstBase[rowOff + dx] = lut[min(65_535, max(0, Int(v.rounded())))]
                            } else {
                                dstBase[rowOff + dx] = fillByte
                            }
                            sx += cosA
                            sy -= sinA
                        }
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        let cs = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2) ?? CGColorSpaceCreateDeviceGray()
        return CGImage(
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: outW,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    static func renderFrame(_ frame: WBFrame, original: Bool = false) -> CGImage? {
        let lut = grayMap(for: frame, original: original)
        let screen = screenMap(for: frame, grayMap: lut, original: original)
        if original {
            return renderCGImage(width: frame.width, height: frame.height, pixels: frame.rawPixels, screen: screen)
        }
        return renderRotatedCGImage(
            width: frame.width,
            height: frame.height,
            pixels: frame.rawPixels,
            screen: screen,
            rotationDegrees: frame.rotationDegrees,
            borderFill: frame.borderFillValue
        )
    }

    /// Renders both the exact rotated image and the unrotated base display image + corner fill byte
    /// so interactive free-rotation dragging can preview at 120 FPS on the GPU without lag.
    static func renderFramePreviewBundle(
        _ frame: WBFrame,
        includeUnrotated: Bool
    ) -> (image: CGImage?, unrotated: CGImage?, borderFillByte: UInt8) {
        let lut = grayMap(for: frame, original: false)
        let screen = screenMap(for: frame, grayMap: lut, original: false)
        let fillByte = screen[Int(frame.borderFillValue)]
        if !frame.isRotated {
            let img = renderCGImage(width: frame.width, height: frame.height, pixels: frame.rawPixels, screen: screen)
            return (img, img, fillByte)
        }
        let rotated = renderRotatedCGImage(
            width: frame.width,
            height: frame.height,
            pixels: frame.rawPixels,
            screen: screen,
            rotationDegrees: frame.rotationDegrees,
            borderFill: frame.borderFillValue
        )
        let base = includeUnrotated
            ? renderCGImage(width: frame.width, height: frame.height, pixels: frame.rawPixels, screen: screen)
            : nil
        return (rotated, base, fillByte)
    }

    static func renderMarker(_ marker: WBMarker) -> CGImage? {
        let lut = grayMap(for: marker)
        let screen = screenMap(
            lo: marker.lo,
            hi: marker.hi,
            inv: marker.inv,
            midtone: marker.midtone,
            bits: marker.bits,
            hasContainer: false,
            calibration: marker.calibration,
            useCalibration: marker.useCalibration,
            grayMap: lut
        )
        return renderCGImage(width: marker.width, height: marker.height, pixels: marker.rawPixels, screen: screen)
    }

    /// Direct-downsamples a grayscale thumbnail directly from `rawPixels` + `screen` LUT with exact
    /// rotation/orientation and up to 4x4 stratified box supersampling, avoiding full-resolution allocation.
    static func renderThumbnail(_ frame: WBFrame, maxSide: Int = 96) -> CGImage? {
        let w = frame.width
        let h = frame.height
        guard w > 0, h > 0, frame.rawPixels.count == w * h else { return nil }

        let deg = normalizeRotation(frame.rotationDegrees)
        let (fw, fh) = rotatedSize(width: w, height: h, rotationDegrees: deg)
        guard fw > 0, fh > 0 else { return nil }

        let clampedMax = max(1, maxSide)
        let scale = min(Double(clampedMax) / Double(fw), Double(clampedMax) / Double(fh), 1.0)
        let tw = max(1, Int((Double(fw) * scale).rounded()))
        let th = max(1, Int((Double(fh) * scale).rounded()))

        let lut = grayMap(for: frame, original: false)
        let screen = screenMap(for: frame, grayMap: lut, original: false)
        let fillByte = screen[Int(frame.borderFillValue)]
        let fillD = Double(frame.borderFillValue)

        let stepX = Double(fw) / Double(tw)
        let stepY = Double(fh) / Double(th)
        let samplesX = max(1, min(4, Int(ceil(stepX))))
        let samplesY = max(1, min(4, Int(ceil(stepY))))
        let sampleCount = samplesX * samplesY

        let turns = exactQuarterTurns(for: deg)
        let rad = deg * .pi / 180.0
        let cosA = cos(rad)
        let sinA = sin(rad)
        let srcCx = Double(w - 1) * 0.5
        let srcCy = Double(h - 1) * 0.5
        let dstCx = Double(fw - 1) * 0.5
        let dstCy = Double(fh - 1) * 0.5
        let wm1 = w - 1
        let hm1 = h - 1

        var bytes = Data(count: tw * th)
        bytes.withUnsafeMutableBytes { buf in
            let dst = buf.bindMemory(to: UInt8.self)
            frame.rawPixels.withUnsafeBufferPointer { srcBuf in
                screen.withUnsafeBufferPointer { lutBuf in
                    guard let src = srcBuf.baseAddress, let lutPtr = lutBuf.baseAddress, let dstBase = dst.baseAddress else { return }

                    for ty in 0..<th {
                        let rowOff = ty * tw
                        for tx in 0..<tw {
                            var sum = 0
                            for syIdx in 0..<samplesY {
                                let uy = (Double(ty) + (Double(syIdx) + 0.5) / Double(samplesY)) * stepY
                                for sxIdx in 0..<samplesX {
                                    let ux = (Double(tx) + (Double(sxIdx) + 0.5) / Double(samplesX)) * stepX
                                    let byteVal: UInt8
                                    if let turns {
                                        let dx = min(fw - 1, max(0, Int(floor(ux))))
                                        let dy = min(fh - 1, max(0, Int(floor(uy))))
                                        let srcIdx: Int
                                        switch turns {
                                        case 0:
                                            srcIdx = dy * w + dx
                                        case 1:
                                            srcIdx = (h - 1 - dx) * w + dy
                                        case 2:
                                            srcIdx = (h - 1 - dy) * w + (w - 1 - dx)
                                        default:
                                            srcIdx = dx * w + (w - 1 - dy)
                                        }
                                        byteVal = lutPtr[Int(src[srcIdx])]
                                    } else {
                                        let fx = (ux - 0.5) - dstCx
                                        let fy = (uy - 0.5) - dstCy
                                        let sx = srcCx + fx * cosA + fy * sinA
                                        let sy = srcCy - fx * sinA + fy * cosA
                                        let x0 = Int(floor(sx))
                                        let y0 = Int(floor(sy))
                                        if x0 >= 0 && x0 < wm1 && y0 >= 0 && y0 < hm1 {
                                            let ttx = sx - Double(x0)
                                            let tty = sy - Double(y0)
                                            let p0 = y0 * w + x0
                                            let top = Double(src[p0]) + ttx * (Double(src[p0 + 1]) - Double(src[p0]))
                                            let bot = Double(src[p0 + w]) + ttx * (Double(src[p0 + w + 1]) - Double(src[p0 + w]))
                                            let v = top + tty * (bot - top)
                                            byteVal = lutPtr[min(65_535, max(0, Int(v.rounded())))]
                                        } else if x0 >= -1 && x0 <= wm1 && y0 >= -1 && y0 <= hm1 {
                                            let ttx = sx - Double(x0)
                                            let tty = sy - Double(y0)
                                            let s00 = (x0 >= 0 && y0 >= 0) ? Double(src[y0 * w + x0]) : fillD
                                            let s10 = (x0 + 1 < w && y0 >= 0) ? Double(src[y0 * w + x0 + 1]) : fillD
                                            let s01 = (x0 >= 0 && y0 + 1 < h) ? Double(src[(y0 + 1) * w + x0]) : fillD
                                            let s11 = (x0 + 1 < w && y0 + 1 < h) ? Double(src[(y0 + 1) * w + x0 + 1]) : fillD
                                            let top = s00 + ttx * (s10 - s00)
                                            let bot = s01 + ttx * (s11 - s01)
                                            let v = top + tty * (bot - top)
                                            byteVal = lutPtr[min(65_535, max(0, Int(v.rounded())))]
                                        } else {
                                            byteVal = fillByte
                                        }
                                    }
                                    sum += Int(byteVal)
                                }
                            }
                            dstBase[rowOff + tx] = UInt8((sum + sampleCount / 2) / sampleCount)
                        }
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        let cs = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2) ?? CGColorSpaceCreateDeviceGray()
        return CGImage(
            width: tw,
            height: th,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: tw,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

// MARK: - Unified File & Project Loader

enum WBFileLoader {
    static let maxSingleFileBytes = 384 * 1024 * 1024
    static let maxWorkspaceFrames = 512
    static let maxSharedDecodedBytes = 512 * 1024 * 1024

    static func workspaceBytes(_ frames: [WBFrame]) -> Int {
        var containers = Set<UUID>()
        var archives = Set<UUID>()
        var markers = Set<UUID>()
        var bytes = 0
        func countMarker(_ marker: WBMarker?) {
            if let marker, markers.insert(marker.pixelStorageID).inserted {
                bytes += marker.rawPixels.count * MemoryLayout<UInt16>.stride
            }
        }
        for frame in frames {
            bytes += frame.rawPixels.count * MemoryLayout<UInt16>.stride
            if let c = frame.container, containers.insert(c.id).inserted { bytes += c.bytes.count }
            if let a = frame.archive, archives.insert(a.id).inserted { bytes += a.bytes.count }
            countMarker(frame.marker)
            for snapshot in frame.past { countMarker(snapshot.marker) }
            for snapshot in frame.future { countMarker(snapshot.marker) }
        }
        return bytes
    }

    private static func clippedName(_ name: String, maxBytes: Int) -> String {
        var result = ""
        for ch in name {
            guard result.utf8.count + ch.utf8.count <= maxBytes else { break }
            result.append(ch)
        }
        return result.isEmpty ? "Blot" : result
    }

    static func cleanLeaf(_ name: String) -> String {
        let leaf = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? name
        guard leaf.utf8.count > 255 else { return leaf }
        let ext = (leaf as NSString).pathExtension
        guard !ext.isEmpty, ext.utf8.count <= 16 else { return clippedName(leaf, maxBytes: 255) }
        return clippedName(String(leaf.dropLast(ext.count + 1)), maxBytes: 254 - ext.utf8.count) + "." + ext
    }

    static func stem(_ name: String) -> String {
        let leaf = cleanLeaf(name)
        let ext = (leaf as NSString).pathExtension
        let base = ext.isEmpty ? leaf : String(leaf.dropLast(ext.count + 1))
        let cleaned = base.unicodeScalars.map { ($0.value < 0x20 || $0 == ":") ? "_" : String($0) }.joined()
        return clippedName(String(cleaned.prefix(135)), maxBytes: 220)
    }

    static func makeFrame(
        page: DecodedRasterPage,
        displayName: String,
        sourceName: String,
        sourceURL: URL?,
        sourceHash: String?,
        container: WBContainerSource?,
        archive: WBZipSource?,
        channelIndex: Int
    ) -> WBFrame {
        let dist = WBDisplayEngine.computeDistribution(page.pixels, bits: page.bits)
        let borderFill = WBDisplayEngine.computeBorderMedian(width: page.width, height: page.height, pixels: page.pixels)
        let ext = (sourceName as NSString).pathExtension.lowercased()
        let isPNG = ext == "png"
        let displayPNG = (page.bits == 8 && isPNG)
        let initLo = page.calibration?.lo ?? page.windowRange?.lo ?? (displayPNG ? 0 : dist.lo)
        let initHi = page.calibration?.hi ?? page.windowRange?.hi ?? (displayPNG ? 65_535 : dist.hi)
        let initInv = page.displayInverted ?? false
        let initMid = page.calibration?.bg ?? 0
        let initDisplay = WBDisplaySnapshot(
            lo: initLo,
            hi: initHi,
            inv: initInv,
            midtone: initMid,
            useCalibration: page.calibration != nil
        )
        let format = ext.isEmpty ? "IMG" : ext.uppercased()
        return WBFrame(
            id: UUID(),
            name: cleanLeaf(displayName),
            sourceName: cleanLeaf(sourceName),
            sourceURL: sourceURL,
            formatLabel: format,
            width: page.width,
            height: page.height,
            bits: page.bits,
            rawPixels: page.pixels,
            borderFillValue: borderFill,
            histogramBins: dist.bins,
            levelScale: dist.scale,
            autoLo: dist.lo,
            autoHi: dist.hi,
            initialDisplay: initDisplay,
            calibration: page.calibration,
            container: container,
            archive: archive,
            channelIndex: channelIndex,
            originalArchivePath: page.originalArchivePath,
            isDerived: page.isDerived,
            isUnmodifiedSensorSource: page.isNativeGray16 && !page.isDerived,
            canExportDerivedFCZ: page.canExportDerivedFCZ && container?.fileExtension == "fcz",
            sourceHash: sourceHash,
            lo: initLo,
            hi: initHi,
            displayInverted: initInv,
            midtone: initMid,
            useCalibration: page.calibration != nil,
            marker: nil,
            lanes: []
        )
    }

    static func load(
        bytes: Data,
        fileName: String,
        sourceURL: URL? = nil,
        allowArchive: Bool = true,
        remainingDecodedBytes: Int = maxSharedDecodedBytes
    ) throws -> WBImportResult {
        guard !bytes.isEmpty else { throw WBError.invalidData(L10n.tr("文件为空或无法读取。")) }
        guard bytes.count <= maxSingleFileBytes else {
            throw WBError.limitExceeded(L10n.tr("单个文件不能超过 384 MiB。"))
        }

        let ext = (fileName as NSString).pathExtension.lowercased()
        if (ext == "openwb" || ext == "magicwb") && allowArchive {
            return try WBProjectCodec.unpack(bytes: bytes, remainingDecodedBytes: remainingDecodedBytes)
        }

        if ext == "zip" && allowArchive {
            guard bytes.count <= remainingDecodedBytes else {
                throw WBError.limitExceeded(L10n.tr("压缩包超出工作区内存上限（512 MiB），请分批打开。"))
            }
            let entries = try ZipArchive.unzip(bytes, mode: .general)
            var allFrames: [WBFrame] = []
            var warnings: [String] = []
            var budget = remainingDecodedBytes - bytes.count
            var skippedForLimits = false
            for entry in entries {
                do {
                    let sub = try load(
                        bytes: entry.bytes,
                        fileName: entry.name,
                        sourceURL: nil,
                        allowArchive: false,
                        remainingDecodedBytes: budget
                    )
                    guard allFrames.count + sub.frames.count <= maxWorkspaceFrames else {
                        throw WBError.limitExceeded(L10n.tr("工作区最多同时容纳 512 张图像。"))
                    }
                    let used = workspaceBytes(sub.frames)
                    guard used <= budget else {
                        throw WBError.limitExceeded(L10n.tr("工作区解码内存预算已满，请分批导入。"))
                    }
                    budget -= used
                    allFrames.append(contentsOf: sub.frames)
                    warnings.append(contentsOf: sub.warnings)
                } catch {
                    if case WBError.limitExceeded = error { skippedForLimits = true }
                    warnings.append("\(entry.name) · \(error.localizedDescription)")
                }
            }
            guard !allFrames.isEmpty else {
                throw WBError.invalidData(warnings.first ?? L10n.tr("压缩包中没有支持的图像。"))
            }
            // The complete archive will be present on reimport, including closed tabs.
            let zipSource = WBZipSource(name: cleanLeaf(fileName), bytes: bytes, entries: entries,
                                        frameCount: allFrames.count, decodedBytes: remainingDecodedBytes - budget,
                                        skippedForLimits: skippedForLimits, importBudget: remainingDecodedBytes)
            for i in allFrames.indices { allFrames[i].archive = zipSource }
            return WBImportResult(frames: allFrames, warnings: warnings)
        }

        let pages: [DecodedRasterPage]
        if ext == "tif" || ext == "tiff" {
            pages = try RasterCodec.decodeTIFF(bytes)
        } else if ext == "fcz" {
            pages = try FCZCodec.read(bytes: bytes)
        } else if ["scn", "mscn", "1sc", "clx"].contains(ext) {
            pages = try ExposureCodec.read(bytes: bytes, fileName: fileName)
        } else if ["png", "jpg", "jpeg", "bmp", "webp"].contains(ext) {
            pages = [try RasterCodec.decodeBitmap(bytes)]
        } else {
            throw WBError.unsupported(L10n.fmt("暂不支持此文件类型：.%@", ext))
        }

        guard !pages.isEmpty else { throw WBError.invalidData(L10n.tr("没有可显示的图像。")) }
        let decodedBytes = pages.reduce(0) { $0 + $1.pixels.count * 2 }
        guard decodedBytes <= remainingDecodedBytes else {
            throw WBError.limitExceeded(L10n.tr("解码图像超出工作区内存上限（512 MiB），请分批打开。"))
        }

        let sha = ZlibCodec.sha256Hex(bytes)
        let container: WBContainerSource? = ExposureCodec.isInstrumentExtension(ext)
            ? WBContainerSource(
                name: cleanLeaf(fileName),
                bytes: bytes,
                sha256: sha,
                channelCount: pages.count,
                decodedBytes: decodedBytes,
                isDerived: pages.contains(where: \.isDerived)
            )
            : nil

        let frames = pages.enumerated().map { idx, page in
            let dispName = pages.count == 1
                ? cleanLeaf(fileName)
                : "\(stem(fileName)) · \(page.label.isEmpty ? L10n.fmt("通道 %lld", idx + 1) : page.label).\(ext)"
            return makeFrame(
                page: page,
                displayName: dispName,
                sourceName: fileName,
                sourceURL: sourceURL,
                sourceHash: sha,
                container: container,
                archive: nil,
                channelIndex: idx
            )
        }
        return WBImportResult(frames: frames, warnings: [])
    }

    static func makeMarker(from frame: WBFrame, targetWidth: Int, targetHeight: Int) -> WBMarker {
        let placement = WBMarker.centered(width: frame.width, height: frame.height, inWidth: targetWidth, inHeight: targetHeight)
        return WBMarker(
            name: frame.name,
            sourceName: frame.sourceName,
            width: frame.width,
            height: frame.height,
            bits: frame.bits,
            rawPixels: frame.rawPixels,
            lo: frame.lo,
            hi: frame.hi,
            inv: frame.displayInverted,
            midtone: frame.midtone,
            calibration: frame.calibration,
            useCalibration: frame.useCalibration,
            x: placement.x,
            y: placement.y,
            scale: placement.scale,
            alpha: 60,
            show: true,
            isDerived: frame.isDerived,
            sourceHash: frame.sourceHash
        )
    }
}

// MARK: - Project (.magicwb) Codec (v1/v2/v3 Backward Compatible, Non-Silent Legacy Handling)

enum WBProjectCodec {
    private static func validateSize(_ w: Int, _ h: Int) throws {
        guard (1...65_536).contains(w), (1...65_536).contains(h), w * h <= RasterCodec.maxGrayPixels else {
            throw WBError.limitExceeded(L10n.tr("项目图像尺寸超限。"))
        }
    }

    private static func encodeUInt16Base64(_ pixels: [UInt16]) -> String {
        var le = pixels
        #if _endian(big)
        for i in le.indices { le[i] = le[i].littleEndian }
        #endif
        return le.withUnsafeBytes { Data($0).base64EncodedString() }
    }

    private static func decodeUInt16Base64(_ b64: String, expectedCount: Int) throws -> [UInt16] {
        guard let data = Data(base64Encoded: b64), data.count == expectedCount * 2 else {
            throw WBError.invalidData(L10n.tr("项目中的像素数据尺寸异常。"))
        }
        var out = [UInt16](repeating: 0, count: expectedCount)
        data.withUnsafeBytes { buf in
            let bytes = buf.bindMemory(to: UInt8.self)
            for i in 0..<expectedCount {
                out[i] = UInt16(bytes[i * 2]) | (UInt16(bytes[i * 2 + 1]) << 8)
            }
        }
        return out
    }

    private static func encodeInt16Base64(_ values: [Int16]) -> String {
        var le = values
        #if _endian(big)
        for i in le.indices { le[i] = le[i].littleEndian }
        #endif
        return le.withUnsafeBytes { Data($0).base64EncodedString() }
    }

    private static func decodeInt16Base64(_ b64: String) throws -> [Int16] {
        guard let data = Data(base64Encoded: b64), data.count == 65_536 * 2 else {
            throw WBError.invalidData(L10n.tr("Marker 灰度校准数据异常。"))
        }
        var out = [Int16](repeating: 0, count: 65_536)
        data.withUnsafeBytes { buf in
            let bytes = buf.bindMemory(to: UInt8.self)
            for i in 0..<65_536 {
                let u = UInt16(bytes[i * 2]) | (UInt16(bytes[i * 2 + 1]) << 8)
                out[i] = Int16(bitPattern: u)
            }
        }
        guard out.allSatisfy({ $0 >= -1 && $0 <= 255 }) else {
            throw WBError.invalidData(L10n.tr("Marker 灰度映射异常。"))
        }
        return out
    }

    static func pack(frames: [WBFrame]) throws -> Data {
        guard !frames.isEmpty, frames.count <= WBFileLoader.maxWorkspaceFrames else {
            throw WBError.limitExceeded(L10n.tr("请将项目分成多批保存（最多 512 张图像）。"))
        }

        var uniqueContainers: [WBContainerSource] = []
        var containerIDs: [UUID: Int] = [:]
        var usedChannels: [UUID: Set<Int>] = [:]
        var decodedTotal = 0
        var storedBytes = 0
        for f in frames {
            try validateSize(f.width, f.height)
            guard f.rawPixels.count == f.width * f.height,
                  f.lo >= 0, f.lo < f.hi, f.hi <= 65_535, (-100...100).contains(f.midtone) else {
                throw WBError.invalidData(L10n.tr("项目中的像素数据或显示参数无效。"))
            }
            if let c = f.container {
                guard ExposureCodec.isInstrumentExtension(c.fileExtension),
                      (0..<c.channelCount).contains(f.channelIndex),
                      usedChannels[c.id, default: []].insert(f.channelIndex).inserted else {
                    throw WBError.invalidData(L10n.tr("无法匹配项目中的原始通道。"))
                }
                if containerIDs[c.id] == nil {
                    containerIDs[c.id] = uniqueContainers.count
                    uniqueContainers.append(c)
                    storedBytes += c.bytes.count
                    // Reopening decodes every channel even if some were closed before saving.
                    decodedTotal += c.decodedBytes
                }
            } else {
                decodedTotal += f.rawPixels.count * 2
                storedBytes += f.rawPixels.count * 2
            }
            if let marker = f.marker {
                try validateSize(marker.width, marker.height)
                guard marker.rawPixels.count == marker.width * marker.height,
                      (0...100).contains(marker.alpha) else { throw WBError.invalidData(L10n.tr("项目中的 Marker 数据无效。")) }
                decodedTotal += marker.rawPixels.count * 2
                storedBytes += marker.rawPixels.count * 2
            }
        }
        // Reject before allocating the base64 strings when the payload alone exceeds the file limit.
        guard storedBytes <= WBFileLoader.maxSingleFileBytes / 4 * 3 else {
            throw WBError.limitExceeded(L10n.tr("项目过大，请分批保存。"))
        }
        guard decodedTotal <= WBFileLoader.maxSharedDecodedBytes else {
            throw WBError.limitExceeded(L10n.tr("项目重新打开时需要的内存超过 512 MiB，请分批保存。"))
        }

        let sourcesArray: [[String: Any]] = uniqueContainers.map { c in
            [
                "name": c.name,
                "hash": c.sha256,
                "content": c.bytes.base64EncodedString(),
            ]
        }

        var framesArray: [[String: Any]] = []
        var needsV4 = false
        for f in frames {
            guard f.lanes.count <= 1024 else {
                throw WBError.limitExceeded(L10n.tr("单张图像的泳道数不能超过 1024。"))
            }
            guard WBDisplayEngine.validatedRotatedSize(width: f.width, height: f.height, rotationDegrees: f.rotationDegrees) != nil else {
                throw WBError.limitExceeded(L10n.tr("图像旋转后的尺寸超过上限，无法保存。"))
            }
            let rotDeg = WBDisplayEngine.normalizeRotation(f.rotationDegrees)
            let dispW = Double(f.displayWidth)
            guard f.lanes.allSatisfy({ $0.x >= 0 && $0.x <= $0.end && $0.end <= dispW }) else {
                throw WBError.invalidData(L10n.tr("泳道位置超出图像范围，请调整后再保存。"))
            }
            var dict: [String: Any] = [
                "name": f.name,
                "source": f.sourceName,
                "w": f.width,
                "h": f.height,
                "bits": f.bits,
                "derived": f.isDerived,
                "channel": f.channelIndex,
                "useSettings": f.useCalibration,
                "initial": [
                    "lo": f.initialDisplay.lo,
                    "hi": f.initialDisplay.hi,
                    "inv": f.initialDisplay.inv,
                    "bg": f.initialDisplay.midtone,
                ] as [String: Any],
                "lo": f.lo,
                "hi": f.hi,
                "inv": f.displayInverted,
                "bg": f.midtone,
                "edits": NSNull(),
                "lanes": f.lanes.map { l in
                    ["id": l.id.uuidString, "x": l.x, "end": l.end, "name": l.name, "sample": l.sample] as [String: Any]
                },
            ]
            if rotDeg != 0.0 {
                dict["rotDeg"] = NSDecimalNumber(string: String(format: "%.1f", rotDeg), locale: Locale(identifier: "en_US_POSIX"))
                needsV4 = true
            }
            if let anchor = f.laneAnchor, !anchor.lanes.isEmpty {
                guard anchor.lanes.count <= 1024 else {
                    throw WBError.limitExceeded(L10n.tr("单张图像的泳道数不能超过 1024。"))
                }
                let anchorRot = WBDisplayEngine.normalizeRotation(anchor.rotationDegrees)
                var anchorDict: [String: Any] = [
                    "w": anchor.width,
                    "lanes": anchor.lanes.map { l in
                        ["id": l.id.uuidString, "x": l.x, "end": l.end, "name": l.name, "sample": l.sample] as [String: Any]
                    },
                ]
                if anchorRot != 0.0 {
                    anchorDict["rotDeg"] = NSDecimalNumber(string: String(format: "%.1f", anchorRot), locale: Locale(identifier: "en_US_POSIX"))
                }
                dict["laneAnchor"] = anchorDict
                needsV4 = true
            }
            if let ma = f.markerAnchor, f.marker != nil {
                dict["markerAnchor"] = [
                    "w": ma.width,
                    "h": ma.height,
                    "x": ma.x,
                    "y": ma.y,
                ] as [String: Any]
                needsV4 = true
            }
            if let hash = f.sourceHash { dict["sourceHash"] = hash }
            if let c = f.container, let idx = containerIDs[c.id] {
                dict["containerIndex"] = idx
                if c.fileExtension == "fcz" {
                    guard let path = f.originalArchivePath else {
                        throw WBError.invalidData(L10n.tr("项目缺少 FCZ 原始曝光图路径。"))
                    }
                    dict["fczPath"] = path
                    dict["fczGraySHA256"] = ZlibCodec.sha256Hex(f.rawPixels)
                } else {
                    dict["channelGraySHA256"] = ZlibCodec.sha256Hex(f.rawPixels)
                }
            } else {
                dict["gray"] = encodeUInt16Base64(f.rawPixels)
                dict["graySHA256"] = ZlibCodec.sha256Hex(f.rawPixels)
                dict["nativeGray16"] = f.isUnmodifiedSensorSource
            }
            if let m = f.marker {
                guard m.scale.isFinite, m.scale >= 1e-8, m.scale <= 1e7,
                      abs(m.x) <= 1e7, abs(m.y) <= 1e7
                else {
                    throw WBError.invalidData(L10n.tr("请先重置 Marker 位置。"))
                }
                var md: [String: Any] = [
                    "name": m.name,
                    "source": m.sourceName,
                    "w": m.width,
                    "h": m.height,
                    "bits": m.bits,
                    "derived": m.isDerived,
                    "channel": 0,
                    "useSettings": m.useCalibration,
                    "initial": ["lo": m.calibration?.lo ?? m.lo, "hi": m.calibration?.hi ?? m.hi,
                                "inv": m.calibration?.inv ?? m.inv, "bg": m.calibration?.bg ?? m.midtone] as [String: Any],
                    "gray": encodeUInt16Base64(m.rawPixels),
                    "lo": m.lo,
                    "hi": m.hi,
                    "inv": m.inv,
                    "bg": m.midtone,
                    "x": m.x,
                    "y": m.y,
                    "scale": m.scale,
                    "alpha": m.alpha,
                    "show": m.show,
                ]
                if let sh = m.sourceHash { md["sourceHash"] = sh }
                if let cal = m.calibration {
                    var cd: [String: Any] = ["gamma": cal.gamma, "round": cal.round]
                    if let r = cal.rounding { cd["rounding"] = encodeInt16Base64(r) }
                    md["calibration"] = cd
                }
                dict["marker"] = md
            } else {
                dict["marker"] = NSNull()
            }
            framesArray.append(dict)
        }

        let root: [String: Any] = [
            "app": "OpenWB",
            "version": needsV4 ? 4 : 2,
            "sources": sourcesArray,
            "frames": framesArray,
        ]
        let data = try JSONSerialization.data(withJSONObject: root)
        guard data.count <= WBFileLoader.maxSingleFileBytes else {
            throw WBError.limitExceeded(L10n.tr("项目过大，请分批保存。"))
        }
        return data
    }

    static func unpack(bytes: Data, remainingDecodedBytes: Int) throws -> WBImportResult {
        guard let root = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let appName = root["app"] as? String,
              appName == "OpenWB" || appName == "Open WB" || appName == "Magic WB",
              let version = root["version"] as? Int, [1, 2, 3, 4].contains(version),
              let rawFrames = root["frames"] as? [[String: Any]],
              !rawFrames.isEmpty, rawFrames.count <= WBFileLoader.maxWorkspaceFrames
        else {
            throw WBError.invalidData(L10n.tr("无法识别此项目版本或项目文件已损坏。"))
        }

        let exposureDicts = version == 3
            ? rawFrames.filter { ($0["kind"] as? String) != "simulation" }
            : rawFrames
        let skippedSimulations = rawFrames.count - exposureDicts.count
        guard !exposureDicts.isEmpty else {
            throw WBError.invalidData(L10n.tr("这是旧版绘图项目，没有可读取的曝光图。"))
        }

        // Restore embedded instrument sources (v2+)
        struct RestoredContainer {
            let container: WBContainerSource
            let pages: [DecodedRasterPage]
            var usedChannels: Set<Int>
        }
        var restoredContainers: [RestoredContainer] = []
        var usedBudget = 0
        if version >= 2, let rawSources = root["sources"] as? [[String: Any]] {
            guard rawSources.count <= WBFileLoader.maxWorkspaceFrames else {
                throw WBError.limitExceeded(L10n.tr("项目中的源文件数量过多。"))
            }
            let legacySources = Set(exposureDicts.compactMap { frame -> Int? in
                guard frame["fczPath"] == nil && frame["fczGraySHA256"] == nil else { return nil }
                return frame["containerIndex"] as? Int
            })
            for (index, src) in rawSources.enumerated() {
                guard let name = src["name"] as? String,
                      let hash = src["hash"] as? String,
                      let b64 = src["content"] as? String,
                      let data = Data(base64Encoded: b64)
                else {
                    throw WBError.invalidData(L10n.tr("无法读取项目中的仪器源文件。"))
                }
                guard ZlibCodec.sha256Hex(data).lowercased() == hash.lowercased() else {
                    throw WBError.verificationFailed(L10n.tr("项目中的源文件校验失败，请使用原始文件。"))
                }
                var sourceLeaf = WBFileLoader.cleanLeaf(name)
                let ext = (sourceLeaf as NSString).pathExtension.lowercased()
                // Legacy ZIP leaves were clipped at 255 characters, sometimes mid-extension.
                // Only attempt recovery after verifying the embedded bytes. Always run the full decoder.
                if name.count == 255, !ExposureCodec.isInstrumentExtension(ext) {
                    let recovered: String?
                    if data.starts(with: [0x50, 0x4b, 0x03, 0x04]) {
                        recovered = "fcz"
                    } else if data.count >= 380, data.starts(with: [0xaf, 0xaf]), data.dropFirst(32).starts(with: "Intel Format".utf8) {
                        recovered = "1sc"
                    } else if String(decoding: data.prefix(8192), as: UTF8.self)
                        .range(of: #"(?im)^content-type:\s*multipart/"#, options: .regularExpression) != nil {
                        recovered = "scn"
                    } else {
                        // CLX has no magic number. If the suffix was completely clipped,
                        // require the original source reference as well as matching plane metadata below.
                        let linked = exposureDicts.contains {
                            $0["containerIndex"] as? Int == index && $0["source"] as? String == name &&
                            ($0["sourceHash"] as? String)?.lowercased() == hash.lowercased()
                        }
                        recovered = ["c", "cl"].contains(ext) || linked ? "clx" : nil
                    }
                    if let recovered {
                        sourceLeaf = WBFileLoader.cleanLeaf(name + "." + recovered)
                    }
                }
                let pages = (sourceLeaf as NSString).pathExtension.lowercased() == "fcz"
                    ? try FCZCodec.read(bytes: data, verifyLegacyChannels: legacySources.contains(index))
                    : try ExposureCodec.read(bytes: data, fileName: sourceLeaf)
                let decodedBytes = pages.reduce(0) { $0 + $1.pixels.count * 2 }
                usedBudget += decodedBytes
                guard usedBudget <= remainingDecodedBytes else {
                    throw WBError.limitExceeded(L10n.tr("项目的图像数据过大。"))
                }
                let container = WBContainerSource(
                    name: sourceLeaf,
                    bytes: data,
                    sha256: hash.lowercased(),
                    channelCount: pages.count,
                    decodedBytes: decodedBytes,
                    isDerived: pages.contains(where: \.isDerived)
                )
                restoredContainers.append(RestoredContainer(container: container, pages: pages, usedChannels: []))
            }
        }

        func num(_ dict: [String: Any], _ key: String, _ lo: Double, _ hi: Double) throws -> Double {
            guard let raw = dict[key] as? NSNumber,
                  CFGetTypeID(raw) != CFBooleanGetTypeID() else {
                throw WBError.invalidData(L10n.fmt("项目中的参数 %@ 无效。", key))
            }
            let n = raw.doubleValue
            guard n.isFinite, n >= lo, n <= hi else {
                throw WBError.invalidData(L10n.fmt("项目中的参数 %@ 无效。", key))
            }
            return n
        }

        func intNum(_ dict: [String: Any], _ key: String, _ lo: Int, _ hi: Int) throws -> Int {
            let n = try num(dict, key, Double(lo), Double(hi))
            guard n.rounded() == n else {
                throw WBError.invalidData(L10n.fmt("项目中的整数参数 %@ 无效。", key))
            }
            return Int(n)
        }

        var frames: [WBFrame] = []
        var skippedEdits = 0
        var calibrationChanged = false

        for d in exposureDicts {
            if let rawEdits = d["edits"], !(rawEdits is NSNull) {
                if let editsStr = rawEdits as? String {
                    if !editsStr.isEmpty { skippedEdits += 1 }
                } else {
                    skippedEdits += 1
                }
            }

            let w = try intNum(d, "w", 1, 65_536)
            let h = try intNum(d, "h", 1, 65_536)
            try validateSize(w, h)
            let bits = try intNum(d, "bits", 1, 16)
            let name = (d["name"] as? String) ?? "Blot"
            let sourceName = (d["source"] as? String) ?? name
            let derived = (d["derived"] as? Bool) ?? false
            let hasExplicitChannel = d["channel"] != nil && !(d["channel"] is NSNull)
            let channel = hasExplicitChannel ? try intNum(d, "channel", 0, 1024) : 0

            var page: DecodedRasterPage
            var container: WBContainerSource?
            var sourceHash: String? = nil
            if let rawHash = d["sourceHash"], !(rawHash is NSNull) {
                guard let hashStr = rawHash as? String, !hashStr.isEmpty else {
                    throw WBError.verificationFailed(L10n.tr("项目中的仪器来源校验值格式无效。"))
                }
                sourceHash = hashStr
            }

            let hasContainerIndex = d["containerIndex"] != nil && !(d["containerIndex"] is NSNull)
            if hasContainerIndex {
                let cIdx = try intNum(d, "containerIndex", 0, max(0, restoredContainers.count - 1))
                guard cIdx >= 0, cIdx < restoredContainers.count,
                      !restoredContainers[cIdx].usedChannels.contains(channel),
                      channel >= 0, channel < restoredContainers[cIdx].pages.count
                else {
                    throw WBError.invalidData(L10n.tr("无法匹配项目中的原始通道。"))
                }
                let matched = restoredContainers[cIdx].pages[channel]
                let source = restoredContainers[cIdx].container
                if source.channelCount > 1, !hasExplicitChannel {
                    throw WBError.invalidData(L10n.tr("多通道仪器项目缺少有效的通道序号。"))
                }
                guard let expectedHash = sourceHash, expectedHash.lowercased() == source.sha256 else {
                    throw WBError.verificationFailed(L10n.tr("项目中的仪器来源与当前曝光图不一致。"))
                }
                if source.fileExtension == "fcz" {
                    if d["fczPath"] != nil || d["fczGraySHA256"] != nil {
                        guard let path = d["fczPath"] as? String, path == matched.originalArchivePath,
                              let hash = d["fczGraySHA256"] as? String, hash == ZlibCodec.sha256Hex(matched.pixels) else {
                            throw WBError.verificationFailed(L10n.tr("FCZ 曝光图路径或像素校验失败，已停止载入以防泳道错配。"))
                        }
                    } else if matched.legacyCalibrationChanged {
                        calibrationChanged = true
                    }
                } else if let rawChanHash = d["channelGraySHA256"], !(rawChanHash is NSNull) {
                    guard let chanHash = rawChanHash as? String,
                          chanHash.lowercased() == ZlibCodec.sha256Hex(matched.pixels) else {
                        throw WBError.verificationFailed(L10n.tr("仪器通道像素校验失败，已停止载入以防通道错配。"))
                    }
                }
                guard matched.width == w, matched.height == h, matched.bits == bits else {
                    throw WBError.invalidData(L10n.tr("项目与原始图像的尺寸或位深不一致。"))
                }
                restoredContainers[cIdx].usedChannels.insert(channel)
                page = matched
                page.isDerived = matched.isDerived || derived
                container = restoredContainers[cIdx].container
                sourceHash = container?.sha256
            } else {
                guard let grayB64 = d["gray"] as? String else {
                    throw WBError.invalidData(L10n.tr("项目缺少图像像素数据。"))
                }
                let pixels = try decodeUInt16Base64(grayB64, expectedCount: w * h)
                usedBudget += pixels.count * 2
                guard usedBudget <= remainingDecodedBytes else {
                    throw WBError.limitExceeded(L10n.tr("项目图像总内存超限。"))
                }
                var verifiedGrayHash = false
                if let rawGrayHash = d["graySHA256"], !(rawGrayHash is NSNull) {
                    guard let grayHash = rawGrayHash as? String,
                          grayHash.lowercased() == ZlibCodec.sha256Hex(pixels) else {
                        throw WBError.verificationFailed(L10n.tr("项目内嵌图像像素校验失败，文件可能已损坏或被修改。"))
                    }
                    verifiedGrayHash = true
                }
                page = DecodedRasterPage(width: w, height: h, pixels: pixels, bits: bits, label: "", isDerived: derived)
                // Older inline projects lack the source color model or pixel integrity hash.
                // Bit depth alone cannot prove unmodified original grayscale.
                page.isNativeGray16 = bits == 16 && !derived && verifiedGrayHash && (d["nativeGray16"] as? Bool) == true
                if let initial = d["initial"] as? [String: Any] {
                    let ilo = try intNum(initial, "lo", 0, 65_534)
                    let ihi = try intNum(initial, "hi", ilo + 1, 65_535)
                    page.windowRange = (ilo, ihi)
                    page.displayInverted = (initial["inv"] as? Bool) ?? false
                }
            }

            var frame = WBFileLoader.makeFrame(
                page: page,
                displayName: name,
                sourceName: container?.name ?? sourceName,
                sourceURL: nil,
                sourceHash: sourceHash,
                container: container,
                archive: nil,
                channelIndex: channel
            )
            frame.useCalibration = ((d["useSettings"] as? Bool) ?? false) && frame.calibration != nil
            frame.lo = try intNum(d, "lo", 0, 65_534)
            frame.hi = try intNum(d, "hi", frame.lo + 1, 65_535)
            frame.displayInverted = (d["inv"] as? Bool) ?? false
            frame.midtone = try intNum(d, "bg", -100, 100)
            if d["rotDeg"] != nil {
                frame.rotationDegrees = WBDisplayEngine.normalizeRotation(try num(d, "rotDeg", -360, 360))
            } else if d["rot90"] != nil || d["rotFine"] != nil {
                let rawTurns = d["rot90"] != nil ? try intNum(d, "rot90", 0, 3) : 0
                let rawFine = d["rotFine"] != nil ? try num(d, "rotFine", -45, 45) : 0.0
                frame.rotationDegrees = WBDisplayEngine.normalizeRotation(Double(rawTurns) * 90.0 + rawFine)
            }
            guard WBDisplayEngine.validatedRotatedSize(width: w, height: h, rotationDegrees: frame.rotationDegrees) != nil else {
                throw WBError.limitExceeded(L10n.tr("项目中的图像旋转后尺寸超过上限。"))
            }

            let dispW = Double(frame.displayWidth)
            var lanesHadExplicitIDs = false
            if let rawLanes = d["lanes"] as? [[String: Any]] {
                guard rawLanes.count <= 1024 else { throw WBError.invalidData(L10n.tr("项目中的泳道数超过 1024。")) }
                var seenLaneIDs = Set<UUID>()
                frame.lanes = try rawLanes.map { l in
                    let lx = try num(l, "x", 0, dispW)
                    let lend = try num(l, "end", lx, dispW)
                    let parsedID = (l["id"] as? String).flatMap(UUID.init(uuidString:))
                    if let parsedID {
                        lanesHadExplicitIDs = true
                        guard seenLaneIDs.insert(parsedID).inserted else {
                            throw WBError.invalidData(L10n.tr("项目中包含重复的泳道 ID。"))
                        }
                    }
                    return WBLane(
                        id: parsedID ?? UUID(),
                        x: lx,
                        end: lend,
                        name: String(((l["name"] as? String) ?? "").prefix(120)),
                        sample: String(((l["sample"] as? String) ?? "").prefix(120))
                    )
                }
            }
            if let anchorDict = d["laneAnchor"] as? [String: Any],
               let anchorLanes = anchorDict["lanes"] as? [[String: Any]] {
                let anchorW = try intNum(anchorDict, "w", 1, 65_536)
                let anchorRot = anchorDict["rotDeg"] != nil
                    ? WBDisplayEngine.normalizeRotation(try num(anchorDict, "rotDeg", -360, 360))
                    : 0.0
                guard anchorLanes.count <= 1024 else { throw WBError.invalidData(L10n.tr("项目中的泳道数超过 1024。")) }
                var anchorHadExplicitIDs = false
                var seenAnchorIDs = Set<UUID>()
                var parsed = try anchorLanes.map { l in
                    let lx = try num(l, "x", 0, Double(anchorW))
                    let lend = try num(l, "end", lx, Double(anchorW))
                    let parsedID = (l["id"] as? String).flatMap(UUID.init(uuidString:))
                    if let parsedID {
                        anchorHadExplicitIDs = true
                        guard seenAnchorIDs.insert(parsedID).inserted else {
                            throw WBError.invalidData(L10n.tr("项目中包含重复的泳道锚点 ID。"))
                        }
                    }
                    return WBLane(
                        id: parsedID ?? UUID(),
                        x: lx,
                        end: lend,
                        name: String(((l["name"] as? String) ?? "").prefix(120)),
                        sample: String(((l["sample"] as? String) ?? "").prefix(120))
                    )
                }
                if !parsed.isEmpty {
                    let projected = WBDisplayEngine.projectLanes(
                        parsed,
                        fromWidth: anchorW,
                        toWidth: frame.displayWidth,
                        fromRotation: anchorRot,
                        toRotation: frame.rotationDegrees
                    )
                    // Discard any stale laneAnchor whose projected visible lanes do not match current lanes,
                    // while preserving anchors whose lanes are temporarily clipped at narrow rotated widths (e.g. 20x1 rotated 90°).
                    if projected.count != frame.lanes.count {
                        parsed = []
                    } else if !lanesHadExplicitIDs && !anchorHadExplicitIDs {
                        // Legacy projects saved lanes and laneAnchor without UUIDs: realign matching IDs by projection.
                        var usedLaneIndices = Set<Int>()
                        var allMatched = true
                        for proj in projected {
                            if let matchIdx = frame.lanes.indices.first(where: { j in
                                !usedLaneIndices.contains(j)
                                    && abs(frame.lanes[j].x - proj.x) <= 1.0
                                    && abs(frame.lanes[j].end - proj.end) <= 1.0
                                    && frame.lanes[j].name == proj.name
                                    && frame.lanes[j].sample == proj.sample
                            }), let anchorIdx = parsed.firstIndex(where: { $0.id == proj.id }) {
                                parsed[anchorIdx].id = frame.lanes[matchIdx].id
                                usedLaneIndices.insert(matchIdx)
                            } else {
                                allMatched = false
                                break
                            }
                        }
                        if !allMatched {
                            parsed = []
                        }
                    } else {
                        let laneIDs = Set(frame.lanes.map(\.id))
                        let projectedIDs = Set(projected.map(\.id))
                        let anchorIDs = Set(parsed.map(\.id))
                        if laneIDs.count != frame.lanes.count
                            || anchorIDs.count != parsed.count
                            || projectedIDs != laneIDs {
                            parsed = []
                        }
                    }
                    if !parsed.isEmpty {
                        frame.laneAnchor = WBLaneAnchor(width: anchorW, lanes: parsed, rotationDegrees: anchorRot)
                    }
                }
            }
            if let maDict = d["markerAnchor"] as? [String: Any] {
                let maw = try intNum(maDict, "w", 1, 65_536)
                let mah = try intNum(maDict, "h", 1, 65_536)
                let maxX = try num(maDict, "x", -1e7, 1e7)
                let maxY = try num(maDict, "y", -1e7, 1e7)
                frame.markerAnchor = WBMarkerAnchor(width: maw, height: mah, x: maxX, y: maxY)
            }

            if let md = d["marker"] as? [String: Any] {
                let mw = try intNum(md, "w", 1, 65_536)
                let mh = try intNum(md, "h", 1, 65_536)
                try validateSize(mw, mh)
                guard let mGray = md["gray"] as? String else {
                    throw WBError.invalidData(L10n.tr("项目中的 Marker 数据无效。"))
                }
                let mPixels = try decodeUInt16Base64(mGray, expectedCount: mw * mh)
                usedBudget += mPixels.count * 2
                guard usedBudget <= remainingDecodedBytes else {
                    throw WBError.limitExceeded(L10n.tr("项目图像总内存超限。"))
                }
                let mBits = try intNum(md, "bits", 1, 16)
                let mLo = try intNum(md, "lo", 0, 65_534)
                let mHi = try intNum(md, "hi", mLo + 1, 65_535)
                let mInv = (md["inv"] as? Bool) ?? false
                let mBg = try intNum(md, "bg", -100, 100)
                var mCal: WBDisplayCalibration?
                if let calDict = md["calibration"] as? [String: Any],
                   let initDict = md["initial"] as? [String: Any] {
                    let ilo = try intNum(initDict, "lo", 0, 65_534)
                    let ihi = try intNum(initDict, "hi", ilo + 1, 65_535)
                    let ibg = try intNum(initDict, "bg", -100, 100)
                    let gamma = try num(calDict, "gamma", 0.01, 100)
                    let round = (calDict["round"] as? Bool) ?? false
                    let rounding = try (calDict["rounding"] as? String).map { try decodeInt16Base64($0) }
                    mCal = WBDisplayCalibration(
                        lo: ilo, hi: ihi, gamma: gamma, inv: (initDict["inv"] as? Bool) ?? false,
                        bg: ibg, round: round, rounding: rounding
                    )
                }
                frame.marker = WBMarker(
                    name: (md["name"] as? String) ?? "Marker",
                    sourceName: (md["source"] as? String) ?? "Marker",
                    width: mw,
                    height: mh,
                    bits: mBits,
                    rawPixels: mPixels,
                    lo: mLo,
                    hi: mHi,
                    inv: mInv,
                    midtone: mBg,
                    calibration: mCal,
                    useCalibration: ((md["useSettings"] as? Bool) ?? false) && mCal != nil,
                    x: try num(md, "x", -1e7, 1e7),
                    y: try num(md, "y", -1e7, 1e7),
                    scale: try num(md, "scale", 1e-8, 1e7),
                    alpha: try num(md, "alpha", 0, 100),
                    show: (md["show"] as? Bool) ?? true,
                    isDerived: (md["derived"] as? Bool) ?? false,
                    sourceHash: md["sourceHash"] as? String
                )
            }

            frames.append(frame)
        }

        var warnings: [String] = []
        let mustSaveAsNew = skippedEdits > 0 || skippedSimulations > 0 || calibrationChanged
        if calibrationChanged {
            warnings.append(L10n.tr("旧项目的 FCZ 显示参数与当前索引不同。已保留原始像素和标注，请核对图像明暗后另存为新项目。"))
        }
        if skippedEdits > 0 && skippedSimulations > 0 {
            warnings.append(L10n.fmt(
                "已载入原始曝光数据，跳过 %lld 个旧版局部笔刷图层，跳过 %lld 张旧版绘图。当前版本仅保留全局无损显示调整，请另存为新项目以免覆盖旧文件。",
                skippedEdits, skippedSimulations
            ))
        } else if skippedEdits > 0 {
            warnings.append(L10n.fmt(
                "已载入原始曝光数据，跳过 %lld 个旧版局部笔刷图层。当前版本仅保留全局无损显示调整，请另存为新项目以免覆盖旧文件。",
                skippedEdits
            ))
        } else if skippedSimulations > 0 {
            warnings.append(L10n.fmt(
                "已载入原始曝光数据，跳过 %lld 张旧版绘图。当前版本仅保留全局无损显示调整，请另存为新项目以免覆盖旧文件。",
                skippedSimulations
            ))
        }

        return WBImportResult(
            frames: frames,
            warnings: warnings,
            skippedLocalEditsCount: skippedEdits,
            skippedSimulationCount: skippedSimulations,
            mustSaveAsNewProject: mustSaveAsNew
        )
    }
}

// MARK: - Exporter (Display Copy, Merge Composite, Raw TIFF, Derived SCN / FCZ, ZIP Bundling)

enum WBExportFormat: String, CaseIterable, Identifiable, Sendable {
    case png = "PNG"
    case tiff8 = "8 位 TIFF"
    case tiff16 = "16 位 TIFF"
    case rawTIFF16 = "原始灰度 16 位 TIFF"
    case derivedSCN = "转为单通道 SCN"
    case derivedFCZ = "FCZ 显示副本"

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .png: return L10n.tr("PNG")
        case .tiff8: return L10n.tr("8 位 TIFF")
        case .tiff16: return L10n.tr("16 位 TIFF")
        case .rawTIFF16: return L10n.tr("原始灰度 16 位 TIFF")
        case .derivedSCN: return L10n.tr("转为单通道 SCN")
        case .derivedFCZ: return L10n.tr("FCZ 显示副本")
        }
    }

    var fileExtension: String {
        switch self {
        case .png: return "png"
        case .tiff8, .tiff16, .rawTIFF16: return "tif"
        case .derivedSCN: return "scn"
        case .derivedFCZ: return "fcz"
        }
    }
}

struct WBExportOptions: Sendable {
    var format: WBExportFormat = .png
    var isMerge: Bool = false
    var includeMarker: Bool = true
    var includeLaneBoxes: Bool = true
    var includeLaneLabels: Bool = true
    var bakeDisplayIntoSCN: Bool = false
    var bundleIntoSourceZIP: Bool = false
}

enum WBExporter {
    static func suggestedSaveCopyName(for frame: WBFrame) -> (name: String, isTIFF: Bool) {
        let ext = (frame.sourceName as NSString).pathExtension.lowercased()
        let isTIFF = (ext == "tif" || ext == "tiff")
        let outExt = isTIFF ? "tif" : "png"
        return (L10n.fmt("%@_显示副本.%@", WBFileLoader.stem(frame.name), outExt), isTIFF)
    }

    static func derivedFileName(stemName: String, ext: String) -> String {
        var cleaned = WBFileLoader.stem(stemName)
        while cleaned.lowercased().hasSuffix("_openwb_derived") || cleaned.lowercased().hasSuffix("_magicwb_derived") {
            if cleaned.lowercased().hasSuffix("_openwb_derived") {
                cleaned = String(cleaned.dropLast("_openwb_derived".count))
            } else {
                cleaned = String(cleaned.dropLast("_magicwb_derived".count))
            }
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if cleaned.isEmpty { cleaned = "Image" }
        return "\(String(cleaned.prefix(52)))_OpenWB_DERIVED.\(ext)"
    }

    /// Saves display copy preserving input bit depth (TIFF -> TIFF, others -> PNG), no annotations.
    /// Bake even the initial display window and active rotation into the pixels. External viewers ignore Open WB Window.
    static func encodeSaveCopy(frame: WBFrame) throws -> Data {
        let (_, isTIFF) = suggestedSaveCopyName(for: frame)
        let bits = frame.bits == 8 ? 8 : 16
        let hasNonLinearGamma = frame.useCalibration && (frame.calibration?.gamma ?? 1.0) != 1.0
        let identityWindow = frame.lo == 0 && frame.hi == 65_535
        let direct = !frame.displayInverted && frame.midtone == 0 && !hasNonLinearGamma && identityWindow

        guard WBDisplayEngine.validatedRotatedSize(width: frame.width, height: frame.height, rotationDegrees: frame.rotationDegrees) != nil else {
            throw WBError.limitExceeded(L10n.tr("图像旋转后的尺寸超过导出上限，请调整旋转角度后再保存副本。"))
        }
        let rotated = WBDisplayEngine.rotatedRawPixels(
            width: frame.width,
            height: frame.height,
            pixels: frame.rawPixels,
            rotationDegrees: frame.rotationDegrees,
            borderFill: frame.borderFillValue
        )
        let outW = rotated.width
        let outH = rotated.height

        let pixels: [UInt16]
        if direct {
            pixels = rotated.pixels
        } else {
            let lut = WBDisplayEngine.grayMap(for: frame)
            if bits == 8 {
                let screen = WBDisplayEngine.screenMap(for: frame, grayMap: lut)
                pixels = rotated.pixels.map { UInt16(screen[Int($0)]) * 257 }
            } else {
                pixels = rotated.pixels.map { lut[Int($0)] }
            }
        }

        let bytes = isTIFF
            ? try RasterCodec.writeTIFF(width: outW, height: outH, pixels: pixels, bits: bits, displayBaked: true)
            : try RasterCodec.writePNG(width: outW, height: outH, pixels: pixels, bits: bits, windowRange: (0, 65_535), markDerived: true)

        // Readback verification
        let page = isTIFF ? try RasterCodec.decodeTIFF(bytes)[0] : try RasterCodec.decodePNG(bytes)
        guard page.width == outW, page.height == outH, page.bits == bits,
              page.windowRange?.lo == 0, page.windowRange?.hi == 65_535 else {
            throw WBError.verificationFailed(L10n.tr("保存前图像尺寸或显示范围校验失败。"))
        }
        if bits == 16 {
            guard page.pixels == pixels else { throw WBError.verificationFailed(L10n.tr("保存前 16 位像素校验失败。")) }
        } else {
            for i in 0..<pixels.count {
                let expected = UInt16(((Int(pixels[i]) + 128) / 257) * 257)
                if page.pixels[i] != expected {
                    throw WBError.verificationFailed(L10n.tr("保存前 8 位像素校验失败。"))
                }
            }
        }
        return bytes
    }

    static func encodeSingle(frame: WBFrame, options: WBExportOptions) throws -> (fileName: String, data: Data) {
        switch options.format {
        case .rawTIFF16:
            let data = try RasterCodec.writeTIFF(
                width: frame.width,
                height: frame.height,
                pixels: frame.rawPixels,
                bits: 16,
                markDerived: !frame.isUnmodifiedSensorSource
            )
            return (L10n.fmt("%@_灰度.tif", WBFileLoader.stem(frame.name)), data)
        case .derivedSCN:
            guard WBDisplayEngine.validatedRotatedSize(width: frame.width, height: frame.height, rotationDegrees: frame.rotationDegrees) != nil else {
                throw WBError.limitExceeded(L10n.tr("图像旋转后的尺寸超过 SCN 导出上限，请调整旋转角度后再导出。"))
            }
            let rotated = WBDisplayEngine.rotatedRawPixels(
                width: frame.width,
                height: frame.height,
                pixels: frame.rawPixels,
                rotationDegrees: frame.rotationDegrees,
                borderFill: frame.borderFillValue
            )
            let pixels: [UInt16]
            let inverted: Bool
            let displayParams: (Int, Int, Int, Bool)?
            if options.bakeDisplayIntoSCN {
                let lut = WBDisplayEngine.grayMap(for: frame)
                let quant8 = frame.bits == 8 && frame.container != nil
                pixels = rotated.pixels.map { v in
                    let idx = quant8 ? min(65_535, ((Int(v) + 128) / 257) * 257) : Int(v)
                    return lut[idx]
                }
                inverted = false
                displayParams = (frame.lo, frame.hi, frame.midtone, frame.displayInverted)
            } else {
                pixels = rotated.pixels
                inverted = frame.displayInverted
                displayParams = nil
            }
            let data = try ExposureCodec.createDerivedSCN(
                width: rotated.width,
                height: rotated.height,
                pixels: pixels,
                sourceName: frame.sourceName,
                sourceHash: frame.sourceHash,
                sourceDerived: frame.isDerived,
                inverted: inverted,
                displayParameters: displayParams,
                rotationDegrees: frame.totalRotationDegrees
            )
            return (derivedFileName(stemName: frame.name, ext: "scn"), data)
        case .derivedFCZ:
            let data = try FCZCodec.deriveDisplayCopy(frame: frame)
            let base = frame.container?.name ?? frame.name
            return (derivedFileName(stemName: base, ext: "fcz"), data)
        case .png, .tiff8, .tiff16:
            let suffix = options.isMerge ? L10n.tr("_合并") : L10n.tr("_显示")
            let data = try renderRasterExport(frame: frame, options: options)
            return ("\(WBFileLoader.stem(frame.name))\(suffix).\(options.format.fileExtension)", data)
        }
    }

    private static func renderRasterExport(frame: WBFrame, options: WBExportOptions) throws -> Data {
        let wantMarker = options.isMerge && options.includeMarker && frame.marker?.show == true
        let wantBoxes = options.isMerge && options.includeLaneBoxes && !frame.lanes.isEmpty
        let wantLabels = options.isMerge && options.includeLaneLabels && !frame.lanes.isEmpty
        let hasOverlay = wantMarker || wantBoxes || wantLabels

        guard let dispSize = WBDisplayEngine.validatedRotatedSize(width: frame.width, height: frame.height, rotationDegrees: frame.rotationDegrees) else {
            throw WBError.limitExceeded(L10n.tr("图像旋转后的尺寸超过导出上限，请调整旋转角度后再导出。"))
        }
        let dispW = dispSize.width
        let dispH = dispSize.height
        let font = max(10, min(48, Int((Double(dispW) / 90.0).rounded())))
        let lineH = Int(ceil(Double(font) * 1.45))
        let footerH = wantLabels ? (3 * lineH + font) : 0
        let outW = dispW
        let outH = dispH + footerH
        guard outH <= 65_536, outW * outH <= RasterCodec.maxGrayPixels else {
            throw WBError.limitExceeded(L10n.tr("添加标注后的图像尺寸过大，请减少标注或单独导出图像。"))
        }

        let lut = WBDisplayEngine.grayMap(for: frame)
        let screen = WBDisplayEngine.screenMap(for: frame, grayMap: lut)

        if options.format == .tiff8 || options.format == .tiff16 {
            let rotated = WBDisplayEngine.rotatedRawPixels(
                width: frame.width,
                height: frame.height,
                pixels: frame.rawPixels,
                rotationDegrees: frame.rotationDegrees,
                borderFill: frame.borderFillValue
            )
            let bits = options.format == .tiff8 ? 8 : 16
            var outPixels = [UInt16](repeating: 65_535, count: outW * outH)
            if bits == 8 {
                for i in 0..<rotated.pixels.count {
                    outPixels[i] = UInt16(screen[Int(rotated.pixels[i])]) * 257
                }
            } else if frame.bits == 8 && frame.container != nil {
                for i in 0..<rotated.pixels.count {
                    let idx = min(65_535, ((Int(rotated.pixels[i]) + 128) / 257) * 257)
                    outPixels[i] = lut[idx]
                }
            } else {
                for i in 0..<rotated.pixels.count {
                    outPixels[i] = lut[Int(rotated.pixels[i])]
                }
            }

            if hasOverlay {
                guard let overlayRGBA = renderOverlayBitmap(
                    frame: frame,
                    width: outW,
                    height: outH,
                    footerH: footerH,
                    font: font,
                    lineH: lineH,
                    includeMarker: wantMarker,
                    includeBoxes: wantBoxes,
                    includeLabels: wantLabels,
                    monochrome: true
                ) else {
                    throw WBError.invalidData(L10n.tr("无法渲染合并图层的标注画布，导出已取消。"))
                }
                for i in 0..<(outW * outH) {
                    let a = Int(overlayRGBA[i * 4 + 3])
                    if a == 0 { continue }
                    // overlayRGBA is premultiplied-alpha sRGB from CGContext; apply exact Porter-Duff source-over
                    let rPremul = Double(overlayRGBA[i * 4])
                    let gPremul = Double(overlayRGBA[i * 4 + 1])
                    let bPremul = Double(overlayRGBA[i * 4 + 2])
                    let srcPremul16 = (0.299 * rPremul + 0.587 * gPremul + 0.114 * bPremul) * 257.0
                    let dst16 = Double(outPixels[i])
                    let alpha = Double(a) / 255.0
                    let blended = srcPremul16 + dst16 * (1.0 - alpha)
                    outPixels[i] = UInt16(min(65535.0, max(0.0, blended.rounded())))
                }
            }
            return try RasterCodec.writeTIFF(width: outW, height: outH, pixels: outPixels, bits: bits, displayBaked: true)
        }

        // Avoid a full RGBA allocation for large grayscale frames that exceed the color decoder limit.
        if outW * outH > RasterCodec.maxPixels {
            guard !hasOverlay else {
                throw WBError.limitExceeded(L10n.tr("合并图超过彩色 PNG 尺寸上限，请选用 TIFF。"))
            }
            let rotated = WBDisplayEngine.rotatedRawPixels(
                width: frame.width,
                height: frame.height,
                pixels: frame.rawPixels,
                rotationDegrees: frame.rotationDegrees,
                borderFill: frame.borderFillValue
            )
            let gray = rotated.pixels.map { UInt16(screen[Int($0)]) * 257 }
            return try RasterCodec.writePNG(width: outW, height: outH, pixels: gray, bits: 8)
        }
        // PNG output (8-bit RGB composite with Magic WB DERIVED marker)
        guard let baseImage = WBDisplayEngine.renderRotatedCGImage(
            width: frame.width,
            height: frame.height,
            pixels: frame.rawPixels,
            screen: screen,
            rotationDegrees: frame.rotationDegrees,
            borderFill: frame.borderFillValue
        ) else {
            throw WBError.invalidData(L10n.tr("无法渲染导出图像。"))
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw WBError.invalidData(L10n.tr("无法分配导出画布。"))
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        // CGContext Y-up: blot sits at top (y = footerH ... outH)
        ctx.draw(baseImage, in: CGRect(x: 0, y: footerH, width: dispW, height: dispH))

        if hasOverlay {
            drawAnnotations(
                in: ctx,
                frame: frame,
                outH: outH,
                footerH: footerH,
                font: font,
                lineH: lineH,
                includeMarker: wantMarker,
                includeBoxes: wantBoxes,
                includeLabels: wantLabels,
                monochrome: false
            )
        }

        guard let composed = ctx.makeImage() else { throw WBError.invalidData(L10n.tr("生成合并 PNG 失败。")) }
        let rawPNG = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(rawPNG, UTType.png.identifier as CFString, 1, nil) else {
            throw WBError.invalidData(L10n.tr("无法初始化 PNG 编码器。"))
        }
        CGImageDestinationAddImage(dest, composed, nil)
        guard CGImageDestinationFinalize(dest) else { throw WBError.invalidData(L10n.tr("PNG 编码失败。")) }
        return try RasterCodec.markExportPNG(rawPNG as Data)
    }

    private static func renderOverlayBitmap(
        frame: WBFrame,
        width outW: Int,
        height outH: Int,
        footerH: Int,
        font: Int,
        lineH: Int,
        includeMarker: Bool,
        includeBoxes: Bool,
        includeLabels: Bool,
        monochrome: Bool
    ) -> [UInt8]? {
        var rgba = [UInt8](repeating: 0, count: outW * outH * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: outW * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.clear(CGRect(x: 0, y: 0, width: outW, height: outH))
            if footerH > 0 {
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: outW, height: footerH))
            }
            drawAnnotations(
                in: ctx,
                frame: frame,
                outH: outH,
                footerH: footerH,
                font: font,
                lineH: lineH,
                includeMarker: includeMarker,
                includeBoxes: includeBoxes,
                includeLabels: includeLabels,
                monochrome: monochrome
            )
            return true
        }
        return ok ? rgba : nil
    }

    private static func drawAnnotations(
        in ctx: CGContext,
        frame: WBFrame,
        outH: Int,
        footerH: Int,
        font: Int,
        lineH: Int,
        includeMarker: Bool,
        includeBoxes: Bool,
        includeLabels: Bool,
        monochrome: Bool
    ) {
        let dispSize = frame.displaySize
        // Draw Marker clipped to blot bounds (Y-up: blot is y = footerH ..< outH)
        if includeMarker, let m = frame.marker, let markerCG = WBDisplayEngine.renderMarker(m) {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: footerH, width: dispSize.width, height: dispSize.height))
            ctx.setAlpha(CGFloat(min(100, max(0, m.alpha)) / 100.0))
            let mw = m.width > 0 ? Double(m.width) * m.scale : 0
            let mh = m.height > 0 ? Double(m.height) * m.scale : 0
            // Top-down m.y maps to CGContext Y-up: topEdge = outH - m.y, bottomEdge = outH - m.y - mh
            let rect = CGRect(x: m.x, y: Double(outH) - m.y - mh, width: mw, height: mh)
            ctx.draw(markerCG, in: rect)
            ctx.restoreGState()
        }

        let strokeW = CGFloat(max(1, Int((Double(font) / 9.0).rounded())))
        if includeBoxes {
            ctx.saveGState()
            if monochrome {
                ctx.setStrokeColor(CGColor(red: 0.30, green: 0.30, blue: 0.30, alpha: 1))
            } else {
                ctx.setStrokeColor(CGColor(red: 0.0, green: 0.48, blue: 1.0, alpha: 0.9))
            }
            ctx.setLineWidth(strokeW)
            for l in frame.lanes {
                let rect = CGRect(
                    x: l.x + Double(strokeW) / 2.0,
                    y: Double(footerH) + Double(strokeW) / 2.0,
                    width: max(1, l.end - l.x - Double(strokeW)),
                    height: max(1, Double(dispSize.height) - Double(strokeW))
                )
                ctx.stroke(rect)
            }
            ctx.restoreGState()
        }

        if includeLabels && footerH > 0 {
            let boldFont = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, CGFloat(font), nil)
            let regFont = CTFontCreateWithName("HelveticaNeue" as CFString, CGFloat(font), nil)
            let inkColor = CGColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1)

            for (i, l) in frame.lanes.enumerated() {
                let midX = CGFloat((l.x + l.end) / 2.0)
                let maxW = CGFloat(max(4, l.end - l.x - 4))
                let rows = ["\(i + 1)", l.name, l.sample]
                for (rowIdx, text) in rows.enumerated() where !text.isEmpty {
                    let ctFont = (rowIdx == 0) ? boldFont : regFont
                    let attrs: [CFString: Any] = [
                        kCTFontAttributeName: ctFont,
                        kCTForegroundColorAttributeName: inkColor,
                    ]
                    let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
                    let line = CTLineCreateWithAttributedString(attrStr)
                    let bounds = CTLineGetBoundsWithOptions(line, [])
                    let scaleX = bounds.width > maxW && bounds.width > 0 ? (maxW / bounds.width) : 1.0
                    let topDownCenterY = Double(dispSize.height) + Double(font) / 2.0 + Double(lineH) * (Double(rowIdx) + 0.5)
                    let baselineY = CGFloat(Double(outH) - topDownCenterY) - bounds.midY

                    ctx.saveGState()
                    ctx.textMatrix = .identity
                    ctx.translateBy(x: midX, y: baselineY)
                    if scaleX < 1.0 { ctx.scaleBy(x: scaleX, y: 1.0) }
                    ctx.textPosition = CGPoint(x: -bounds.width / 2.0, y: 0)
                    CTLineDraw(line, ctx)
                    ctx.restoreGState()
                }
            }
        }
    }
}
