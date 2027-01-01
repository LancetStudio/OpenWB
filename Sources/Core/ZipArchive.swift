import Foundation

struct ZipEntry: Sendable {
    let name: String
    let path: String
    let bytes: Data
}

struct ZipAddition: Sendable {
    let name: String
    let bytes: Data
}

enum ZipReadMode: Sendable {
    case general
    case fcz
}

/// Safe ZIP reader and lossless result bundler.
/// Preserves original local records byte-for-byte; rejects ZIP64, encrypted entries,
/// symlinks, traversal paths, overlapping extents, and decompression bombs.
enum ZipArchive {
    static let maxArchiveBytes = 384 * 1024 * 1024
    static let maxEntryExpandedBytes = 160 * 1024 * 1024
    static let maxTotalExpandedBytes = 256 * 1024 * 1024
    static let maxBundleExpandedBytes = 512 * 1024 * 1024
    static let maxEntries = 4096
    static let maxReadFiles = 512
    static let maxAdditions = 128

    static func bundleLimitMessage(sourceFiles: Int, results: Int) -> String? {
        if results > maxAdditions {
            return L10n.fmt("每次最多打包 %lld 张结果图，请减少图像数量或单独导出。", maxAdditions)
        }
        if sourceFiles + results > maxReadFiles {
            return L10n.fmt("原图和结果图合计超过 %lld 个文件，打包后无法重新打开，请单独导出。", maxReadFiles)
        }
        return nil
    }

    private static let gb18030Encoding: String.Encoding = {
        let cf = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String.Encoding(rawValue: cf)
    }()

    private static func decodeName(_ raw: Data, utf8Flag: Bool) throws -> String {
        if let str = String(data: raw, encoding: .utf8) {
            return str
        }
        if !utf8Flag, let gb = String(data: raw, encoding: gb18030Encoding) {
            return gb
        }
        throw WBError.invalidData(L10n.tr("无法可靠识别 ZIP 文件名，请先在访达中解压。"))
    }

    private static func sourcePath(_ name: String) -> String {
        var path = name.replacingOccurrences(of: "\\", with: "/")
        while path.hasPrefix("./") && path.count > 2 { path.removeFirst(2) }
        return path
    }

    /// Normalize paths case-insensitively (NFC + uppercased) for collision checks,
    /// while refusing drive prefixes, control chars, traversal, and trailing dots/spaces.
    static func normalizedPathKey(_ rawName: String, allowSourceForm: Bool = false) throws -> String {
        guard !rawName.isEmpty, rawName.count <= 4096 else {
            throw WBError.invalidData(L10n.tr("ZIP 中含有不安全的文件路径或链接，已停止处理。"))
        }
        let path = (allowSourceForm ? sourcePath(rawName) : rawName).precomposedStringWithCanonicalMapping.uppercased()
        for scalar in path.unicodeScalars {
            let v = scalar.value
            if v <= 0x1F || v == 0x7F || scalar == ":" || scalar == "\\" {
                throw WBError.invalidData(L10n.tr("ZIP 中含有不安全的文件路径或链接，已停止处理。"))
            }
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count <= 128 else {
            throw WBError.invalidData(L10n.tr("ZIP 目录层级过深，已停止处理。"))
        }
        for comp in components {
            if comp.isEmpty || comp == "." || comp == ".." || comp.hasSuffix(" ") || comp.hasSuffix(".") {
                throw WBError.invalidData(L10n.tr("ZIP 中含有不安全的文件路径或链接，已停止处理。"))
            }
        }
        return path
    }

    private static func filterEntry(rawName: Data, utf8Flag: Bool, mode: ZipReadMode) throws -> (name: String, path: String)? {
        let path = sourcePath(try decodeName(rawName, utf8Flag: utf8Flag))
        if path.hasPrefix("/") { return nil }
        for scalar in path.unicodeScalars {
            if scalar.value <= 0x1F || scalar.value == 0x7F { return nil }
        }
        if path.count >= 2 {
            let chars = Array(path.prefix(2))
            if chars[0].isLetter && chars[1] == ":" { return nil }
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.contains(where: { $0 == ".." || $0 == "__MACOSX" || $0.hasPrefix("._") || $0.isEmpty }) {
            return nil
        }
        guard let name = parts.last, !name.isEmpty else { return nil }
        let lower = name.lowercased()
        switch mode {
        case .fcz:
            if lower.hasSuffix(".png") || lower == "analysis.xml" || lower == "run.xml" || lower == "info.xml" {
                return (name, path)
            }
            if lower == "derived.json" || (lower.hasPrefix("derived (") && lower.hasSuffix(").json")) {
                return (name, path)
            }
            return nil
        case .general:
            let allowed = ["tif", "tiff", "scn", "mscn", "clx", "1sc", "fcz", "png", "jpg", "jpeg", "webp", "bmp"]
            let ext = (name as NSString).pathExtension.lowercased()
            return allowed.contains(ext) ? (name, path) : nil
        }
    }

    private static func extractUnicodeNames(
        from bytes: Data,
        extraStart: Int,
        extraEnd: Int,
        rawName: Data,
        names: inout Set<String>
    ) throws {
        var p = extraStart
        while p < extraEnd {
            guard p + 4 <= extraEnd else { throw WBError.invalidData(L10n.tr("ZIP 扩展字段不完整。")) }
            let tag = bytes.readUInt16LE(at: p)
            let len = Int(bytes.readUInt16LE(at: p + 2))
            p += 4
            guard p + len <= extraEnd else { throw WBError.invalidData(L10n.tr("ZIP 扩展字段长度异常。")) }
            if tag == 0x0001 || tag == 0x9901 {
                throw WBError.unsupported(L10n.tr("暂不支持分卷、加密或 ZIP64 文件，请先在访达中解压。"))
            }
            if tag == 0x7075 {
                guard len >= 6, len <= 4101,
                      bytes[p] == 1,
                      bytes.readUInt32LE(at: p + 1) == ZlibCodec.crc32(rawName)
                else {
                    throw WBError.invalidData(L10n.tr("ZIP Unicode 路径字段校验失败。"))
                }
                let uData = bytes.subdata(in: (p + 5)..<(p + len))
                let uName = try decodeName(uData, utf8Flag: true)
                names.insert(uName)
            }
            p += len
        }
    }

    static func unzip(_ bytes: Data, mode: ZipReadMode = .general) throws -> [ZipEntry] {
        guard !bytes.isEmpty else { throw WBError.invalidData(L10n.tr("文件为空或无法读取。")) }
        guard bytes.count <= maxArchiveBytes else {
            throw WBError.limitExceeded(L10n.tr("ZIP 文件超过 384 MiB，请分批导入。"))
        }
        guard bytes.count >= 22 else { throw WBError.invalidData(L10n.tr("ZIP 目录或数据不完整，无法读取。")) }

        var eocd = bytes.count - 22
        let minEocd = max(0, eocd - 65_535)
        while eocd >= minEocd {
            if bytes.readUInt32LE(at: eocd) == 0x0605_4B50 &&
                eocd + 22 + Int(bytes.readUInt16LE(at: eocd + 20)) == bytes.count {
                break
            }
            eocd -= 1
        }
        guard eocd >= minEocd else { throw WBError.invalidData(L10n.tr("ZIP 目录或数据不完整，无法读取。")) }

        let count = Int(bytes.readUInt16LE(at: eocd + 10))
        let centralSize = Int(bytes.readUInt32LE(at: eocd + 12))
        let centralOffset = Int(bytes.readUInt32LE(at: eocd + 16))
        if bytes.readUInt32LE(at: eocd + 4) != 0 ||
            Int(bytes.readUInt16LE(at: eocd + 8)) != count ||
            count == 65_535 ||
            centralOffset == Int(UInt32.max) ||
            centralSize == Int(UInt32.max) ||
            (eocd >= 20 && bytes.readUInt32LE(at: eocd - 20) == 0x0706_4B50) {
            throw WBError.unsupported(L10n.tr("暂不支持分卷或 ZIP64，请先在访达中解压。"))
        }
        guard count <= maxEntries else {
            throw WBError.limitExceeded(L10n.tr("ZIP 条目过多，请先在访达中解压。"))
        }
        guard centralOffset >= 0, centralOffset + centralSize == eocd else {
            throw WBError.invalidData(L10n.tr("ZIP 中央目录偏移无效。"))
        }

        struct Pending {
            let local: Int
            let dataStart: Int
            let dataEnd: Int
            let name: String
            let path: String
            let uncompressedSize: Int
            let method: UInt16
            let crc: UInt32
        }

        var pending: [Pending] = []
        var totalExpanded = 0
        var cursor = centralOffset

        for _ in 0..<count {
            let at = cursor
            guard at + 46 <= eocd,
                  bytes.readUInt32LE(at: at) == 0x0201_4B50,
                  bytes.readUInt16LE(at: at + 34) == 0
            else {
                throw WBError.invalidData(L10n.tr("ZIP 目录记录损坏。"))
            }
            let flags = bytes.readUInt16LE(at: at + 8)
            let method = bytes.readUInt16LE(at: at + 10)
            let crc = bytes.readUInt32LE(at: at + 16)
            let packed = Int(bytes.readUInt32LE(at: at + 20))
            let size = Int(bytes.readUInt32LE(at: at + 24))
            let nameLen = Int(bytes.readUInt16LE(at: at + 28))
            let extraLen = Int(bytes.readUInt16LE(at: at + 30))
            let commentLen = Int(bytes.readUInt16LE(at: at + 32))
            let extAttr = bytes.readUInt32LE(at: at + 38)
            let local = Int(bytes.readUInt32LE(at: at + 42))

            let nameEnd = at + 46 + nameLen
            let extraEnd = nameEnd + extraLen
            cursor = extraEnd + commentLen
            guard cursor <= eocd, nameLen > 0, nameLen <= 4096 else {
                throw WBError.invalidData(L10n.tr("ZIP 目录记录长度异常。"))
            }

            // Reject symlinks and special Unix file modes
            let modeBits = extAttr >> 28
            if (modeBits != 0 && modeBits != 4 && modeBits != 8) || (extAttr & 0x400) != 0 {
                throw WBError.invalidData(L10n.tr("ZIP 包含符号链接或非常规文件，已停止读取。"))
            }

            let rawName = bytes.subdata(in: (at + 46)..<nameEnd)
            let utf8Flag = (flags & 0x0800) != 0
            var allNames: Set<String> = [try decodeName(rawName, utf8Flag: utf8Flag)]
            try extractUnicodeNames(from: bytes, extraStart: nameEnd, extraEnd: extraEnd, rawName: rawName, names: &allNames)

            guard let filtered = try filterEntry(rawName: rawName, utf8Flag: utf8Flag, mode: mode) else {
                continue
            }
            if (flags & 0x0041) != 0 {
                throw WBError.unsupported(L10n.tr("ZIP 中包含加密文件，请先解密。"))
            }
            guard method == 0 || method == 8 else {
                throw WBError.unsupported(L10n.tr("ZIP 使用了不支持的压缩方式，请先在访达中解压。"))
            }
            guard local >= 0, local + 30 <= centralOffset,
                  bytes.readUInt32LE(at: local) == 0x0403_4B50,
                  bytes.readUInt16LE(at: local + 6) == flags,
                  bytes.readUInt16LE(at: local + 8) == method,
                  Int(bytes.readUInt16LE(at: local + 26)) == nameLen
            else {
                throw WBError.invalidData(L10n.tr("ZIP 本地文件头与目录不一致。"))
            }
            let localExtraLen = Int(bytes.readUInt16LE(at: local + 28))
            let localNameRange = (local + 30)..<(local + 30 + nameLen)
            let dataStart = local + 30 + nameLen + localExtraLen
            guard dataStart + packed <= centralOffset,
                  bytes.subdata(in: localNameRange) == rawName,
                  method != 0 || packed == size
            else {
                throw WBError.invalidData(L10n.tr("ZIP 数据偏移或文件名校验失败。"))
            }
            try extractUnicodeNames(
                from: bytes,
                extraStart: local + 30 + nameLen,
                extraEnd: dataStart,
                rawName: rawName,
                names: &allNames
            )
            if (flags & 0x0008) == 0 {
                guard bytes.readUInt32LE(at: local + 14) == crc,
                      Int(bytes.readUInt32LE(at: local + 18)) == packed,
                      Int(bytes.readUInt32LE(at: local + 22)) == size
                else {
                    throw WBError.invalidData(L10n.tr("ZIP 本地记录长度或 CRC 校验不一致。"))
                }
            }

            totalExpanded += size
            if size > maxEntryExpandedBytes ||
                totalExpanded > maxTotalExpandedBytes ||
                pending.count >= maxReadFiles ||
                (packed > 0 && size > packed * 1100) {
                throw WBError.limitExceeded(L10n.tr("ZIP 中图像过多或解压后过大，请分批导入。"))
            }
            pending.append(Pending(
                local: local,
                dataStart: dataStart,
                dataEnd: dataStart + packed,
                name: filtered.name,
                path: filtered.path,
                uncompressedSize: size,
                method: method,
                crc: crc
            ))
        }
        guard cursor == eocd else { throw WBError.invalidData(L10n.tr("ZIP 中央目录尾端不匹配。")) }

        let ordered = pending.sorted { $0.local < $1.local }
        for i in ordered.indices.dropFirst() {
            if ordered[i].local < ordered[i - 1].dataEnd {
                throw WBError.invalidData(L10n.tr("ZIP 中存在重叠的文件记录，已停止读取。"))
            }
        }

        var results: [ZipEntry] = []
        results.reserveCapacity(pending.count)
        for item in pending {
            let compressed = bytes.subdata(in: item.dataStart..<item.dataEnd)
            let decoded: Data
            if item.method == 8 {
                decoded = try ZlibCodec.inflate(
                    compressed,
                    expectedSize: item.uncompressedSize,
                    maxOutputSize: maxEntryExpandedBytes,
                    rawDeflate: true
                )
            } else {
                decoded = compressed
            }
            guard ZlibCodec.crc32(decoded) == item.crc else {
                throw WBError.invalidData(L10n.tr("ZIP 中的文件未通过 CRC 校验，请检查文件是否完整。"))
            }
            results.append(ZipEntry(name: item.name, path: item.path, bytes: decoded))
        }
        return results
    }

    // MARK: - Lossless Result Bundler

    private struct SourceExtent {
        let local: Int
        let end: Int
        let dataAt: Int
        let centralRelativeOffset: Int
        let names: Set<String>
        let method: UInt16
        let flags: UInt16
        var replacement: Data?
    }

    private struct SourceIndex {
        let locals: Data
        let directory: Data
        let comment: Data
        let count: Int
        let imageCount: Int
        let imageBytes: Int
        var extents: [SourceExtent]
    }

    private static func indexSource(_ bytes: Data, taken: inout Set<String>) throws -> SourceIndex {
        guard bytes.count >= 22 else { throw WBError.invalidData(L10n.tr("ZIP 目录或文件记录不完整，无法保留原文件。")) }
        guard bytes.count <= maxArchiveBytes else { throw WBError.limitExceeded(L10n.tr("ZIP 文件过大，请分批导出。")) }

        var eocd = bytes.count - 22
        let minEocd = max(0, eocd - 65_535)
        while eocd >= minEocd {
            if bytes.readUInt32LE(at: eocd) == 0x0605_4B50 &&
                eocd + 22 + Int(bytes.readUInt16LE(at: eocd + 20)) == bytes.count {
                break
            }
            eocd -= 1
        }
        guard eocd >= minEocd else { throw WBError.invalidData(L10n.tr("ZIP 目录或文件记录不完整，无法保留原文件。")) }

        let count = Int(bytes.readUInt16LE(at: eocd + 10))
        let dirSize = Int(bytes.readUInt32LE(at: eocd + 12))
        let offset = Int(bytes.readUInt32LE(at: eocd + 16))
        if bytes.readUInt32LE(at: eocd + 4) != 0 ||
            Int(bytes.readUInt16LE(at: eocd + 8)) != count ||
            count == 65_535 ||
            offset == Int(UInt32.max) ||
            dirSize == Int(UInt32.max) ||
            (eocd >= 20 && bytes.readUInt32LE(at: eocd - 20) == 0x0706_4B50) {
            throw WBError.unsupported(L10n.tr("暂不支持分卷、加密或 ZIP64 文件，请先在访达中解压。"))
        }
        guard offset + dirSize == eocd else { throw WBError.invalidData(L10n.tr("ZIP 目录或文件记录不完整。")) }
        guard count <= maxEntries else { throw WBError.limitExceeded(L10n.tr("ZIP 条目过多。")) }

        var extents: [SourceExtent] = []
        extents.reserveCapacity(count)
        var pos = offset
        var expanded = 0
        var imageCount = 0
        var imageBytes = 0

        for _ in 0..<count {
            let c = pos
            guard c + 46 <= eocd, bytes.readUInt32LE(at: c) == 0x0201_4B50 else {
                throw WBError.invalidData(L10n.tr("ZIP 目录记录无效。"))
            }
            let flags = bytes.readUInt16LE(at: c + 8)
            let method = bytes.readUInt16LE(at: c + 10)
            let sum = bytes.readUInt32LE(at: c + 16)
            let packed = Int(bytes.readUInt32LE(at: c + 20))
            let size = Int(bytes.readUInt32LE(at: c + 24))
            let n = Int(bytes.readUInt16LE(at: c + 28))
            let extraLen = Int(bytes.readUInt16LE(at: c + 30))
            let commentLen = Int(bytes.readUInt16LE(at: c + 32))
            let extAttr = bytes.readUInt32LE(at: c + 38)
            let local = Int(bytes.readUInt32LE(at: c + 42))

            let extraAt = c + 46 + n
            let extraEnd = extraAt + extraLen
            pos = extraEnd + commentLen
            guard pos <= eocd, n > 0, n <= 4096 else { throw WBError.invalidData(L10n.tr("ZIP 条目长度异常。")) }
            if (flags & 0x2041) != 0 || bytes.readUInt16LE(at: c + 34) != 0 ||
                local == Int(UInt32.max) || packed == Int(UInt32.max) || size == Int(UInt32.max) {
                throw WBError.unsupported(L10n.tr("暂不支持加密、分卷或 ZIP64 文件。"))
            }
            let kind = extAttr >> 28
            if (kind != 0 && kind != 4 && kind != 8) || (extAttr & 0x400) != 0 {
                throw WBError.invalidData(L10n.tr("ZIP 包含不安全链接，已停止打包。"))
            }
            expanded += size
            if expanded > maxBundleExpandedBytes || (packed > 0 && size > packed * 1100) {
                throw WBError.limitExceeded(L10n.tr("ZIP 解压后过大。"))
            }
            guard local + 30 <= offset,
                  bytes.readUInt32LE(at: local) == 0x0403_4B50,
                  bytes.readUInt16LE(at: local + 6) == flags,
                  bytes.readUInt16LE(at: local + 8) == method,
                  Int(bytes.readUInt16LE(at: local + 26)) == n,
                  method != 0 || size == packed
            else {
                throw WBError.invalidData(L10n.tr("ZIP 本地记录损坏。"))
            }
            let localExtra = local + 30 + n
            let dataAt = localExtra + Int(bytes.readUInt16LE(at: local + 28))
            var end = dataAt + packed
            guard end <= offset else { throw WBError.invalidData(L10n.tr("ZIP 数据越界。")) }

            let rawName = bytes.subdata(in: (c + 46)..<extraAt)
            if try filterEntry(rawName: rawName, utf8Flag: flags & 0x0800 != 0, mode: .general) != nil {
                imageCount += 1
                imageBytes += size
            }
            guard bytes.subdata(in: (local + 30)..<localExtra) == rawName else {
                throw WBError.invalidData(L10n.tr("ZIP 文件名不一致。"))
            }
            var names: Set<String> = [try decodeName(rawName, utf8Flag: (flags & 0x0800) != 0)]
            try extractUnicodeNames(from: bytes, extraStart: extraAt, extraEnd: extraEnd, rawName: rawName, names: &names)
            try extractUnicodeNames(from: bytes, extraStart: localExtra, extraEnd: dataAt, rawName: rawName, names: &names)

            for name in names {
                let isDir = name.hasSuffix("/") || name.hasSuffix("\\")
                if isDir && (name == "./" || name == ".\\") { continue }
                let trimmed = isDir ? String(name.dropLast()) : name
                let key = try normalizedPathKey(trimmed, allowSourceForm: true)
                if key == "OPEN WB" && !isDir {
                    throw WBError.invalidData(L10n.tr("原 ZIP 中已有名为 Open WB 的文件，无法创建结果目录。"))
                }
                taken.insert(key)
                if key.hasPrefix("OPEN WB/") {
                    let parts = key.split(separator: "/", maxSplits: 2)
                    if parts.count >= 2 {
                        taken.insert("\(parts[0])/\(parts[1])")
                    }
                }
            }

            func matchesStats(at p: Int) -> Bool {
                bytes.readUInt32LE(at: p) == sum &&
                Int(bytes.readUInt32LE(at: p + 4)) == packed &&
                Int(bytes.readUInt32LE(at: p + 8)) == size
            }
            if (flags & 0x0008) != 0 {
                guard end + 12 <= offset else { throw WBError.invalidData(L10n.tr("ZIP 数据描述符缺失。")) }
                if matchesStats(at: end) {
                    end += 12
                } else if end + 16 <= offset && bytes.readUInt32LE(at: end) == 0x0807_4B50 && matchesStats(at: end + 4) {
                    end += 16
                } else {
                    throw WBError.invalidData(L10n.tr("ZIP 数据描述符校验失败。"))
                }
            } else if !matchesStats(at: local + 14) {
                throw WBError.invalidData(L10n.tr("ZIP 头部统计值不一致。"))
            }

            extents.append(SourceExtent(
                local: local,
                end: end,
                dataAt: dataAt,
                centralRelativeOffset: c - offset,
                names: names,
                method: method,
                flags: flags,
                replacement: nil
            ))
        }
        guard pos == eocd else { throw WBError.invalidData(L10n.tr("ZIP 目录结束位置异常。")) }
        extents.sort { $0.local < $1.local }
        var last = 0
        for ext in extents {
            guard ext.local == last else { throw WBError.invalidData(L10n.tr("ZIP 记录存在空洞或重叠。")) }
            last = ext.end
        }
        guard last == offset else { throw WBError.invalidData(L10n.tr("ZIP 记录长度与目录偏移不符。")) }

        return SourceIndex(
            locals: bytes.subdata(in: 0..<offset),
            directory: bytes.subdata(in: offset..<eocd),
            comment: bytes.subdata(in: (eocd + 22)..<bytes.count),
            count: count,
            imageCount: imageCount,
            imageBytes: imageBytes,
            extents: extents
        )
    }

    private static func isSensorProtectedKey(_ upperPath: String) -> Bool {
        let separators = CharacterSet(charactersIn: "/_. -")
        let tokens = upperPath.components(separatedBy: separators)
        let forbidden: Set<String> = ["RAW", "SENSOR", "DARK", "NOFILTER", "ACQUISITION"]
        return tokens.contains { forbidden.contains($0) }
    }

    private static func isAllowedFCZPresentationLeaf(_ upperLeaf: String) -> Bool {
        if upperLeaf == "ANALYSIS.XML" || upperLeaf == "INFO.XML" { return true }
        guard upperLeaf.hasSuffix(".PNG") else { return false }
        if upperLeaf.hasPrefix("PREVIEW") || upperLeaf.hasPrefix("DISPLAY") { return true }
        if upperLeaf.hasSuffix("_PREVIEW.PNG") || upperLeaf.hasSuffix("-PREVIEW.PNG") ||
            upperLeaf.hasSuffix(" PREVIEW.PNG") || upperLeaf.hasSuffix(".PREVIEW.PNG") ||
            upperLeaf.hasSuffix("_DISPLAY.PNG") || upperLeaf.hasSuffix("-DISPLAY.PNG") ||
            upperLeaf.hasSuffix(" DISPLAY.PNG") || upperLeaf.hasSuffix(".DISPLAY.PNG") {
            return true
        }
        // FCE_..._YYYY-MM-DD_HH-MM-SS.PNG
        if upperLeaf.hasPrefix("FCE_") {
            let pattern = #"^FCE_(?:.*_)?\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}\.PNG$"#
            if upperLeaf.range(of: pattern, options: .regularExpression) != nil { return true }
        }
        return false
    }

    private static func uniqueResultPath(_ name: String, taken: inout Set<String>) throws -> Data {
        _ = try normalizedPathKey(name)
        let leaf = (name as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
        let ext = (leaf as NSString).pathExtension
        let base = ext.isEmpty ? leaf : String(leaf.dropLast(ext.count + 1))
        let dotExt = ext.isEmpty ? "" : ".\(ext)"
        guard leaf.utf8.count <= 255 else {
            throw WBError.invalidData(L10n.tr("结果文件名过长，请缩短后再导出。"))
        }
        for i in 1...(maxEntries + 1) {
            let candidate = i == 1 ? leaf : "\(base) (\(i))\(dotExt)"
            let full = "Open WB/\(candidate)"
            let key = try normalizedPathKey(full)
            if taken.contains(key) { continue }
            guard candidate.utf8.count <= 255 else {
                throw WBError.invalidData(L10n.tr("结果文件名过长，请缩短后再导出。"))
            }
            taken.insert(key)
            return Data(full.utf8)
        }
        throw WBError.limitExceeded(L10n.tr("结果条目数量超限。"))
    }

    /// Creates a new ZIP containing all original records byte-for-byte (with optional
    /// verified FCZ presentation replacements) plus new result files under `Open WB/`.
    static func bundleResults(
        sourceZip: Data,
        additions: [ZipAddition],
        fczPresentation: [String: Data]? = nil,
        importedSource: WBZipSource? = nil
    ) throws -> Data {
        guard !additions.isEmpty else { throw WBError.invalidData(L10n.tr("没有可打包的结果。")) }
        var taken = Set<String>()
        var source = try indexSource(sourceZip, taken: &taken)

        var newLocalSize = source.locals.count
        var hasReplacements = false
        if let requested = fczPresentation, !requested.isEmpty {
            guard requested.count <= 128 else { throw WBError.limitExceeded(L10n.tr("替换记录过多。")) }
            var targets: [String: (path: String, data: Data, found: Bool)] = [:]
            var totalReplace = 0
            for (path, data) in requested {
                let key = try normalizedPathKey(path)
                let leaf = key.split(separator: "/").last.map(String.init) ?? key
                let isXML = leaf == "ANALYSIS.XML" || leaf == "INFO.XML"
                guard !data.isEmpty, targets[key] == nil,
                      isXML || (isAllowedFCZPresentationLeaf(leaf) && !isSensorProtectedKey(key))
                else {
                    throw WBError.invalidData(L10n.tr("FCZ 仅允许更新已确认的分析记录、显示图和预览图。"))
                }
                totalReplace += data.count
                guard data.count <= maxEntryExpandedBytes, totalReplace <= maxTotalExpandedBytes else {
                    throw WBError.limitExceeded(L10n.tr("FCZ 更新数据过大。"))
                }
                targets[key] = (path, data, false)
            }
            for i in source.extents.indices {
                let ext = source.extents[i]
                for name in ext.names {
                    let isDir = name.hasSuffix("/") || name.hasSuffix("\\")
                    if isDir && (name == "./" || name == ".\\") { continue }
                    let key = try normalizedPathKey(isDir ? String(name.dropLast()) : name, allowSourceForm: true)
                    guard var target = targets[key] else { continue }
                    guard !isDir, sourcePath(name) == target.path,
                          ext.names.count == 1,
                          !target.found,
                          ext.method == 0 || ext.method == 8,
                          (ext.flags & ~0x080E) == 0
                    else {
                        throw WBError.invalidData(L10n.tr("FCZ 目标记录不可安全更新。"))
                    }
                    target.found = true
                    targets[key] = target
                    source.extents[i].replacement = target.data
                    newLocalSize += target.data.count - (ext.end - ext.dataAt)
                    hasReplacements = true
                }
            }
            guard targets.values.allSatisfy(\.found) else {
                throw WBError.invalidData(L10n.tr("FCZ 缺少待更新的分析记录或预览图。"))
            }
        }

        let totalCount = source.count + additions.count
        guard additions.count <= maxAdditions, totalCount <= maxEntries else {
            throw WBError.limitExceeded(L10n.tr("压缩包条目过多，请分批导出。"))
        }

        var middle = newLocalSize
        var dirSize = source.directory.count
        var addTotal = fczPresentation == nil ? source.imageBytes : 0
        var addedPayloadTotal = 0
        var prepared: [(name: Data, bytes: Data)] = []
        prepared.reserveCapacity(additions.count)
        for item in additions {
            let nameBytes = try uniqueResultPath(item.name, taken: &taken)
            addTotal += item.bytes.count
            addedPayloadTotal += item.bytes.count
            guard item.bytes.count <= maxEntryExpandedBytes, addTotal <= maxTotalExpandedBytes else {
                throw WBError.limitExceeded(L10n.tr("导出内容过大，请分批导出。"))
            }
            middle += 30 + nameBytes.count + item.bytes.count
            dirSize += 46 + nameBytes.count
            prepared.append((nameBytes, item.bytes))
        }

        let eocdPos = middle + dirSize
        let finalLength = eocdPos + 22 + source.comment.count
        guard finalLength <= maxArchiveBytes else {
            throw WBError.limitExceeded(L10n.tr("打包后的压缩包超过 384 MiB，请分批导出。"))
        }

        // FCZ uses a separate entry filter and verifies the reconstructed archive on readback.
        if fczPresentation == nil {
            if let message = bundleLimitMessage(sourceFiles: source.imageCount, results: additions.count) {
                throw WBError.limitExceeded(message)
            }
            // File counts alone cannot account for multi-page TIFF or multi-channel instruments.
            // Reuse the original import's totals even if some workspace frames have been closed.
            let archive: WBZipSource?
            if let importedSource, !importedSource.needsFullRecount, importedSource.bytes == sourceZip {
                archive = importedSource
            } else if source.imageCount > 0 {
                archive = try WBFileLoader.load(bytes: sourceZip, fileName: "source.zip").frames.first?.archive
            } else {
                archive = nil
            }
            if let message = archive?.bundleLimitMessage(results: additions.count) { throw WBError.limitExceeded(message) }
            let baseBytes = archive?.decodedBytes ?? sourceZip.count
            let zipGrowthOverhead = max(0, (finalLength - sourceZip.count) - addedPayloadTotal)
            var budget = WBFileLoader.maxSharedDecodedBytes - baseBytes - zipGrowthOverhead
            let resultLimit = WBError.limitExceeded(L10n.tr("压缩包重新打开时无法载入全部结果图，请单独导出。"))
            guard budget >= 0 else { throw resultLimit }
            for item in additions {
                let result: WBImportResult
                do {
                    result = try WBFileLoader.load(bytes: item.bytes, fileName: item.name, allowArchive: false,
                                                   remainingDecodedBytes: budget)
                } catch WBError.limitExceeded {
                    throw resultLimit
                }
                budget -= WBFileLoader.workspaceBytes(result.frames) + item.bytes.count
                guard result.frames.count == 1, budget >= 0 else { throw resultLimit }
            }
        }

        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date())
        let dosTime = UInt16(((comps.hour ?? 0) << 11) | ((comps.minute ?? 0) << 5) | ((comps.second ?? 0) >> 1))
        let dosYear = min(max(0, (comps.year ?? 2026) - 1980), 127)
        let dosDate = UInt16((dosYear << 9) | ((comps.month ?? 1) << 5) | (comps.day ?? 1))

        var out = Data(count: finalLength)
        out.replaceSubrange(middle..<(middle + source.directory.count), with: source.directory)

        if hasReplacements {
            var at = 0
            for ext in source.extents {
                let central = middle + ext.centralRelativeOffset
                out.writeUInt32LE(UInt32(at), at: central + 42)
                if let replacement = ext.replacement {
                    let headerLen = ext.dataAt - ext.local
                    out.replaceSubrange(at..<(at + headerLen), with: source.locals.subdata(in: ext.local..<ext.dataAt))
                    let crc = ZlibCodec.crc32(replacement)
                    let newFlags = ext.flags & 0x0800
                    for flagPos in [at + 6, central + 8] {
                        out.writeUInt16LE(newFlags, at: flagPos)
                        out.writeUInt16LE(0, at: flagPos + 2)
                        out.writeUInt16LE(dosTime, at: flagPos + 4)
                        out.writeUInt16LE(dosDate, at: flagPos + 6)
                        out.writeUInt32LE(crc, at: flagPos + 8)
                        out.writeUInt32LE(UInt32(replacement.count), at: flagPos + 12)
                        out.writeUInt32LE(UInt32(replacement.count), at: flagPos + 16)
                    }
                    at += headerLen
                    out.replaceSubrange(at..<(at + replacement.count), with: replacement)
                    at += replacement.count
                } else {
                    let len = ext.end - ext.local
                    out.replaceSubrange(at..<(at + len), with: source.locals.subdata(in: ext.local..<ext.end))
                    at += len
                }
            }
            guard at == newLocalSize else { throw WBError.invalidData(L10n.tr("ZIP 重建偏移校验失败。")) }
        } else {
            out.replaceSubrange(0..<source.locals.count, with: source.locals)
        }

        var local = newLocalSize
        var central = middle + source.directory.count
        for (nameBytes, payload) in prepared {
            let crc = ZlibCodec.crc32(payload)
            out.writeUInt32LE(0x0403_4B50, at: local)
            out.writeUInt16LE(20, at: local + 4)
            out.writeUInt16LE(0x0800, at: local + 6)
            out.writeUInt16LE(0, at: local + 8)
            out.writeUInt16LE(dosTime, at: local + 10)
            out.writeUInt16LE(dosDate, at: local + 12)
            out.writeUInt32LE(crc, at: local + 14)
            out.writeUInt32LE(UInt32(payload.count), at: local + 18)
            out.writeUInt32LE(UInt32(payload.count), at: local + 22)
            out.writeUInt16LE(UInt16(nameBytes.count), at: local + 26)
            out.writeUInt16LE(0, at: local + 28)
            out.replaceSubrange((local + 30)..<(local + 30 + nameBytes.count), with: nameBytes)
            out.replaceSubrange((local + 30 + nameBytes.count)..<(local + 30 + nameBytes.count + payload.count), with: payload)

            out.writeUInt32LE(0x0201_4B50, at: central)
            out.writeUInt16LE(20, at: central + 4)
            out.replaceSubrange((central + 6)..<(central + 32), with: out.subdata(in: (local + 4)..<(local + 30)))
            out.writeUInt32LE(UInt32(local), at: central + 42)
            out.replaceSubrange((central + 46)..<(central + 46 + nameBytes.count), with: nameBytes)

            local += 30 + nameBytes.count + payload.count
            central += 46 + nameBytes.count
        }

        out.writeUInt32LE(0x0605_4B50, at: eocdPos)
        out.writeUInt16LE(UInt16(totalCount), at: eocdPos + 8)
        out.writeUInt16LE(UInt16(totalCount), at: eocdPos + 10)
        out.writeUInt32LE(UInt32(dirSize), at: eocdPos + 12)
        out.writeUInt32LE(UInt32(middle), at: eocdPos + 16)
        out.writeUInt16LE(UInt16(source.comment.count), at: eocdPos + 20)
        if !source.comment.isEmpty {
            out.replaceSubrange((eocdPos + 22)..<finalLength, with: source.comment)
        }
        return out
    }
}
