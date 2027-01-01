import CoreGraphics
import Foundation
import ImageIO

struct DecodedRasterPage: Sendable {
    var width: Int
    var height: Int
    var pixels: [UInt16]
    var bits: Int
    var label: String
    var windowRange: (lo: Int, hi: Int)?
    var isDerived: Bool = false
    // True only when decoding preserved the source's 16-bit grayscale samples.
    var isNativeGray16: Bool = false
    var displayInverted: Bool?
    var calibration: WBDisplayCalibration?
    var originalArchivePath: String?
    var legacyCalibrationChanged = false
    var canExportDerivedFCZ: Bool = false
}

/// Pure-Swift lossless 8/16-bit TIFF & PNG decoder/encoder with strict validation.
/// Never routes 16-bit scientific grayscale TIFF/PNG through an 8-bit display canvas.
enum RasterCodec {
    static let maxPixels = 64 * 1024 * 1024
    // Lossless grayscale copies must accommodate a full-size instrument plane.
    static let maxGrayPixels = ExposureCodec.maxTotalPixels
    static let maxBlockBytes = 256 * 1024 * 1024
    private static let displayTIFFDescription = "Open WB DERIVED DISPLAY"

    @inline(__always)
    private static func luma(_ r: Double, _ g: Double, _ b: Double) -> Double {
        (299.0 * r + 587.0 * g + 114.0 * b) / 1000.0
    }

    @inline(__always)
    private static func toGray16(
        value: Double,
        maxVal: Double,
        invert: Bool,
        alphaKind: Int,
        alpha: Double
    ) -> UInt16 {
        var v = value
        if alphaKind == 2 { v *= alpha / maxVal }
        if invert {
            v = maxVal - v
        } else if alphaKind != 0 {
            v = min(maxVal, v + maxVal - alpha)
        }
        let scaled = (v.rounded() * (65535.0 / maxVal)).rounded()
        return UInt16(min(65535.0, max(0.0, scaled)))
    }

    private static func checkSize(_ w: Int, _ h: Int, remaining: Int = maxPixels) throws -> Int {
        guard w > 0, h > 0 else { throw WBError.invalidData(L10n.tr("图像尺寸无效。")) }
        guard w <= 65_536, h <= 65_536 else { throw WBError.limitExceeded(L10n.tr("图像尺寸超过 65536 像素限制。")) }
        let (pixels, overflow) = w.multipliedReportingOverflow(by: h)
        guard !overflow, pixels <= remaining else {
            throw WBError.limitExceeded(L10n.tr("图像尺寸或总像素数过大，请拆分后再导入。"))
        }
        return pixels
    }

    // MARK: - TIFF Decompression Helpers

    private static func unpackBits(_ src: Data, expected: Int) throws -> Data {
        var out = Data(count: expected)
        var i = 0
        var j = 0
        let count = src.count
        try out.withUnsafeMutableBytes { outBuf in
            let dst = outBuf.bindMemory(to: UInt8.self)
            try src.withUnsafeBytes { inBuf in
                let inp = inBuf.bindMemory(to: UInt8.self)
                while j < expected {
                    guard i < count else { throw WBError.invalidData(L10n.tr("TIFF PackBits 数据不完整。")) }
                    let code = Int(inp[i])
                    i += 1
                    if code == 128 { continue }
                    let len = code < 128 ? (code + 1) : (257 - code)
                    guard j + len <= expected else { throw WBError.invalidData(L10n.tr("TIFF PackBits 解压越界。")) }
                    if code < 128 {
                        guard i + len <= count else { throw WBError.invalidData(L10n.tr("TIFF PackBits 字面段越界。")) }
                        for k in 0..<len { dst[j + k] = inp[i + k] }
                        i += len
                    } else {
                        guard i < count else { throw WBError.invalidData(L10n.tr("TIFF PackBits 重复字节缺失。")) }
                        let val = inp[i]
                        i += 1
                        for k in 0..<len { dst[j + k] = val }
                    }
                    j += len
                }
            }
        }
        return out
    }

    /// TIFF LZW (MSB-first packing, early code-width increment).
    private static func decodeLZW(_ src: Data, expected: Int) throws -> Data {
        var out = Data(count: expected)
        var prefix = [UInt16](repeating: 0, count: 4096)
        var suffix = [UInt8](repeating: 0, count: 4096)
        var stack = [UInt8](repeating: 0, count: 4096)
        var i = 0
        var j = 0
        var bitBuffer: UInt32 = 0
        var available = 0
        var width = 9
        var nextCode = 258
        var prevCode = -1
        var firstByte: UInt8 = 0
        let count = src.count

        try out.withUnsafeMutableBytes { outBuf in
            let dst = outBuf.bindMemory(to: UInt8.self)
            try src.withUnsafeBytes { inBuf in
                let inp = inBuf.bindMemory(to: UInt8.self)
                while true {
                    while available < width {
                        guard i < count else { throw WBError.invalidData(L10n.tr("TIFF LZW 码流意外结束。")) }
                        bitBuffer = (bitBuffer << 8) | UInt32(inp[i])
                        i += 1
                        available += 8
                    }
                    available -= width
                    let code = Int((bitBuffer >> UInt32(available)) & UInt32((1 << width) - 1))
                    if code == 257 { break }
                    if code == 256 {
                        width = 9
                        nextCode = 258
                        prevCode = -1
                        continue
                    }
                    guard code < nextCode || (code == nextCode && prevCode >= 0) else {
                        throw WBError.invalidData(L10n.tr("TIFF LZW 字典索引越界。"))
                    }
                    var cur = code
                    var top = 0
                    if cur == nextCode {
                        stack[top] = firstByte
                        top += 1
                        cur = prevCode
                    }
                    while cur >= 258 {
                        guard top < 4096 else { throw WBError.invalidData(L10n.tr("TIFF LZW 栈溢出。")) }
                        stack[top] = suffix[cur]
                        top += 1
                        cur = Int(prefix[cur])
                    }
                    guard j + top < expected else { throw WBError.invalidData(L10n.tr("TIFF LZW 解压超出块尺寸。")) }
                    firstByte = UInt8(cur)
                    dst[j] = firstByte
                    j += 1
                    while top > 0 {
                        top -= 1
                        dst[j] = stack[top]
                        j += 1
                    }
                    if prevCode >= 0 && nextCode < 4096 {
                        prefix[nextCode] = UInt16(prevCode)
                        suffix[nextCode] = firstByte
                        nextCode += 1
                        if width < 12 && nextCode == (1 << width) - 1 {
                            width += 1
                        }
                    }
                    prevCode = code
                }
            }
        }
        guard j == expected else { throw WBError.invalidData(L10n.tr("TIFF LZW 解压字节数不符。")) }
        return out
    }

    private static func applyOrientation(
        width w: Int,
        height h: Int,
        pixels: [UInt16],
        orientation: Int
    ) -> (width: Int, height: Int, pixels: [UInt16]) {
        if orientation == 1 { return (w, h, pixels) }
        let swap = orientation >= 5
        let outW = swap ? h : w
        let outH = swap ? w : h
        let flipX = orientation == 2 || orientation == 3 || orientation == 6 || orientation == 7
        let flipY = orientation == 3 || orientation == 4 || orientation == 7 || orientation == 8
        var dst = [UInt16](repeating: 0, count: pixels.count)
        for y in 0..<h {
            let rowOff = y * w
            for x in 0..<w {
                let u = swap ? y : x
                let v = swap ? x : y
                let dx = flipX ? (outW - 1 - u) : u
                let dy = flipY ? (outH - 1 - v) : v
                dst[dy * outW + dx] = pixels[rowOff + x]
            }
        }
        return (outW, outH, dst)
    }

    // MARK: - TIFF Decode / Encode

    static func decodeTIFF(_ src: Data) throws -> [DecodedRasterPage] {
        guard src.count >= 8 else { throw WBError.invalidData(L10n.tr("无法识别 TIFF 文件头。")) }
        let b0 = src[0], b1 = src[1]
        guard b0 == b1 && (b0 == 73 || b0 == 77) else { throw WBError.invalidData(L10n.tr("无法识别 TIFF 文件头。")) }
        let littleEndian = (b0 == 73)
        @inline(__always) func u16(_ p: Int) -> Int {
            Int(littleEndian ? src.readUInt16LE(at: p) : src.readUInt16BE(at: p))
        }
        @inline(__always) func u32(_ p: Int) -> Int {
            Int(littleEndian ? src.readUInt32LE(at: p) : src.readUInt32BE(at: p))
        }
        let magic = u16(2)
        if magic == 43 { throw WBError.unsupported(L10n.tr("暂不支持 BigTIFF，请另存为标准 TIFF。")) }
        guard magic == 42 else { throw WBError.invalidData(L10n.tr("无法识别 TIFF 文件头。")) }

        var pages: [DecodedRasterPage] = []
        var seenOffsets = Set<Int>()
        var offset = u32(4)
        var remainingPixels = maxPixels

        // Pre-scan all IFD tables and out-of-line tag payloads so corrupted pixel offsets
        // can never overlap TIFF headers or metadata directories.
        var reservedRanges: [Range<Int>] = [0..<8]
        do {
            var scanSeen = Set<Int>()
            var scanOffset = offset
            var scanPages = 0
            while scanOffset != 0 {
                guard !scanSeen.contains(scanOffset), scanOffset >= 8, scanOffset + 2 <= src.count else {
                    throw WBError.invalidData(L10n.tr("TIFF 页面目录无效。"))
                }
                guard scanPages < 512 else { throw WBError.limitExceeded(L10n.tr("TIFF 页数过多，请拆分后再导入。")) }
                scanSeen.insert(scanOffset)
                scanPages += 1
                let count = u16(scanOffset)
                let tableEnd = scanOffset + 2 + count * 12
                guard count <= 4096, tableEnd + 4 <= src.count else {
                    throw WBError.invalidData(L10n.tr("TIFF 目录项超出文件范围。"))
                }
                reservedRanges.append(scanOffset..<(tableEnd + 4))
                for idx in 0..<count {
                    let p = scanOffset + 2 + idx * 12
                    let type = u16(p + 2)
                    let len = u32(p + 4)
                    let elemSize: Int
                    switch type {
                    case 1, 2, 6, 7: elemSize = 1
                    case 3, 8: elemSize = 2
                    case 4, 9, 11, 13: elemSize = 4
                    case 5, 10, 12: elemSize = 8
                    default: elemSize = 0
                    }
                    if elemSize > 0, len > 0 {
                        let (byteLen, ov) = len.multipliedReportingOverflow(by: elemSize)
                        if !ov, byteLen > 4 {
                            let valStart = u32(p + 8)
                            if valStart >= 8, valStart <= src.count - byteLen {
                                reservedRanges.append(valStart..<(valStart + byteLen))
                            }
                        }
                    }
                }
                scanOffset = u32(tableEnd)
            }
        }
        reservedRanges.sort { $0.lowerBound < $1.lowerBound }
        var mergedReserved: [Range<Int>] = []
        mergedReserved.reserveCapacity(reservedRanges.count)
        for r in reservedRanges {
            if let last = mergedReserved.last, r.lowerBound <= last.upperBound {
                mergedReserved[mergedReserved.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                mergedReserved.append(r)
            }
        }
        func overlapsReserved(_ range: Range<Int>) -> Bool {
            var lo = 0, hi = mergedReserved.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if mergedReserved[mid].upperBound <= range.lowerBound {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            return lo < mergedReserved.count && mergedReserved[lo].lowerBound < range.upperBound
        }

        while offset != 0 {
            guard !seenOffsets.contains(offset), offset >= 8, offset + 2 <= src.count else {
                throw WBError.invalidData(L10n.tr("TIFF 页面目录无效。"))
            }
            guard pages.count < 512 else { throw WBError.limitExceeded(L10n.tr("TIFF 页数过多，请拆分后再导入。")) }
            seenOffsets.insert(offset)

            let entryCount = u16(offset)
            let end = offset + 2 + entryCount * 12
            guard entryCount <= 4096, end + 4 <= src.count else {
                throw WBError.invalidData(L10n.tr("TIFF 目录项超出文件范围。"))
            }
            var fields: [Int: Int] = [:]
            fields.reserveCapacity(entryCount)
            for idx in 0..<entryCount {
                let p = offset + 2 + idx * 12
                fields[u16(p)] = p
            }
            offset = u32(end)

            func readField(_ tag: Int, limit: Int = 1) throws -> [Int]? {
                guard let p = fields[tag] else { return nil }
                let type = u16(p + 2)
                let len = u32(p + 4)
                let step = type == 1 ? 1 : (type == 3 ? 2 : (type == 4 ? 4 : 0))
                guard step > 0, len > 0, len <= limit else {
                    throw WBError.invalidData(L10n.fmt("TIFF 图像参数无效（Tag %lld）。", tag))
                }
                let start = (len * step <= 4) ? (p + 8) : u32(p + 8)
                guard start >= 0, start + len * step <= src.count else {
                    throw WBError.invalidData(L10n.tr("TIFF 参数偏移越界。"))
                }
                var arr = [Int](repeating: 0, count: len)
                for k in 0..<len {
                    let q = start + k * step
                    arr[k] = step == 1 ? Int(src[q]) : (step == 2 ? u16(q) : u32(q))
                }
                return arr
            }

            func one(_ tag: Int, default fallback: Int? = nil) throws -> Int {
                if let vals = try readField(tag, limit: 1), let first = vals.first { return first }
                if let fallback { return fallback }
                throw WBError.invalidData(L10n.fmt("TIFF 缺少必要标签 %lld。", tag))
            }

            let w = try one(256)
            let h = try one(257)
            let samples = try one(277, default: 1)
            let photo = try one(262, default: samples == 1 ? 1 : -1)
            let gray = samples == 1 && (photo == 0 || photo == 1)
            let pixelCount = try checkSize(w, h, remaining: pages.isEmpty && gray ? maxGrayPixels : remainingPixels)
            remainingPixels -= pixelCount
            let isColor = (photo == 2)
            let isPalette = (photo == 3)
            let baseSamples = isColor ? 3 : 1
            guard (0...3).contains(photo) && (samples == baseSamples || samples == baseSamples + 1) else {
                throw WBError.unsupported(L10n.tr("仅支持灰度、RGB 或调色板 TIFF，请先转换图像颜色模式。"))
            }
            let alphaKind = samples > baseSamples ? (try readField(338, limit: samples)?.first ?? 0) : 0
            guard alphaKind <= 2 && !(isPalette && samples != 1) else {
                throw WBError.unsupported(L10n.tr("暂不支持该 TIFF 附加通道。"))
            }

            let depths = try readField(258, limit: samples) ?? [1]
            let depth = depths[0]
            guard (depths.count == 1 || depths.count == samples),
                  depths.allSatisfy({ $0 == depth }),
                  (depth == 8 || depth == 16 || (samples == 1 && (depth == 1 || depth == 2 || depth == 4)))
            else {
                throw WBError.unsupported(L10n.tr("请使用 8 位或 16 位无符号整数 TIFF。"))
            }
            let sampleFormats = try readField(339, limit: samples) ?? [1]
            guard sampleFormats.allSatisfy({ $0 == 1 }) else {
                throw WBError.unsupported(L10n.tr("暂不支持有符号或浮点 TIFF，请转换为无符号整数。"))
            }

            let maxSample = (1 << depth) - 1
            let cmap = isPalette ? (try readField(320, limit: 3 * (maxSample + 1))) : nil
            guard !isPalette || cmap?.count == 3 * (maxSample + 1) else {
                throw WBError.invalidData(L10n.tr("TIFF 调色板不完整。"))
            }

            let compression = try one(259, default: 1)
            let predictor = try one(317, default: 1)
            let orientation = try one(274, default: 1)
            let layout = try one(284, default: 1)
            let separate = (layout == 2)
            let fillOrder = try one(266, default: 1)
            guard [1, 5, 8, 32946, 32773].contains(compression) else {
                throw WBError.unsupported(L10n.tr("不支持该 TIFF 压缩方式，请另存为无压缩、LZW、Deflate 或 PackBits。"))
            }
            guard (predictor == 1 || (predictor == 2 && depth >= 8)),
                  fillOrder == 1,
                  (layout == 1 || separate),
                  (1...8).contains(orientation)
            else {
                throw WBError.unsupported(L10n.tr("不支持该 TIFF 编码方式。"))
            }

            let tiled = fields[324] != nil
            let bw = tiled ? try one(322) : w
            let bh = tiled ? try one(323) : min(h, try one(278, default: h))
            guard bw > 0, bh > 0 else { throw WBError.invalidData(L10n.tr("TIFF 分块尺寸无效。")) }

            let cols = (w + bw - 1) / bw
            let rowsBlocks = (h + bh - 1) / bh
            let (blocks, blkOver) = cols.multipliedReportingOverflow(by: rowsBlocks)
            let planes = separate ? samples : 1
            let stride = separate ? 1 : samples
            let (totalBlocks, tbOver) = blocks.multipliedReportingOverflow(by: planes)
            let (bwBits, bitsOver) = bw.multipliedReportingOverflow(by: depth * stride)
            let rowBytes = (bwBits + 7) / 8
            let (tileRow, trOver) = rowBytes.multipliedReportingOverflow(by: bh)
            let (tileBytes, tileOver) = tileRow.multipliedReportingOverflow(by: planes)
            let (allTileBytes, allOver) = blocks.multipliedReportingOverflow(by: tileBytes)
            guard !blkOver, !tbOver, !bitsOver, !trOver, !tileOver, !allOver,
                  totalBlocks <= 1_048_576,
                  tileBytes <= maxBlockBytes,
                  allTileBytes <= 4 * maxBlockBytes
            else {
                throw WBError.limitExceeded(L10n.tr("TIFF 图像分块过大或过多。"))
            }

            let offsets = try readField(tiled ? 324 : 273, limit: totalBlocks)
            let lengths = try readField(tiled ? 325 : 279, limit: totalBlocks)
            guard let offsets, offsets.count == totalBlocks,
                  (lengths != nil ? lengths!.count == totalBlocks : compression == 1)
            else {
                throw WBError.invalidData(L10n.tr("TIFF 分块信息不完整。"))
            }

            var pixels = [UInt16](repeating: 0, count: pixelCount)
            var s = [Int](repeating: 0, count: samples)

            // Pre-validate all block byte ranges: bounds, metadata overlap (O(log R)), and intra-page strip/tile overlap.
            var pageBlockRanges: [Range<Int>] = []
            pageBlockRanges.reserveCapacity(totalBlocks)
            for b in 0..<blocks {
                let y0 = (b / cols) * bh
                let ny = min(bh, h - y0)
                let expectedBytes = rowBytes * (tiled ? bh : ny)
                for p in 0..<planes {
                    let k = b + p * blocks
                    let start = offsets[k]
                    let len = lengths?[k] ?? expectedBytes
                    guard start >= 8, len > 0, start <= src.count - len else {
                        throw WBError.invalidData(L10n.tr("TIFF 图像分块已损坏。"))
                    }
                    let blockRange = start..<(start + len)
                    if overlapsReserved(blockRange) {
                        throw WBError.invalidData(L10n.tr("TIFF 图像分块偏移与目录元数据重叠，文件已损坏。"))
                    }
                    pageBlockRanges.append(blockRange)
                }
            }
            pageBlockRanges.sort { $0.lowerBound < $1.lowerBound }
            for i in 1..<pageBlockRanges.count {
                if pageBlockRanges[i].lowerBound < pageBlockRanges[i - 1].upperBound {
                    throw WBError.invalidData(L10n.tr("TIFF 图像分块偏移相互重叠，文件已损坏。"))
                }
            }

            for b in 0..<blocks {
                let x0 = (b % cols) * bw
                let y0 = (b / cols) * bh
                let nx = min(bw, w - x0)
                let ny = min(bh, h - y0)
                let expectedBytes = rowBytes * (tiled ? bh : ny)

                var planeDatas: [Data] = []
                planeDatas.reserveCapacity(planes)
                for p in 0..<planes {
                    let k = b + p * blocks
                    let start = offsets[k]
                    let len = lengths?[k] ?? expectedBytes
                    let blockRange = start..<(start + len)
                    let payload = src.subdata(in: blockRange)
                    switch compression {
                    case 1:
                        guard len >= expectedBytes else { throw WBError.invalidData(L10n.tr("TIFF 未压缩分块过短。")) }
                        planeDatas.append(payload)
                    case 5:
                        planeDatas.append(try decodeLZW(payload, expected: expectedBytes))
                    case 32773:
                        planeDatas.append(try unpackBits(payload, expected: expectedBytes))
                    default:
                        planeDatas.append(try ZlibCodec.inflate(
                            payload,
                            expectedSize: expectedBytes,
                            maxOutputSize: maxBlockBytes,
                            rawDeflate: false
                        ))
                    }
                }

                for y in 0..<ny {
                    var pos = (y0 + y) * w + x0
                    let line = y * rowBytes
                    for c in 0..<samples { s[c] = 0 }
                    for x in 0..<nx {
                        for c in 0..<samples {
                            let buf = separate ? planeDatas[c] : planeDatas[0]
                            let index = separate ? x : (x * samples + c)
                            let v: Int
                            if depth == 16 {
                                let q = line + index * 2
                                v = littleEndian
                                    ? (Int(buf[q]) | (Int(buf[q + 1]) << 8))
                                    : ((Int(buf[q]) << 8) | Int(buf[q + 1]))
                            } else if depth == 8 {
                                v = Int(buf[line + index])
                            } else {
                                let bit = index * depth
                                v = (Int(buf[line + (bit >> 3)]) >> (8 - depth - (bit & 7))) & maxSample
                            }
                            s[c] = predictor == 2 ? ((s[c] + v) & maxSample) : v
                        }
                        if isPalette, let cmap {
                            let idx = s[0]
                            let span = maxSample + 1
                            let g = luma(Double(cmap[idx]), Double(cmap[idx + span]), Double(cmap[idx + span * 2])).rounded()
                            pixels[pos] = UInt16(min(65535.0, max(0.0, g)))
                        } else {
                            let val = isColor ? luma(Double(s[0]), Double(s[1]), Double(s[2])) : Double(s[0])
                            let aVal = alphaKind != 0 ? Double(s[baseSamples]) : Double(maxSample)
                            pixels[pos] = toGray16(
                                value: val,
                                maxVal: Double(maxSample),
                                invert: photo == 0,
                                alphaKind: alphaKind,
                                alpha: aVal
                            )
                        }
                        pos += 1
                    }
                }
            }

            func readASCIIField(_ tag: Int) -> (value: String?, unreadable: Bool) {
                guard let p = fields[tag] else { return (nil, false) }
                let type = u16(p + 2)
                let len = u32(p + 4)
                if len == 0 { return ("", false) }
                guard (type == 2 || type == 1 || type == 7), len <= 4 * 1024 * 1024 else { return (nil, true) }
                let start = (len <= 4) ? (p + 8) : u32(p + 8)
                guard start >= 0, start + len <= src.count else { return (nil, true) }
                let raw = src.subdata(in: start..<(start + len))
                let text = String(decoding: raw, as: UTF8.self)
                    .replacingOccurrences(of: "\0", with: " ")
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \r\n\t"))
                return (text, false)
            }
            let descField = readASCIIField(270)
            let imageDesc = descField.value ?? ""
            let imageDescLower = imageDesc.lowercased()
            if imageDescLower.contains("open wb simulation") || imageDescLower.contains("magic wb simulation") {
                throw WBError.invalidData(L10n.tr("这是旧版绘图预览，无法作为曝光图导入。"))
            }
            let isDerivedTIFF = descField.unreadable
                || imageDescLower.contains("open wb derived")
                || imageDescLower.contains("magic wb derived")

            let oriented = applyOrientation(width: w, height: h, pixels: pixels, orientation: orientation)
            pages.append(DecodedRasterPage(
                width: oriented.width,
                height: oriented.height,
                pixels: oriented.pixels,
                bits: isPalette ? 16 : max(8, depth),
                label: L10n.fmt("第 %lld 页", pages.count + 1),
                windowRange: imageDesc.caseInsensitiveCompare(displayTIFFDescription) == .orderedSame ? (0, 65_535) : nil,
                isDerived: isDerivedTIFF,
                isNativeGray16: depth == 16 && samples == 1 && photo == 1
            ))
        }

        guard !pages.isEmpty else { throw WBError.invalidData(L10n.tr("TIFF 中未找到图像。")) }
        return pages
    }

    static func writeTIFF(
        width w: Int, height h: Int, pixels: [UInt16], bits: Int = 16,
        markDerived: Bool = true, displayBaked: Bool = false
    ) throws -> Data {
        let count = try checkSize(w, h, remaining: maxGrayPixels)
        guard pixels.count == count, bits == 8 || bits == 16 else {
            throw WBError.invalidData(L10n.tr("导出 TIFF 时像素数据或位深无效。"))
        }
        let byteCount = count * (bits / 8)
        let descBytes = Data(((displayBaked ? displayTIFFDescription : "Open WB DERIVED") + "\0").utf8)
        let swBytes = Data("Open WB\0".utf8)

        // Tag order MUST be strictly ascending per TIFF 6.0 spec.
        let tagCount = markDerived ? 12 : 10
        let afterIFD = 8 + 2 + tagCount * 12 + 4
        let descOffset = afterIFD
        let swOffset = descOffset + (markDerived ? descBytes.count : 0)
        let pixelOffset = swOffset + (markDerived ? swBytes.count : 0)

        var tags: [(id: UInt16, type: UInt16, count: UInt32, value: UInt32)] = [
            (256, 4, 1, UInt32(w)),
            (257, 4, 1, UInt32(h)),
            (258, 3, 1, UInt32(bits)),
            (259, 3, 1, 1),
            (262, 3, 1, 1), // BlackIsZero
        ]
        if markDerived {
            tags.append((270, 2, UInt32(descBytes.count), UInt32(descOffset))) // ImageDescription
        }
        tags.append((273, 4, 1, UInt32(pixelOffset)))
        tags.append((277, 3, 1, 1))
        tags.append((278, 4, 1, UInt32(h)))
        tags.append((279, 4, 1, UInt32(byteCount)))
        if markDerived {
            tags.append((305, 2, UInt32(swBytes.count), UInt32(swOffset))) // Software
        }
        tags.append((339, 3, 1, 1))

        var out = Data()
        out.reserveCapacity(pixelOffset + byteCount)
        out.append(contentsOf: [73, 73]) // II (little-endian)
        out.appendUInt16LE(42)
        out.appendUInt32LE(8)
        out.appendUInt16LE(UInt16(tags.count))
        for t in tags {
            out.appendUInt16LE(t.id)
            out.appendUInt16LE(t.type)
            out.appendUInt32LE(t.count)
            if t.type == 3 && t.count == 1 {
                out.appendUInt16LE(UInt16(t.value))
                out.appendUInt16LE(0)
            } else {
                out.appendUInt32LE(t.value)
            }
        }
        out.appendUInt32LE(0) // next IFD
        if markDerived {
            out.append(descBytes)
            out.append(swBytes)
        }

        if bits == 16 {
            var lePixels = pixels
            #if _endian(big)
            for i in lePixels.indices { lePixels[i] = lePixels[i].littleEndian }
            #endif
            lePixels.withUnsafeBytes { out.append(contentsOf: $0) }
        } else {
            var bytes8 = [UInt8](repeating: 0, count: count)
            for i in 0..<count {
                bytes8[i] = UInt8((Int(pixels[i]) + 128) / 257)
            }
            out.append(contentsOf: bytes8)
        }
        return out
    }

    // MARK: - PNG Decode / Encode

    // ImageIO may skip eXIf after IDAT. Read only the inline SHORT orientation in TIFF IFD0.
    private static func pngOrientation(_ src: Data, start: Int, end: Int) -> Int? {
        var base = start
        if end - base >= 6, src[base..<(base + 6)].elementsEqual("Exif\0\0".utf8) { base += 6 }
        guard end - base >= 8 else { return nil }
        let order = src.readUInt16BE(at: base)
        guard order == 0x4949 || order == 0x4D4D else { return nil }
        func short(_ offset: Int) -> Int {
            Int(order == 0x4949 ? src.readUInt16LE(at: offset) : src.readUInt16BE(at: offset))
        }
        func long(_ offset: Int) -> Int {
            Int(order == 0x4949 ? src.readUInt32LE(at: offset) : src.readUInt32BE(at: offset))
        }
        guard short(base + 2) == 42 else { return nil }
        let directory = base + long(base + 4)
        guard directory >= base + 8, directory + 2 <= end else { return nil }
        let count = short(directory)
        guard count <= (end - directory - 2) / 12 else { return nil }
        for index in 0..<count {
            let entry = directory + 2 + 12 * index
            if short(entry) == 274 && short(entry + 2) == 3 && long(entry + 4) == 1 {
                let value = short(entry + 8)
                return (1...8).contains(value) ? value : nil
            }
        }
        return nil
    }

    static func decodePNG(_ src: Data, rejectExifOrientation: Bool = false) throws -> DecodedRasterPage {
        guard src.count >= 33,
              src.readUInt32BE(at: 0) == 0x8950_4E47,
              src.readUInt32BE(at: 4) == 0x0D0A_1A0A,
              src.readUInt32BE(at: 8) == 13,
              src.readUInt32BE(at: 12) == 0x4948_4452
        else {
            throw WBError.invalidData(L10n.tr("PNG 文件头无效。"))
        }

        let w = Int(src.readUInt32BE(at: 16))
        let h = Int(src.readUInt32BE(at: 20))
        let bits = Int(src[24])
        let colorType = Int(src[25])
        let compressionMethod = src[26]
        let filterMethod = src[27]
        let interlace = Int(src[28])
        let pixelCount = try checkSize(w, h, remaining: colorType == 0 ? maxGrayPixels : maxPixels)

        let systemDecode = (colorType == 3 || bits < 8)
        let channelsByType: [Int: Int] = [0: 1, 2: 3, 4: 2, 6: 4]
        let channels = channelsByType[colorType] ?? 0
        guard (systemDecode || (channels > 0 && (bits == 8 || bits == 16))),
              compressionMethod == 0,
              filterMethod == 0,
              interlace <= 1
        else {
            throw WBError.unsupported(L10n.tr("暂不支持该 PNG 编码方式。"))
        }

        var idat = Data()
        var idatChunks = 0
        var ended = false
        var transparent: [Int]?
        var pngWindow: (lo: Int, hi: Int)?
        var derived = false
        var orientation: Int?

        var pos = 8
        while pos + 12 <= src.count {
            let len = Int(src.readUInt32BE(at: pos))
            let start = pos + 8
            let end = start + len
            guard end + 4 <= src.count else { throw WBError.invalidData(L10n.tr("PNG 数据块截断。")) }
            let typeData = src.subdata(in: (pos + 4)..<start)
            let crcRange = (pos + 4)..<end
            guard ZlibCodec.crc32(src.subdata(in: crcRange)) == src.readUInt32BE(at: end) else {
                throw WBError.invalidData(L10n.tr("PNG 校验失败，数据可能已损坏。"))
            }
            let tag = String(decoding: typeData, as: UTF8.self)
            if tag == "IDAT" {
                idatChunks += 1
                guard idatChunks < 65_536, idat.count + len <= maxBlockBytes else {
                    throw WBError.limitExceeded(L10n.tr("PNG 压缩数据过大或分块过多。"))
                }
                if len > 0 { idat.append(src.subdata(in: start..<end)) }
            } else if tag == "IEND" {
                guard len == 0 else { throw WBError.invalidData(L10n.tr("PNG 结束块无效。")) }
                ended = true
                break
            } else if tag == "eXIf", orientation == nil {
                orientation = pngOrientation(src, start: start, end: end)
                if rejectExifOrientation, let o = orientation, o != 1 {
                    throw WBError.verificationFailed(L10n.tr("旧项目中的 FCZ 曝光图包含 EXIF 方向信息，无法安全复用旧标注，请重新导入原始 FCZ 并核对标注。"))
                }
            } else if tag == "tEXt" && len < 64 {
                let note = String(decoding: src.subdata(in: start..<end), as: UTF8.self)
                if note == "Description\0Open WB DERIVED" || note == "Description\0Magic WB DERIVED" {
                    derived = true
                }
                if note == "Description\0Open WB SIMULATION" || note == "Description\0Magic WB SIMULATION" {
                    throw WBError.invalidData(L10n.tr("这是旧版绘图预览，无法作为曝光图导入。"))
                }
                let windowPrefix: String? = note.hasPrefix("Open WB Window\0")
                    ? "Open WB Window\0"
                    : (note.hasPrefix("Magic WB Window\0") ? "Magic WB Window\0" : nil)
                if let windowPrefix {
                    let parts = note.dropFirst(windowPrefix.count).split(separator: " ")
                    if parts.count == 2,
                       let lo = Int(parts[0]),
                       let hi = Int(parts[1]),
                       lo >= 0, lo < hi, hi <= 65_535 {
                        pngWindow = (lo, hi)
                    }
                }
            } else if tag == "tRNS" && !systemDecode {
                guard colorType < 4, len == channels * 2 else { throw WBError.invalidData(L10n.tr("PNG 透明块长度无效。")) }
                var t = [Int](repeating: 0, count: channels)
                for k in 0..<channels {
                    t[k] = Int(src.readUInt16BE(at: start + k * 2))
                }
                transparent = t
            } else if (src[pos + 4] & 32) == 0 {
                guard (pos == 8 && tag == "IHDR") || tag == "PLTE" else {
                    throw WBError.unsupported(L10n.fmt("PNG 包含不支持的关键数据块 %@。", tag))
                }
            }
            pos = end + 4
        }

        guard ended, !idat.isEmpty else { throw WBError.invalidData(L10n.tr("PNG 数据不完整。")) }
        if systemDecode {
            var page = try decodeViaImageIO(src, orientation: orientation)
            page.isDerived = derived
            page.windowRange = pngWindow
            return page
        }

        let bpp = channels * (bits / 8)
        let maxVal = (1 << bits) - 1
        let passes: [(Int, Int, Int, Int)] = interlace == 1
            ? [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
            : [(0, 0, 1, 1)]
        var expected = 0
        for (x0, y0, dx, dy) in passes where x0 < w && y0 < h {
            let pw = (w - x0 + dx - 1) / dx
            let ph = (h - y0 + dy - 1) / dy
            expected += (1 + pw * bpp) * ph
        }

        var raw = try ZlibCodec.inflate(idat, expectedSize: expected, maxOutputSize: maxBlockBytes, rawDeflate: false)
        var pixels = [UInt16](repeating: 0, count: pixelCount)
        let isRGB = (colorType == 2 || colorType == 6)
        let alphaKind = colorType >= 4 ? 2 : 0
        var s = [Int](repeating: 0, count: channels)

        try raw.withUnsafeMutableBytes { buf in
            let bytes = buf.bindMemory(to: UInt8.self)
            var cursor = 0
            for (x0, y0, dx, dy) in passes where x0 < w && y0 < h {
                let rowBytes = ((w - x0 + dx - 1) / dx) * bpp
                var y = y0
                while y < h {
                    let filter = Int(bytes[cursor])
                    cursor += 1
                    guard filter <= 4 else { throw WBError.invalidData(L10n.tr("PNG 行滤波方式无效。")) }
                    if filter != 0 {
                        for i in 0..<rowBytes {
                            let q = cursor + i
                            let a = i >= bpp ? Int(bytes[q - bpp]) : 0
                            let b = y > y0 ? Int(bytes[q - rowBytes - 1]) : 0
                            let pred: Int
                            switch filter {
                            case 1: pred = a
                            case 2: pred = b
                            case 3: pred = (a + b) >> 1
                            default:
                                let c = (i >= bpp && y > y0) ? Int(bytes[q - rowBytes - 1 - bpp]) : 0
                                let pa = abs(b - c), pb = abs(a - c), pc = abs(a + b - 2 * c)
                                pred = (pa <= pb && pa <= pc) ? a : (pb <= pc ? b : c)
                            }
                            bytes[q] = UInt8(truncatingIfNeeded: Int(bytes[q]) &+ pred)
                        }
                    }
                    var x = x0
                    while x < w {
                        for k in 0..<channels {
                            if bits == 8 {
                                s[k] = Int(bytes[cursor])
                                cursor += 1
                            } else {
                                s[k] = (Int(bytes[cursor]) << 8) | Int(bytes[cursor + 1])
                                cursor += 2
                            }
                        }
                        let isTrans = transparent.map { t in (0..<channels).allSatisfy { t[$0] == s[$0] } } ?? false
                        if isTrans {
                            pixels[y * w + x] = 65_535
                        } else {
                            let v = isRGB ? luma(Double(s[0]), Double(s[1]), Double(s[2])) : Double(s[0])
                            let aVal = alphaKind != 0 ? Double(s[channels - 1]) : Double(maxVal)
                            pixels[y * w + x] = toGray16(
                                value: v,
                                maxVal: Double(maxVal),
                                invert: false,
                                alphaKind: alphaKind,
                                alpha: aVal
                            )
                        }
                        x += dx
                    }
                    y += dy
                }
            }
        }

        let oriented = applyOrientation(width: w, height: h, pixels: pixels, orientation: orientation ?? 1)
        return DecodedRasterPage(
            width: oriented.width,
            height: oriented.height,
            pixels: oriented.pixels,
            bits: bits,
            label: L10n.fmt("第 %lld 页", 1),
            windowRange: pngWindow,
            isDerived: derived,
            isNativeGray16: bits == 16 && colorType == 0 && transparent == nil
        )
    }

    static func writePNG(
        width w: Int,
        height h: Int,
        pixels: [UInt16],
        bits: Int = 16,
        windowRange: (lo: Int, hi: Int)? = nil,
        markDerived: Bool = true
    ) throws -> Data {
        let count = try checkSize(w, h, remaining: maxGrayPixels)
        guard pixels.count == count, bits == 8 || bits == 16 else {
            throw WBError.invalidData(L10n.tr("导出 PNG 时像素数据或位深无效。"))
        }

        // Sub filter (type 1) operates bytewise on big-endian samples.
        var scanlines = Data(count: h + count * (bits / 8))
        scanlines.withUnsafeMutableBytes { rawBuf in
            let dst = rawBuf.bindMemory(to: UInt8.self)
            var p = 0
            var idx = 0
            for _ in 0..<h {
                dst[p] = 1
                p += 1
                var prevHi: UInt8 = 0
                var prevLo: UInt8 = 0
                for _ in 0..<w {
                    if bits == 16 {
                        let v = pixels[idx]
                        let hi = UInt8(v >> 8)
                        let lo = UInt8(v & 0xFF)
                        dst[p] = hi &- prevHi
                        dst[p + 1] = lo &- prevLo
                        prevHi = hi
                        prevLo = lo
                        p += 2
                    } else {
                        let v = UInt8((Int(pixels[idx]) + 128) / 257)
                        dst[p] = v &- prevLo
                        prevLo = v
                        p += 1
                    }
                    idx += 1
                }
            }
        }

        let compressed = try ZlibCodec.deflate(scanlines, rawDeflate: false)
        var ihdr = Data(count: 13)
        ihdr.replaceSubrange(0..<4, with: withUnsafeBytes(of: UInt32(w).bigEndian) { Data($0) })
        ihdr.replaceSubrange(4..<8, with: withUnsafeBytes(of: UInt32(h).bigEndian) { Data($0) })
        ihdr[8] = UInt8(bits)
        ihdr[9] = 0 // Grayscale

        var chunks: [(String, Data)] = [
            ("IHDR", ihdr),
        ]
        if markDerived {
            chunks.append(("tEXt", Data("Software\0Open WB".utf8)))
            chunks.append(("tEXt", Data("Description\0Open WB DERIVED".utf8)))
        }
        if let windowRange {
            chunks.append(("tEXt", Data("Open WB Window\0\(windowRange.lo) \(windowRange.hi)".utf8)))
        }
        chunks.append(("IDAT", compressed))
        chunks.append(("IEND", Data()))

        var out = Data([137, 80, 78, 71, 13, 10, 26, 10])
        out.reserveCapacity(compressed.count + 256)
        for (type, body) in chunks {
            out.appendUInt32BE(UInt32(body.count))
            let typeBytes = Data(type.utf8)
            var crcInput = Data()
            crcInput.reserveCapacity(4 + body.count)
            crcInput.append(typeBytes)
            crcInput.append(body)
            out.append(crcInput)
            out.appendUInt32BE(ZlibCodec.crc32(crcInput))
        }
        return out
    }

    static func markExportPNG(_ src: Data) throws -> Data {
        guard src.count >= 33,
              src.readUInt32BE(at: 0) == 0x8950_4E47,
              src.readUInt32BE(at: 8) == 13,
              src.readUInt32BE(at: 12) == 0x4948_4452
        else {
            throw WBError.invalidData(L10n.tr("导出 PNG 标记校验失败。"))
        }
        let payload = Data("Description\0Open WB DERIVED".utf8)
        let typeBytes = Data("tEXt".utf8)
        var crcInput = Data()
        crcInput.append(typeBytes)
        crcInput.append(payload)
        var out = Data()
        out.reserveCapacity(src.count + 12 + payload.count)
        out.append(src.subdata(in: 0..<33))
        out.appendUInt32BE(UInt32(payload.count))
        out.append(crcInput)
        out.appendUInt32BE(ZlibCodec.crc32(crcInput))
        out.append(src.subdata(in: 33..<src.count))
        return out
    }

    // MARK: - General Bitmap (JPEG / BMP / WebP / Indexed PNG)

    static func decodeBitmap(_ src: Data) throws -> DecodedRasterPage {
        guard src.count >= 12 else { throw WBError.invalidData(L10n.tr("图像文件过短。")) }
        if src.readUInt32BE(at: 0) == 0x8950_4E47 && src.readUInt32BE(at: 4) == 0x0D0A_1A0A {
            return try decodePNG(src)
        }
        let isJPEG = src[0] == 0xFF && src[1] == 0xD8 && src[2] == 0xFF
        let isBMP = src[0] == 0x42 && src[1] == 0x4D
        let isWebP = src.readUInt32BE(at: 0) == 0x5249_4646 && src.readUInt32BE(at: 8) == 0x5745_4250
        let isGIF = src.readUInt32BE(at: 0) == 0x4749_4638
        guard isJPEG || isBMP || isWebP || isGIF else {
            throw WBError.unsupported(L10n.tr("无法识别此图像，请选择 TIFF、PNG、JPEG、WebP 或 BMP 文件。"))
        }
        return try decodeViaImageIO(src)
    }

    private static func imageOrientation(_ source: CGImageSource) -> Int {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (1...8).contains(orientation) ? orientation : 1
    }

    private static func decodeViaImageIO(_ src: Data, orientation: Int? = nil) throws -> DecodedRasterPage {
        guard let source = CGImageSourceCreateWithData(src as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw WBError.invalidData(L10n.tr("系统无法解码此图像，文件可能已损坏。"))
        }
        let w = cg.width
        let h = cg.height
        let pixelCount = try checkSize(w, h)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        var rgba = [UInt8](repeating: 255, count: pixelCount * 4)
        let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { throw WBError.invalidData(L10n.tr("无法分配图像解码缓冲区。")) }

        var pixels = [UInt16](repeating: 0, count: pixelCount)
        for i in 0..<pixelCount {
            let p = i * 4
            let g = Int(luma(Double(rgba[p]), Double(rgba[p + 1]), Double(rgba[p + 2])).rounded())
            pixels[i] = UInt16(min(255, max(0, g)) * 257)
        }
        let oriented = applyOrientation(width: w, height: h, pixels: pixels, orientation: orientation ?? imageOrientation(source))
        return DecodedRasterPage(
            width: oriented.width, height: oriented.height, pixels: oriented.pixels, bits: 8, label: L10n.fmt("第 %lld 页", 1)
        )
    }
}
