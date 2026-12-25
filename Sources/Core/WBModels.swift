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
    var rawPixels: [UInt16]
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

    init(name: String, bytes: Data, entryCount: Int) {
        self.name = name
        self.bytes = bytes
        self.entryCount = entryCount
    }
}

struct WBUndoSnapshot: Equatable, Sendable {
    let stateID: Int
    let lo: Int
    let hi: Int
    let inv: Bool
    let midtone: Int
    let useCalibration: Bool
    let marker: WBMarker?
    let lanes: [WBLane]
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
    let histogramBins: [UInt32] // 128 bins
    let autoLo: Int
    let autoHi: Int
    let initialDisplay: WBDisplaySnapshot
    let calibration: WBDisplayCalibration?
    let container: WBContainerSource?
    let archive: WBZipSource?
    let channelIndex: Int
    let isDerived: Bool
    let sourceHash: String?

    var lo: Int
    var hi: Int
    var displayInverted: Bool
    var midtone: Int // -100...100
    var useCalibration: Bool
    var marker: WBMarker?
    var lanes: [WBLane]
    var stateID: Int = 0
    var savedStateID: Int = 0
    var past: [WBUndoSnapshot] = []
    var future: [WBUndoSnapshot] = []

    var isDirty: Bool { stateID != savedStateID }
    var pixelBytes: Int { rawPixels.count * 2 + (marker?.rawPixels.count ?? 0) * 2 }

    var displaySignature: String {
        "\(lo):\(hi):\(displayInverted):\(midtone):\(useCalibration)"
    }

    var canExportDerivedFCZ: Bool {
        guard let c = container, c.fileExtension == "fcz", c.channelCount == 1 else { return false }
        return FCZCodec.canDerivePresentation(sourceBytes: c.bytes)
    }

    /// True only when pixel values come from an unmodified instrument or 16-bit grayscale source.
    var isUnmodifiedSensorSource: Bool {
        guard !isDerived else { return false }
        let ext = (sourceName as NSString).pathExtension.lowercased()
        if ["fcz", "scn", "mscn", "1sc", "clx"].contains(ext) { return true }
        return (ext == "tif" || ext == "tiff" || ext == "png") && bits == 16
    }

    func snapshot() -> WBUndoSnapshot {
        WBUndoSnapshot(
            stateID: stateID,
            lo: lo,
            hi: hi,
            inv: displayInverted,
            midtone: midtone,
            useCalibration: useCalibration,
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
    var isExperimentalCLX: Bool = false
}

// MARK: - Display Pipeline & Rendering

enum WBDisplayEngine {
    static func computeDistribution(_ pixels: [UInt16]) -> (lo: Int, hi: Int, bins: [UInt32]) {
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
        var bins = [UInt32](repeating: 0, count: 128)
        for i in 0..<65_536 {
            bins[i >> 9] &+= counts[i]
        }
        return (lo, hi, bins)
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

    static func renderFrame(_ frame: WBFrame, original: Bool = false) -> CGImage? {
        let lut = grayMap(for: frame, original: original)
        let screen = screenMap(for: frame, grayMap: lut, original: original)
        return renderCGImage(width: frame.width, height: frame.height, pixels: frame.rawPixels, screen: screen)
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

    static func renderThumbnail(_ frame: WBFrame, maxSide: Int = 96) -> CGImage? {
        guard let full = renderFrame(frame) else { return nil }
        let scale = min(Double(maxSide) / Double(max(1, frame.width)), Double(maxSide) / Double(max(1, frame.height)), 1.0)
        let tw = max(1, Int((Double(frame.width) * scale).rounded()))
        let th = max(1, Int((Double(frame.height) * scale).rounded()))
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: tw,
            height: th,
            bitsPerComponent: 8,
            bytesPerRow: tw * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return full }
        ctx.interpolationQuality = .high
        ctx.draw(full, in: CGRect(x: 0, y: 0, width: tw, height: th))
        return ctx.makeImage() ?? full
    }
}

// MARK: - Unified File & Project Loader

enum WBFileLoader {
    static let maxSingleFileBytes = 384 * 1024 * 1024
    static let maxWorkspaceFrames = 512
    static let maxSharedDecodedBytes = 512 * 1024 * 1024

    static func cleanLeaf(_ name: String) -> String {
        let leaf = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? name
        return String(leaf.prefix(255))
    }

    static func stem(_ name: String) -> String {
        let leaf = cleanLeaf(name)
        let ext = (leaf as NSString).pathExtension
        let base = ext.isEmpty ? leaf : String(leaf.dropLast(ext.count + 1))
        let cleaned = base.unicodeScalars.map { ($0.value < 0x20 || $0 == ":") ? "_" : String($0) }.joined()
        let clipped = String(cleaned.prefix(135))
        return clipped.isEmpty ? "Blot" : clipped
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
        let dist = WBDisplayEngine.computeDistribution(page.pixels)
        let ext = (sourceName as NSString).pathExtension.lowercased()
        let isPNG = ext == "png"
        let displayPNG = (page.bits == 8 && isPNG)
        let pngRange = isPNG ? page.pngWindowRange : nil
        let initLo = page.calibration?.lo ?? pngRange?.lo ?? (displayPNG ? 0 : dist.lo)
        let initHi = page.calibration?.hi ?? pngRange?.hi ?? (displayPNG ? 65_535 : dist.hi)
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
            histogramBins: dist.bins,
            autoLo: dist.lo,
            autoHi: dist.hi,
            initialDisplay: initDisplay,
            calibration: page.calibration,
            container: container,
            archive: archive,
            channelIndex: channelIndex,
            isDerived: page.isDerived,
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
        guard !bytes.isEmpty else { throw WBError.invalidData("文件为空或无法读取。") }
        guard bytes.count <= maxSingleFileBytes else {
            throw WBError.limitExceeded("单个文件不能超过 384 MiB。")
        }

        let ext = (fileName as NSString).pathExtension.lowercased()
        if (ext == "openwb" || ext == "magicwb") && allowArchive {
            return try WBProjectCodec.unpack(bytes: bytes, remainingDecodedBytes: remainingDecodedBytes)
        }

        if ext == "zip" && allowArchive {
            let entries = try ZipArchive.unzip(bytes, mode: .general)
            var allFrames: [WBFrame] = []
            var warnings: [String] = []
            var budget = remainingDecodedBytes
            let zipSource = WBZipSource(name: cleanLeaf(fileName), bytes: bytes, entryCount: entries.count)
            for entry in entries {
                do {
                    let sub = try load(
                        bytes: entry.bytes,
                        fileName: entry.name,
                        sourceURL: nil,
                        allowArchive: false,
                        remainingDecodedBytes: budget
                    )
                    let used = sub.frames.reduce(0) { $0 + $1.pixelBytes }
                    guard used <= budget else {
                        throw WBError.limitExceeded("工作区解码内存预算已满，请分批导入。")
                    }
                    budget -= used
                    for var frame in sub.frames {
                        frame = WBFrame(
                            id: frame.id,
                            name: frame.name,
                            sourceName: frame.sourceName,
                            sourceURL: nil,
                            formatLabel: frame.formatLabel,
                            width: frame.width,
                            height: frame.height,
                            bits: frame.bits,
                            rawPixels: frame.rawPixels,
                            histogramBins: frame.histogramBins,
                            autoLo: frame.autoLo,
                            autoHi: frame.autoHi,
                            initialDisplay: frame.initialDisplay,
                            calibration: frame.calibration,
                            container: frame.container,
                            archive: zipSource,
                            channelIndex: frame.channelIndex,
                            isDerived: frame.isDerived,
                            sourceHash: frame.sourceHash,
                            lo: frame.lo,
                            hi: frame.hi,
                            displayInverted: frame.displayInverted,
                            midtone: frame.midtone,
                            useCalibration: frame.useCalibration,
                            marker: frame.marker,
                            lanes: frame.lanes
                        )
                        allFrames.append(frame)
                    }
                    warnings.append(contentsOf: sub.warnings)
                } catch {
                    warnings.append("\(entry.name) · \(error.localizedDescription)")
                }
            }
            guard !allFrames.isEmpty else {
                throw WBError.invalidData(warnings.first ?? "压缩包中没有支持的图像。")
            }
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
            throw WBError.unsupported("暂不支持此文件类型：.\(ext)")
        }

        guard !pages.isEmpty else { throw WBError.invalidData("没有可显示的图像。") }
        let decodedBytes = pages.reduce(0) { $0 + $1.pixels.count * 2 }
        guard decodedBytes <= remainingDecodedBytes else {
            throw WBError.limitExceeded("解码图像超出工作区内存上限（512 MiB），请分批打开。")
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
                : "\(stem(fileName)) · \(page.label.isEmpty ? "通道 \(idx + 1)" : page.label).\(ext)"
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
        return WBImportResult(frames: frames, warnings: [], isExperimentalCLX: ext == "clx")
    }

    static func makeMarker(from frame: WBFrame, targetWidth: Int, targetHeight: Int) -> WBMarker {
        let scale = Double(targetHeight) / Double(max(1, frame.height))
        let x = (Double(targetWidth) - Double(frame.width) * scale) / 2.0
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
            x: x,
            y: 0,
            scale: scale,
            alpha: 60,
            show: true,
            isDerived: frame.isDerived,
            sourceHash: frame.sourceHash
        )
    }
}

// MARK: - Project (.magicwb) Codec (v1/v2/v3 Backward Compatible, Non-Silent Legacy Handling)

enum WBProjectCodec {
    private static func encodeUInt16Base64(_ pixels: [UInt16]) -> String {
        var le = pixels
        #if _endian(big)
        for i in le.indices { le[i] = le[i].littleEndian }
        #endif
        return le.withUnsafeBytes { Data($0).base64EncodedString() }
    }

    private static func decodeUInt16Base64(_ b64: String, expectedCount: Int) throws -> [UInt16] {
        guard let data = Data(base64Encoded: b64), data.count == expectedCount * 2 else {
            throw WBError.invalidData("项目中的像素数据尺寸异常。")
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
            throw WBError.invalidData("Marker 灰度校准数据异常。")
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
            throw WBError.invalidData("Marker 灰度映射异常。")
        }
        return out
    }

    static func pack(frames: [WBFrame]) throws -> Data {
        guard !frames.isEmpty, frames.count <= WBFileLoader.maxWorkspaceFrames else {
            throw WBError.limitExceeded("请将项目分成多批保存（最多 512 张图像）。")
        }

        var uniqueContainers: [WBContainerSource] = []
        var containerIDs: [UUID: Int] = [:]
        var decodedTotal = 0
        for f in frames {
            if let c = f.container, containerIDs[c.id] == nil {
                containerIDs[c.id] = uniqueContainers.count
                uniqueContainers.append(c)
                decodedTotal += c.decodedBytes
            }
        }
        guard decodedTotal <= WBFileLoader.maxSharedDecodedBytes else {
            throw WBError.limitExceeded("项目的仪器图像数据过大，请分批保存。")
        }

        let sourcesArray: [[String: Any]] = uniqueContainers.map { c in
            [
                "name": c.name,
                "hash": c.sha256,
                "content": c.bytes.base64EncodedString(),
            ]
        }

        var framesArray: [[String: Any]] = []
        for f in frames {
            guard f.lanes.count <= 1024 else {
                throw WBError.limitExceeded("单张图像的泳道数不能超过 1024。")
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
                    ["x": l.x, "end": l.end, "name": l.name, "sample": l.sample] as [String: Any]
                },
            ]
            if let hash = f.sourceHash { dict["sourceHash"] = hash }
            if let c = f.container, let idx = containerIDs[c.id] {
                dict["containerIndex"] = idx
            } else {
                dict["gray"] = encodeUInt16Base64(f.rawPixels)
            }
            if let m = f.marker {
                guard m.scale.isFinite, m.scale >= 1e-8, m.scale <= 1e7,
                      abs(m.x) <= 1e7, abs(m.y) <= 1e7
                else {
                    throw WBError.invalidData("请先重置 Marker 位置。")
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
                    "initial": ["lo": m.lo, "hi": m.hi, "inv": m.inv, "bg": m.midtone] as [String: Any],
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
            "version": 2,
            "sources": sourcesArray,
            "frames": framesArray,
        ]
        let data = try JSONSerialization.data(withJSONObject: root)
        guard data.count <= WBFileLoader.maxSingleFileBytes else {
            throw WBError.limitExceeded("项目过大，请分批保存。")
        }
        return data
    }

    static func unpack(bytes: Data, remainingDecodedBytes: Int) throws -> WBImportResult {
        guard let root = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let appName = root["app"] as? String,
              appName == "OpenWB" || appName == "Open WB" || appName == "Magic WB",
              let version = root["version"] as? Int, [1, 2, 3].contains(version),
              let rawFrames = root["frames"] as? [[String: Any]],
              !rawFrames.isEmpty, rawFrames.count <= WBFileLoader.maxWorkspaceFrames
        else {
            throw WBError.invalidData("无法识别此项目版本或项目文件已损坏。")
        }

        let exposureDicts = version == 3
            ? rawFrames.filter { ($0["kind"] as? String) != "simulation" }
            : rawFrames
        let skippedSimulations = rawFrames.count - exposureDicts.count
        guard !exposureDicts.isEmpty else {
            throw WBError.invalidData("这是旧版绘图项目，没有可读取的曝光图。")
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
                throw WBError.limitExceeded("项目中的源文件数量过多。")
            }
            for src in rawSources {
                guard let name = src["name"] as? String,
                      let hash = src["hash"] as? String,
                      let b64 = src["content"] as? String,
                      let data = Data(base64Encoded: b64)
                else {
                    throw WBError.invalidData("无法读取项目中的仪器源文件。")
                }
                guard ZlibCodec.sha256Hex(data).lowercased() == hash.lowercased() else {
                    throw WBError.verificationFailed("项目中的源文件校验失败，请使用原始文件。")
                }
                let ext = (name as NSString).pathExtension.lowercased()
                let pages = ext == "fcz"
                    ? try FCZCodec.read(bytes: data)
                    : try ExposureCodec.read(bytes: data, fileName: name)
                let decodedBytes = pages.reduce(0) { $0 + $1.pixels.count * 2 }
                usedBudget += decodedBytes
                guard usedBudget <= remainingDecodedBytes else {
                    throw WBError.limitExceeded("项目的图像数据过大。")
                }
                let container = WBContainerSource(
                    name: WBFileLoader.cleanLeaf(name),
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
            guard let n = (dict[key] as? NSNumber)?.doubleValue, n.isFinite, n >= lo, n <= hi else {
                throw WBError.invalidData("项目中的参数 \(key) 无效。")
            }
            return n
        }

        var frames: [WBFrame] = []
        var skippedEdits = 0

        for d in exposureDicts {
            if let rawEdits = d["edits"], !(rawEdits is NSNull) {
                if let editsStr = rawEdits as? String {
                    if !editsStr.isEmpty { skippedEdits += 1 }
                } else {
                    skippedEdits += 1
                }
            }

            let w = Int(try num(d, "w", 1, 65_536))
            let h = Int(try num(d, "h", 1, 65_536))
            let (pxCount, pxOver) = w.multipliedReportingOverflow(by: h)
            guard !pxOver, pxCount <= RasterCodec.maxPixels else { throw WBError.limitExceeded("项目图像尺寸超限。") }
            let bits = Int(try num(d, "bits", 1, 64))
            let name = (d["name"] as? String) ?? "Blot"
            let sourceName = (d["source"] as? String) ?? name
            let derived = (d["derived"] as? Bool) ?? false
            let channel = (d["channel"] as? Int) ?? 0

            var page: DecodedRasterPage
            var container: WBContainerSource?
            var sourceHash: String? = (d["sourceHash"] as? String)

            if let cIdx = d["containerIndex"] as? Int {
                guard cIdx >= 0, cIdx < restoredContainers.count,
                      !restoredContainers[cIdx].usedChannels.contains(channel),
                      channel >= 0, channel < restoredContainers[cIdx].pages.count
                else {
                    throw WBError.invalidData("无法匹配项目中的原始通道。")
                }
                let matched = restoredContainers[cIdx].pages[channel]
                guard matched.width == w, matched.height == h, matched.bits == bits else {
                    throw WBError.invalidData("项目与原始图像的尺寸或位深不一致。")
                }
                restoredContainers[cIdx].usedChannels.insert(channel)
                page = matched
                container = restoredContainers[cIdx].container
                sourceHash = container?.sha256
            } else {
                guard let grayB64 = d["gray"] as? String else {
                    throw WBError.invalidData("项目缺少图像像素数据。")
                }
                let pixels = try decodeUInt16Base64(grayB64, expectedCount: w * h)
                usedBudget += pixels.count * 2
                guard usedBudget <= remainingDecodedBytes else {
                    throw WBError.limitExceeded("项目图像总内存超限。")
                }
                page = DecodedRasterPage(width: w, height: h, pixels: pixels, bits: bits, label: "", isDerived: derived)
                if let initial = d["initial"] as? [String: Any] {
                    let ilo = Int(try num(initial, "lo", 0, 65_534))
                    let ihi = Int(try num(initial, "hi", Double(ilo + 1), 65_535))
                    page.pngWindowRange = (ilo, ihi)
                    page.displayInverted = (initial["inv"] as? Bool) ?? false
                }
            }

            var frame = WBFileLoader.makeFrame(
                page: page,
                displayName: name,
                sourceName: sourceName,
                sourceURL: nil,
                sourceHash: sourceHash,
                container: container,
                archive: nil,
                channelIndex: channel
            )
            frame.useCalibration = ((d["useSettings"] as? Bool) ?? false) && frame.calibration != nil
            frame.lo = Int(try num(d, "lo", 0, 65_534))
            frame.hi = Int(try num(d, "hi", Double(frame.lo + 1), 65_535))
            frame.displayInverted = (d["inv"] as? Bool) ?? false
            frame.midtone = Int(try num(d, "bg", -100, 100))

            if let rawLanes = d["lanes"] as? [[String: Any]] {
                guard rawLanes.count <= 1024 else { throw WBError.invalidData("项目中的泳道数超过 1024。") }
                frame.lanes = try rawLanes.map { l in
                    let lx = try num(l, "x", 0, Double(w))
                    let lend = try num(l, "end", lx, Double(w))
                    return WBLane(
                        x: lx,
                        end: lend,
                        name: String(((l["name"] as? String) ?? "").prefix(120)),
                        sample: String(((l["sample"] as? String) ?? "").prefix(120))
                    )
                }
            }

            if let md = d["marker"] as? [String: Any] {
                let mw = Int(try num(md, "w", 1, 65_536))
                let mh = Int(try num(md, "h", 1, 65_536))
                let (mPx, mOver) = mw.multipliedReportingOverflow(by: mh)
                guard !mOver, mPx <= RasterCodec.maxPixels, let mGray = md["gray"] as? String else {
                    throw WBError.invalidData("项目中的 Marker 数据无效。")
                }
                let mPixels = try decodeUInt16Base64(mGray, expectedCount: mw * mh)
                usedBudget += mPixels.count * 2
                guard usedBudget <= remainingDecodedBytes else {
                    throw WBError.limitExceeded("项目图像总内存超限。")
                }
                let mBits = Int(try num(md, "bits", 1, 64))
                let mLo = Int(try num(md, "lo", 0, 65_534))
                let mHi = Int(try num(md, "hi", Double(mLo + 1), 65_535))
                let mInv = (md["inv"] as? Bool) ?? false
                let mBg = Int(try num(md, "bg", -100, 100))
                var mCal: WBDisplayCalibration?
                if let calDict = md["calibration"] as? [String: Any],
                   let initDict = md["initial"] as? [String: Any] {
                    let ilo = Int(try num(initDict, "lo", 0, 65_534))
                    let ihi = Int(try num(initDict, "hi", Double(ilo + 1), 65_535))
                    let ibg = Int(try num(initDict, "bg", -100, 100))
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
        let mustSaveAsNew = skippedEdits > 0 || skippedSimulations > 0
        if mustSaveAsNew {
            var parts: [String] = []
            if skippedEdits > 0 { parts.append("跳过 \(skippedEdits) 个旧版局部笔刷图层") }
            if skippedSimulations > 0 { parts.append("跳过 \(skippedSimulations) 张旧版绘图") }
            warnings.append("已载入原始曝光数据，\(parts.joined(separator: "，"))。当前版本仅保留全局无损显示调整，请另存为新项目以免覆盖旧文件。")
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
        return ("\(WBFileLoader.stem(frame.name))_显示副本.\(outExt)", isTIFF)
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
    /// Only bypasses LUT when the full display mapping is strictly identity (no invert, midtone == 0,
    /// linear gamma == 1.0, and window [0, 65535] for TIFF or unchanged PNG window).
    static func encodeSaveCopy(frame: WBFrame) throws -> Data {
        let (_, isTIFF) = suggestedSaveCopyName(for: frame)
        let bits = frame.bits == 8 ? 8 : 16
        let hasNonLinearGamma = frame.useCalibration && (frame.calibration?.gamma ?? 1.0) != 1.0
        let identityWindow = isTIFF
            ? (frame.lo == 0 && frame.hi == 65_535)
            : ((frame.lo == 0 && frame.hi == 65_535) ||
               (frame.lo == frame.initialDisplay.lo && frame.hi == frame.initialDisplay.hi))
        let direct = !frame.displayInverted && frame.midtone == 0 && !hasNonLinearGamma && identityWindow

        let pixels: [UInt16]
        let windowRange: (Int, Int)
        if direct {
            pixels = frame.rawPixels
            windowRange = (frame.lo, frame.hi)
        } else {
            let lut = WBDisplayEngine.grayMap(for: frame)
            pixels = frame.rawPixels.map { lut[Int($0)] }
            windowRange = (0, 65_535)
        }

        let bytes = isTIFF
            ? try RasterCodec.writeTIFF(width: frame.width, height: frame.height, pixels: pixels, bits: bits, markDerived: true)
            : try RasterCodec.writePNG(width: frame.width, height: frame.height, pixels: pixels, bits: bits, windowRange: windowRange, markDerived: true)

        // Readback verification
        let page = isTIFF ? try RasterCodec.decodeTIFF(bytes)[0] : try RasterCodec.decodePNG(bytes)
        guard page.width == frame.width, page.height == frame.height, page.bits == bits else {
            throw WBError.verificationFailed("保存前图像维度校验失败。")
        }
        if bits == 16 {
            guard page.pixels == pixels else { throw WBError.verificationFailed("保存前 16 位像素校验失败。") }
        } else {
            for i in 0..<pixels.count {
                let expected = UInt16(((Int(pixels[i]) + 128) / 257) * 257)
                if page.pixels[i] != expected {
                    throw WBError.verificationFailed("保存前 8 位像素校验失败。")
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
                markDerived: frame.isDerived
            )
            return ("\(WBFileLoader.stem(frame.name))_灰度.tif", data)
        case .derivedSCN:
            let pixels: [UInt16]
            let inverted: Bool
            let displayParams: (Int, Int, Int, Bool)?
            if options.bakeDisplayIntoSCN {
                let lut = WBDisplayEngine.grayMap(for: frame)
                let quant8 = frame.bits == 8 && frame.container != nil
                pixels = frame.rawPixels.map { v in
                    let idx = quant8 ? min(65_535, ((Int(v) + 128) / 257) * 257) : Int(v)
                    return lut[idx]
                }
                inverted = false
                displayParams = (frame.lo, frame.hi, frame.midtone, frame.displayInverted)
            } else {
                pixels = frame.rawPixels
                inverted = frame.displayInverted
                displayParams = nil
            }
            let data = try ExposureCodec.createDerivedSCN(
                width: frame.width,
                height: frame.height,
                pixels: pixels,
                sourceName: frame.sourceName,
                sourceHash: frame.sourceHash,
                sourceDerived: frame.isDerived,
                inverted: inverted,
                displayParameters: displayParams
            )
            return (derivedFileName(stemName: frame.name, ext: "scn"), data)
        case .derivedFCZ:
            let data = try FCZCodec.deriveDisplayCopy(frame: frame)
            let base = frame.container?.name ?? frame.name
            return (derivedFileName(stemName: base, ext: "fcz"), data)
        case .png, .tiff8, .tiff16:
            let suffix = options.isMerge ? "_合并" : "_显示"
            let data = try renderRasterExport(frame: frame, options: options)
            return ("\(WBFileLoader.stem(frame.name))\(suffix).\(options.format.fileExtension)", data)
        }
    }

    private static func renderRasterExport(frame: WBFrame, options: WBExportOptions) throws -> Data {
        let wantMarker = options.isMerge && options.includeMarker && frame.marker != nil
        let wantBoxes = options.isMerge && options.includeLaneBoxes && !frame.lanes.isEmpty
        let wantLabels = options.isMerge && options.includeLaneLabels && !frame.lanes.isEmpty
        let hasOverlay = wantMarker || wantBoxes || wantLabels

        let font = max(10, min(48, Int((Double(frame.width) / 90.0).rounded())))
        let lineH = Int(ceil(Double(font) * 1.45))
        let footerH = wantLabels ? (3 * lineH + font) : 0
        let outW = frame.width
        let outH = frame.height + footerH

        let lut = WBDisplayEngine.grayMap(for: frame)
        let screen = WBDisplayEngine.screenMap(for: frame, grayMap: lut)

        if options.format == .tiff8 || options.format == .tiff16 {
            let bits = options.format == .tiff8 ? 8 : 16
            var outPixels = [UInt16](repeating: 65_535, count: outW * outH)
            if bits == 8 {
                for i in 0..<frame.rawPixels.count {
                    outPixels[i] = UInt16(screen[Int(frame.rawPixels[i])]) * 257
                }
            } else if frame.bits == 8 && frame.container != nil {
                for i in 0..<frame.rawPixels.count {
                    let idx = min(65_535, ((Int(frame.rawPixels[i]) + 128) / 257) * 257)
                    outPixels[i] = lut[idx]
                }
            } else {
                for i in 0..<frame.rawPixels.count {
                    outPixels[i] = lut[Int(frame.rawPixels[i])]
                }
            }

            if hasOverlay, let overlayRGBA = renderOverlayBitmap(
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
            ) {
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
            return try RasterCodec.writeTIFF(width: outW, height: outH, pixels: outPixels, bits: bits, markDerived: true)
        }

        // PNG output (8-bit RGB composite with Magic WB DERIVED marker)
        guard let baseImage = WBDisplayEngine.renderCGImage(width: frame.width, height: frame.height, pixels: frame.rawPixels, screen: screen) else {
            throw WBError.invalidData("无法渲染导出图像。")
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
            throw WBError.invalidData("无法分配导出画布。")
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        // CGContext Y-up: blot sits at top (y = footerH ... outH)
        ctx.draw(baseImage, in: CGRect(x: 0, y: footerH, width: frame.width, height: frame.height))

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

        guard let composed = ctx.makeImage() else { throw WBError.invalidData("生成合并 PNG 失败。") }
        let rawPNG = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(rawPNG, UTType.png.identifier as CFString, 1, nil) else {
            throw WBError.invalidData("无法初始化 PNG 编码器。")
        }
        CGImageDestinationAddImage(dest, composed, nil)
        guard CGImageDestinationFinalize(dest) else { throw WBError.invalidData("PNG 编码失败。") }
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
        // Draw Marker clipped to blot bounds (Y-up: blot is y = footerH ..< outH)
        if includeMarker, let m = frame.marker, let markerCG = WBDisplayEngine.renderMarker(m) {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: footerH, width: frame.width, height: frame.height))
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
                    height: max(1, Double(frame.height) - Double(strokeW))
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
                    let topDownCenterY = Double(frame.height) + Double(font) / 2.0 + Double(lineH) * (Double(rowIdx) + 0.5)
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
