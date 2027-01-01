import Foundation

/// Parse only the embedded document. Never follow DTD or external entity references.
struct InstrumentXML {
    let document: XMLDocument

    init(_ xml: String) throws {
        guard xml.range(of: #"<!DOCTYPE|<!ENTITY"#, options: [.regularExpression, .caseInsensitive]) == nil,
              !xml.contains("\0"),
              let parsed = try? XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever, .nodePreserveWhitespace]),
              parsed.rootElement() != nil, parsed.dtd == nil else {
            throw WBError.invalidData(L10n.tr("仪器文件中的 XML 无效或包含外部引用。"))
        }
        document = parsed
    }

    func elements(_ name: String) throws -> [XMLElement] {
        // Only fixed tag names supplied by the decoders are used in this query.
        let path = "//*[translate(local-name(), 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', 'abcdefghijklmnopqrstuvwxyz')='\(name)']"
        return try document.nodes(forXPath: path).compactMap { $0 as? XMLElement }
    }
}

/// Bio-Rad Image Lab (SCN / MSCN), Quantity One (1SC), CLX readers and derived SCN writer.
enum ExposureCodec {
    static let maxFileBytes = 384 * 1024 * 1024
    static let maxTotalPixels = 80 * 1024 * 1024
    static let maxPlanes = 128
    static let derivedBadge = "Open WB DERIVED"
    static let legacyDerivedBadge = "Magic WB DERIVED"

    private struct RawPlane {
        let width: Int
        let height: Int
        let raw: Data
        let bits: Int
        let bottomUp: Bool
        let label: String
        let displayInverted: Bool?
    }

    private struct ProvenanceCheck {
        let width: Int
        let height: Int
        let bits: Int
        let sha256: String
    }

    private struct ParseMetadata {
        var derived = false
        var ambiguous = false
        var displayBaked = false
        var provenanceCheck: ProvenanceCheck? = nil
    }

    private static let trailerPrefix = Data("\nOpen WB DERIVED\n".utf8)
    private static let trailerSuffix = Data("\nOpen WB DERIVED END\n".utf8)
    private static let legacyTrailerPrefix = Data("\nMagic WB DERIVED\n".utf8)
    private static let legacyTrailerSuffix = Data("\nMagic WB DERIVED END\n".utf8)

    static func isInstrumentExtension(_ ext: String) -> Bool {
        ["scn", "mscn", "1sc", "clx", "fcz"].contains(ext.lowercased())
    }

    static func read(bytes: Data, fileName: String) throws -> [DecodedRasterPage] {
        guard !bytes.isEmpty else { throw WBError.invalidData(L10n.tr("文件为空或无法读取。")) }
        guard bytes.count <= maxFileBytes else {
            throw WBError.limitExceeded(L10n.tr("文件超过 384 MiB，请分批导入。"))
        }
        let ext = (fileName as NSString).pathExtension.lowercased()
        var metadata = ParseMetadata()
        let planes: [RawPlane]
        switch ext {
        case "scn", "mscn":
            planes = try readScans(bytes, metadata: &metadata)
        case "1sc":
            let stripped = try splitTrailer(bytes, metadata: &metadata)
            planes = try readLegacy1SC(stripped, metadata: &metadata)
        case "clx":
            let stripped = try splitTrailer(bytes, metadata: &metadata)
            planes = try readCLX(stripped)
        default:
            throw WBError.unsupported(L10n.tr("不支持此仪器文件格式。"))
        }

        try validatePlanes(planes)
        let pages = decodePlanes(planes, metadata: metadata)
        if let expected = metadata.provenanceCheck {
            guard pages.count == 1,
                  pages[0].width == expected.width,
                  pages[0].height == expected.height,
                  pages[0].bits == expected.bits,
                  ZlibCodec.sha256Hex(pages[0].pixels).caseInsensitiveCompare(expected.sha256) == .orderedSame
            else {
                throw WBError.invalidData(L10n.tr("SCN 派生记录与图像像素校验不一致。"))
            }
        }
        return pages
    }

    private static func validatePlanes(_ planes: [RawPlane]) throws {
        guard !planes.isEmpty else { throw WBError.invalidData(L10n.tr("文件中没有可读取的灰度图像。")) }
        guard planes.count <= maxPlanes else { throw WBError.limitExceeded(L10n.tr("图像通道数超过 128，请分批导入。")) }
        var totalPixels = 0
        for p in planes {
            guard p.width > 0, p.height > 0, p.width <= 65_536, p.height <= 65_536,
                  p.bits == 8 || p.bits == 16
            else {
                throw WBError.invalidData(L10n.tr("图像尺寸、位深无效，或不是 8/16 位灰度图。"))
            }
            let (pxCount, pxOver) = p.width.multipliedReportingOverflow(by: p.height)
            let (expectedBytes, byteOver) = pxCount.multipliedReportingOverflow(by: p.bits / 8)
            guard !pxOver, !byteOver, p.raw.count == expectedBytes else {
                throw WBError.invalidData(L10n.tr("图像尺寸、位深与数据长度不符。"))
            }
            let (nextTotal, totOver) = totalPixels.addingReportingOverflow(pxCount)
            guard !totOver, nextTotal <= maxTotalPixels else {
                throw WBError.limitExceeded(L10n.tr("图像总像素数过大，请分批导入。"))
            }
            totalPixels = nextTotal
        }
    }

    private static func decodePlanes(_ planes: [RawPlane], metadata: ParseMetadata) -> [DecodedRasterPage] {
        planes.enumerated().map { idx, plane in
            let w = plane.width
            let h = plane.height
            var pixels = [UInt16](repeating: 0, count: w * h)
            plane.raw.withUnsafeBytes { buf in
                let raw = buf.bindMemory(to: UInt8.self)
                for row in 0..<h {
                    let srcRow = (plane.bottomUp ? (h - 1 - row) : row) * w
                    let dstRow = row * w
                    if plane.bits == 16 {
                        for x in 0..<w {
                            let off = (srcRow + x) * 2
                            pixels[dstRow + x] = UInt16(raw[off]) | (UInt16(raw[off + 1]) << 8)
                        }
                    } else {
                        for x in 0..<w {
                            pixels[dstRow + x] = UInt16(raw[srcRow + x]) * 257
                        }
                    }
                }
            }
            let label = plane.label.isEmpty ? (planes.count > 1 ? L10n.fmt("通道 %lld", idx + 1) : "") : plane.label
            return DecodedRasterPage(
                width: w,
                height: h,
                pixels: pixels,
                bits: plane.bits,
                label: label,
                windowRange: metadata.displayBaked && planes.count == 1 ? (0, 65_535) : nil,
                isDerived: metadata.derived,
                isNativeGray16: plane.bits == 16 && !metadata.ambiguous,
                displayInverted: plane.displayInverted
            )
        }
    }

    // MARK: - Bio-Rad SCN / MSCN Multipart Parser

    private static func readScans(_ bytes: Data, metadata: inout ParseMetadata) throws -> [RawPlane] {
        var planes: [RawPlane] = []
        var pos = 0
        var partCount = 0
        var expectedChannels = 0
        let totalLen = bytes.count

        func malformed() -> Error {
            WBError.invalidData(L10n.tr("SCN 的分段信息不完整，文件可能已损坏。"))
        }

        func readLine() throws -> String {
            let start = pos
            while pos < totalLen && bytes[pos] != 10 {
                pos += 1
                if pos - start > 8192 { throw malformed() }
            }
            let rawLine = bytes.subdata(in: start..<pos)
            if pos < totalLen { pos += 1 }
            var text = String(decoding: rawLine, as: UTF8.self)
            while text.last == "\r" || text.last == " " || text.last == "\t" {
                text.removeLast()
            }
            return text
        }

        func readHeaders() throws -> [String: String] {
            partCount += 1
            guard partCount <= 1024 else { throw malformed() }
            var fields: [String: String] = [:]
            var lastKey: String?
            for _ in 0..<128 where pos < totalLen {
                let text = try readLine()
                if text.isEmpty { return fields }
                if (text.first == " " || text.first == "\t"), let k = lastKey {
                    fields[k, default: ""] += " " + text.trimmingCharacters(in: .whitespaces)
                    continue
                }
                guard let colon = text.firstIndex(of: ":"), colon != text.startIndex else {
                    throw malformed()
                }
                let key = text[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if fields[key] != nil { metadata.ambiguous = true }
                fields[key] = val
                lastKey = key
            }
            throw malformed()
        }

        func readBody(contentLength: String?, marker: String) throws -> Data {
            let start = pos
            if let contentLength {
                guard !contentLength.isEmpty, contentLength.count <= 10,
                      contentLength.allSatisfy(\.isASCII),
                      let n = Int(contentLength), n >= 0, pos + n <= totalLen
                else {
                    throw malformed()
                }
                pos += n
                return bytes.subdata(in: start..<pos)
            }
            // Fallback boundary scan when Content-Length is omitted
            let markerBytes = Array(marker.utf8)
            let mLen = markerBytes.count
            var scan = pos
            while scan < totalLen {
                if bytes[scan] == 10 {
                    if scan + 1 + mLen <= totalLen {
                        var matched = true
                        for k in 0..<mLen where bytes[scan + 1 + k] != markerBytes[k] {
                            matched = false
                            break
                        }
                        if matched {
                            let after = scan + 1 + mLen
                            if after == totalLen || bytes[after] == 10 || bytes[after] == 13 || bytes[after] == 45 {
                                let bodyEnd = (scan > start && bytes[scan - 1] == 13) ? (scan - 1) : scan
                                pos = scan + 1
                                return bytes.subdata(in: start..<bodyEnd)
                            }
                        }
                    }
                }
                scan += 1
            }
            throw malformed()
        }

        func extractBoundary(from contentType: String) -> String? {
            let pattern = #"\bboundary\s*=\s*(?:"([^"]+)"|([^;\s]+))"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
            let ns = contentType as NSString
            guard let match = regex.firstMatch(in: contentType, range: NSRange(location: 0, length: ns.length)) else {
                return nil
            }
            if match.range(at: 1).location != NSNotFound {
                return ns.substring(with: match.range(at: 1))
            }
            if match.range(at: 2).location != NSNotFound {
                return ns.substring(with: match.range(at: 2))
            }
            return nil
        }

        func parseMultipart(contentType: String, parentMarker: String, depth: Int) throws {
            guard depth <= 6, let boundary = extractBoundary(from: contentType) else { throw malformed() }
            let marker = "--" + boundary
            guard marker.utf8.count <= 204, marker != parentMarker else { throw malformed() }

            var images: [Data] = []
            var infos: [(width: Int, height: Int, label: String, displayInverted: Bool?)] = []

            while true {
                var delim = ""
                var lineStart = pos
                while pos < totalLen && delim.isEmpty {
                    lineStart = pos
                    delim = try readLine()
                }
                if delim == marker + "--" { break }
                if delim != marker {
                    // Some Image Lab files omit the closing "--" and roll directly into parent boundary.
                    if !parentMarker.isEmpty && (delim == parentMarker || delim == parentMarker + "--") {
                        pos = lineStart
                        break
                    }
                    throw malformed()
                }
                if pos == totalLen { break }
                if pos + 1 < totalLen && bytes[pos] == 45 && bytes[pos + 1] == 45 {
                    let checkpoint = pos
                    let next = try readLine()
                    pos = checkpoint
                    if !parentMarker.isEmpty && (next == parentMarker || next == parentMarker + "--") {
                        break
                    }
                    throw malformed()
                }

                let fields = try readHeaders()
                let desc = (fields["content-description"] ?? "").lowercased()
                let mime = fields["content-type"] ?? ""

                if mime.lowercased().hasPrefix("multipart/") {
                    let beforeCount = planes.count
                    try parseMultipart(contentType: mime, parentMarker: marker, depth: depth + 1)
                    if desc.hasPrefix("scanimagetag") && planes.count == beforeCount {
                        throw malformed()
                    }
                    continue
                }

                let raw = try readBody(contentLength: fields["content-length"], marker: marker)
                if desc == "imagedata" || (desc.isEmpty && mime.lowercased().hasPrefix("application/octet-stream")) {
                    if let cte = fields["content-transfer-encoding"],
                       !(cte.caseInsensitiveCompare("binary") == .orderedSame ||
                         cte.caseInsensitiveCompare("8bit") == .orderedSame) {
                        throw WBError.unsupported(L10n.tr("暂不支持这种 SCN 图像编码。"))
                    }
                    images.append(raw)
                } else {
                    let isKnownXMLPart = desc == "imageheader" || desc == "itemheadertag" || desc == "itemprotocolsettingstag" ||
                        (desc.isEmpty && mime.lowercased().contains("xml"))
                    if raw.count > 4 * 1024 * 1024 {
                        if desc == "itemprotocolsettingstag" {
                            metadata.ambiguous = true
                            continue
                        }
                        if isKnownXMLPart { throw malformed() }
                        continue
                    }
                    let xml = String(decoding: raw, as: UTF8.self)
                    let hasProvenanceTag = xml.range(
                        of: #"<(?:OpenWB|MagicWB)Provenance\b"#,
                        options: [.regularExpression, .caseInsensitive]
                    ) != nil
                    if xml.contains(derivedBadge) || xml.contains(legacyDerivedBadge) || hasProvenanceTag {
                        metadata.derived = true
                    }
                    if hasProvenanceTag {
                        // Validate OpenWB/MagicWB provenance regardless of Content-Description so renaming ItemHeaderTag cannot bypass checks.
                        let doc = try InstrumentXML(xml)
                        let provenance = try doc.elements("openwbprovenance") + doc.elements("magicwbprovenance")
                        guard provenance.count == 1,
                              metadata.provenanceCheck == nil,
                              let history = provenance.first?.stringValue,
                              let record = try? JSONSerialization.jsonObject(with: Data(history.utf8)) as? [String: Any],
                              record["status"] as? String == "DERIVED",
                              let channels = record["channels"] as? [[String: Any]], channels.count == 1,
                              let w = channels[0]["width"] as? Int,
                              let h = channels[0]["height"] as? Int,
                              let bits = channels[0]["bits"] as? Int,
                              let sha = channels[0]["outputGraySHA256"] as? String,
                              sha.count == 64
                        else {
                            throw WBError.invalidData(L10n.tr("SCN 派生记录不完整或已损坏。"))
                        }
                        metadata.provenanceCheck = ProvenanceCheck(width: w, height: h, bits: bits, sha256: sha)
                        if channels[0]["display"] is [String: Any] {
                            metadata.displayBaked = true
                        }
                    }
                    if desc == "itemheadertag" {
                        let item = try InstrumentXML(xml)
                        if let value = try item.elements("channel_count").first?.stringValue,
                           let n = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
                            expectedChannels = n
                        }
                    } else if desc == "imageheader" || (desc.isEmpty && mime.lowercased().contains("xml")) {
                        let info = try InstrumentXML(xml)
                        let sizes = try info.elements("size_pix")
                        if desc == "imageheader" || !sizes.isEmpty {
                            guard sizes.count == 1 else { throw malformed() }
                            infos.append(try parseScanInfo(info, size: sizes[0]))
                        }
                    }
                }
            }

            guard images.count == infos.count else {
                throw WBError.invalidData(L10n.tr("SCN 的图像与尺寸信息无法逐一对应。"))
            }
            for i in 0..<images.count {
                let raw = images[i]
                let info = infos[i]
                guard info.width > 0, info.height > 0, info.width <= 65_536, info.height <= 65_536 else {
                    throw WBError.invalidData(L10n.tr("SCN 像素尺寸超出有效范围。"))
                }
                let (pxCount, over) = info.width.multipliedReportingOverflow(by: info.height)
                guard !over else { throw WBError.limitExceeded(L10n.tr("SCN 像素尺寸溢出。")) }
                let bits = (raw.count == pxCount) ? 8 : 16
                planes.append(RawPlane(
                    width: info.width,
                    height: info.height,
                    raw: raw,
                    bits: bits,
                    bottomUp: false,
                    label: info.label,
                    displayInverted: info.displayInverted
                ))
            }
        }

        let topHeaders = try readHeaders()
        let initialText = String(decoding: bytes.subdata(in: 0..<pos), as: UTF8.self)
        let derivedHeader = ["x-open-wb-derived", "x-magic-wb-derived"].contains { key in
            guard let value = topHeaders[key]?.lowercased() else { return false }
            return !["0", "false", "no"].contains(value)
        }
        if derivedHeader || initialText.contains(derivedBadge) || initialText.contains(legacyDerivedBadge) {
            metadata.derived = true
        }
        guard let topMime = topHeaders["content-type"], topMime.lowercased().hasPrefix("multipart/") else {
            throw WBError.unsupported(L10n.tr("无法识别此 SCN 文件。请使用 Bio-Rad Image Lab 格式。"))
        }
        try parseMultipart(contentType: topMime, parentMarker: "", depth: 0)
        if expectedChannels > 0 && planes.count != expectedChannels {
            throw WBError.invalidData(L10n.fmt("SCN 图像通道不完整（期望 %lld，实际 %lld）。", expectedChannels, planes.count))
        }
        return planes
    }

    private static func parseScanInfo(_ xml: InstrumentXML, size: XMLElement) throws -> (width: Int, height: Int, label: String, displayInverted: Bool?) {
        func attribute(_ key: String, of node: XMLElement?) -> String? {
            node?.attributes?.first { $0.localName?.lowercased() == key }?.stringValue
        }
        guard let w = attribute("width", of: size).flatMap(Int.init),
              let h = attribute("height", of: size).flatMap(Int.init), w > 0, h > 0 else {
            throw WBError.invalidData(L10n.tr("SCN 缺少有效的像素尺寸。"))
        }
        if let endian = try xml.elements("endian").first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !endian.isEmpty, endian.lowercased() != "little" {
            throw WBError.unsupported(L10n.tr("仅支持小端字节序的 SCN 图像。"))
        }
        let rawLabel = attribute("value", of: try xml.elements("application").first) ?? ""
        let label = String(rawLabel.prefix(72)).trimmingCharacters(in: .whitespacesAndNewlines)
        let zeroIs = attribute("zero_is", of: try xml.elements("image").first)?.lowercased()
        let inverted = zeroIs == "white" ? true : (zeroIs == "black" ? false : nil)
        return (w, h, label, inverted)
    }

    // MARK: - Bio-Rad Quantity One 1SC Parser

    private static func readLegacy1SC(_ bytes: Data, metadata: inout ParseMetadata) throws -> [RawPlane] {
        func bad() -> Error { WBError.invalidData(L10n.tr("1SC 的图像索引或扫描信息不完整。")) }
        guard bytes.count >= 380,
              bytes[0] == 175, bytes[1] == 175,
              String(decoding: bytes.subdata(in: 32..<55), as: UTF8.self).hasPrefix("Intel Format")
        else {
            throw WBError.unsupported(L10n.tr("仅支持小端字节序的 Bio-Rad Quantity One 1SC 文件。"))
        }

        var blocks: [UInt16: (start: Int, end: Int)] = [:]
        var p = 160
        while p < 380 {
            let type = bytes.readUInt16LE(at: p)
            if type >= 128 && type <= 130 {
                let start = Int(bytes.readUInt32LE(at: p + 8))
                let len = Int(bytes.readUInt32LE(at: p + 12))
                let end = start + len
                guard start >= 380, end > start, end <= bytes.count, blocks[type] == nil else {
                    throw bad()
                }
                blocks[type] = (start, end)
            }
            p += 20
        }
        guard let b128 = blocks[128], let b129 = blocks[129], let b130 = blocks[130],
              b128.end <= b129.start, b129.end <= b130.start
        else {
            throw bad()
        }

        struct Field {
            let type: UInt16
            let id: UInt32
            let start: Int
            let end: Int
        }

        func readFields(in block: (start: Int, end: Int)) throws -> [Field] {
            var out: [Field] = []
            var cur = block.start + 8
            for _ in 0..<65_536 {
                guard cur + 8 <= block.end else { throw bad() }
                let type = bytes.readUInt16LE(at: cur)
                if type == 0 { return out }
                let rawLen = Int(bytes.readUInt16LE(at: cur + 2))
                let len = (rawLen == 1) ? 20 : rawLen
                guard len >= 8, cur + len <= block.end else { throw bad() }
                let id = bytes.readUInt32LE(at: cur + 4)
                out.append(Field(type: type, id: id, start: cur + 8, end: cur + len))
                cur += len
            }
            throw bad()
        }

        var names: [UInt32: String] = [:]
        var keys: [UInt32: Field] = [:]
        var items: [Int] = []
        for f in try readFields(in: b128) {
            if f.type == 16 && f.end - f.start <= 32 {
                let str = String(decoding: bytes.subdata(in: f.start..<f.end), as: UTF8.self)
                names[f.id] = str.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            } else if f.type == 100 {
                keys[f.id] = f
            } else if f.type == 101 {
                var q = f.start
                while q + 20 <= f.end {
                    items.append(q)
                    q += 20
                }
            }
        }

        guard let scanPtr = items.first(where: { names[bytes.readUInt32LE(at: $0 + 16)] == "SCN" }),
              let keyField = keys[bytes.readUInt32LE(at: scanPtr + 8)]
        else {
            throw bad()
        }
        let scanType = bytes.readUInt16LE(at: scanPtr)
        guard let payload = try readFields(in: b129).first(where: { $0.type == scanType }) else {
            throw bad()
        }

        let defaultSizes = [0, 1, 1, 2, 2, 4, 4]
        var values: [String: Int] = [:]
        var q = keyField.start
        while q + 36 <= keyField.end {
            let name = names[bytes.readUInt32LE(at: q + 12)] ?? ""
            let at = payload.start + Int(bytes.readUInt32LE(at: q + 8))
            let typeIdx = Int(bytes.readUInt16LE(at: q))
            let declaredSize = Int(bytes.readUInt32LE(at: q + 20))
            let size = declaredSize != 0 ? declaredSize : (typeIdx < defaultSizes.count ? defaultSizes[typeIdx] : 0)
            if ["nxpix", "nypix", "bytes_per_pix", "endian"].contains(name) {
                guard (size == 1 || size == 2 || size == 4),
                      at + size <= payload.end,
                      bytes.readUInt32LE(at: q + 4) == 1
                else {
                    throw bad()
                }
                let val: Int
                if size == 1 { val = Int(bytes[at]) }
                else if size == 2 { val = Int(bytes.readUInt16LE(at: at)) }
                else { val = Int(bytes.readUInt32LE(at: at)) }
                values[name] = val
            }
            q += 36
        }

        if (values["endian"] ?? 0) != 0 {
            throw WBError.unsupported(L10n.tr("暂不支持这种 1SC 像素字节序。"))
        }
        guard let w = values["nxpix"], let h = values["nypix"], let bpp = values["bytes_per_pix"] else {
            throw bad()
        }
        let raw = bytes.subdata(in: b130.start..<b130.end)
        // Check header text for derived badge
        let headerText = String(decoding: bytes.subdata(in: 0..<b130.start), as: UTF8.self)
        if headerText.contains(derivedBadge) || headerText.contains(legacyDerivedBadge) {
            metadata.derived = true
        }
        return [RawPlane(width: w, height: h, raw: raw, bits: bpp * 8, bottomUp: true, label: "", displayInverted: nil)]
    }

    // MARK: - Experimental CLX Chunk Scanner

    private static func readCLX(_ bytes: Data) throws -> [RawPlane] {
        var planes: [RawPlane] = []
        var p = 0
        while p + 36 <= bytes.count {
            let b = bytes[p + 20]
            if b != 16 && b != 8 { p += 1; continue }
            let bits = Int(bytes.readUInt32LE(at: p + 20))
            if bits != 16 && bits != 8 { p += 1; continue }
            let w = Int(bytes.readUInt32LE(at: p + 12))
            let h = Int(bytes.readUInt32LE(at: p + 16))
            let n = Int(bytes.readUInt32LE(at: p + 32))
            if w <= 0 || h <= 0 || w > 65_536 || h > 65_536 || n != w * h * (bits / 8) {
                p += 1
                continue
            }
            guard p + 36 + n <= bytes.count else {
                throw WBError.invalidData(L10n.tr("CLX 中的像素数据不完整。"))
            }
            guard planes.count < maxPlanes else {
                throw WBError.limitExceeded(L10n.tr("CLX 包含过多图像。"))
            }
            planes.append(RawPlane(
                width: w,
                height: h,
                raw: bytes.subdata(in: (p + 36)..<(p + 36 + n)),
                bits: bits,
                bottomUp: false,
                label: "",
                displayInverted: nil
            ))
            p += 36 + n
        }
        guard !planes.isEmpty else {
            throw WBError.invalidData(L10n.tr("未找到完整的 CLX 灰度图。可用仪器软件导出 16 位 TIFF 后打开。"))
        }
        return planes
    }

    private static func splitTrailer(_ bytes: Data, metadata: inout ParseMetadata) throws -> Data {
        let pairs: [(Data, Data)] = [
            (trailerPrefix, trailerSuffix),
            (legacyTrailerPrefix, legacyTrailerSuffix),
        ]
        for (prefix, suffix) in pairs {
            let footer = bytes.count - suffix.count - 8
            guard footer >= 0 else { continue }
            guard bytes.subdata(in: (footer + 8)..<bytes.count) == suffix else { continue }
            let n = Int(bytes.readUInt32LE(at: footer))
            let start = footer - n - prefix.count
            guard start >= 1, n <= 1024 * 1024,
                  bytes.subdata(in: start..<(start + prefix.count)) == prefix,
                  ZlibCodec.crc32(bytes.subdata(in: 0..<footer)) == bytes.readUInt32LE(at: footer + 4)
            else {
                throw WBError.invalidData(L10n.tr("派生记录不完整或校验失败，无法确认图像来源。"))
            }
            let jsonData = bytes.subdata(in: (footer - n)..<footer)
            guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let label = obj["processingLabel"] as? String,
                  label == derivedBadge || label == legacyDerivedBadge
            else {
                throw WBError.invalidData(L10n.tr("派生记录不完整或校验失败，无法确认图像来源。"))
            }
            metadata.derived = true
            return bytes.subdata(in: 0..<start)
        }
        return bytes
    }

    // MARK: - Derived Single-Channel 16-bit SCN Conversion Writer

    static func createDerivedSCN(
        width w: Int,
        height h: Int,
        pixels: [UInt16],
        sourceName: String,
        sourceHash: String?,
        sourceDerived: Bool,
        inverted: Bool,
        displayParameters: (black: Int, white: Int, midtone: Int, inverted: Bool)?,
        rotationDegrees: Double = 0.0
    ) throws -> Data {
        guard w > 0, h > 0, w <= 65_536, h <= 65_536, w * h <= maxTotalPixels, pixels.count == w * h else {
            throw WBError.invalidData(L10n.tr("SCN 导出需要尺寸一致的单帧 16 位灰度图。"))
        }

        let now = Date()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = iso.string(from: now)
        let saved = stamp
            .replacingOccurrences(of: "Z", with: "")
            .replacingOccurrences(of: "-", with: ".")
            .replacingOccurrences(of: "T", with: ".")
            .replacingOccurrences(of: ":", with: ".")
        let docID = UUID().uuidString.lowercased()
        let token = docID.replacingOccurrences(of: "-", with: "")
        let outer = "OpenWB-document-" + token
        let inner = "OpenWB-image-" + token
        let leaf = (sourceName as NSString).lastPathComponent

        var channelDict: [String: Any] = [
            "index": 0,
            "label": leaf,
            "width": w,
            "height": h,
            "bits": 16,
            "outputGraySHA256": ZlibCodec.sha256Hex(pixels),
            "inverted": inverted,
        ]
        if let dp = displayParameters {
            channelDict["display"] = [
                "black": dp.black,
                "white": dp.white,
                "background": dp.midtone,
                "inverted": dp.inverted,
            ] as [String: Any]
        }
        let rotDeg = WBDisplayEngine.normalizeRotation(rotationDegrees)
        if rotDeg != 0.0 {
            let canon = rotDeg == -180.0 ? 180.0 : rotDeg
            channelDict["rotation"] = [
                "degrees": NSDecimalNumber(string: String(format: "%.1f", canon), locale: Locale(identifier: "en_US_POSIX")),
                "resampling": WBDisplayEngine.exactQuarterTurns(for: rotDeg) != nil ? "lossless" : "bilinear16",
            ] as [String: Any]
        }

        let appVer = WBAppVersion.current
        var provenance: [String: Any] = [
            "software": "Open WB \(appVer)",
            "status": "DERIVED",
            "processingLabel": derivedBadge,
            "createdAt": stamp,
            "sourceName": leaf,
            "sourceDerived": sourceDerived,
            "mode": "conversion",
            "channels": [channelDict],
        ]
        if let sourceHash { provenance["sourceHash"] = sourceHash }

        let jsonData = try JSONSerialization.data(withJSONObject: provenance, options: [.sortedKeys])
        let history = String(decoding: jsonData, as: UTF8.self)
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
            .replacingOccurrences(of: "&", with: "\\u0026")
        guard history.utf8.count <= 1024 * 1024 else { throw WBError.limitExceeded(L10n.tr("SCN 转换记录过大。")) }

        let escapedSource = xmlEscape(leaf)
        let author = "<FileAuthoringInfo><applicationName>Open WB</applicationName><version>\(xmlEscape(appVer))</version></FileAuthoringInfo>"
        let origin = "<document_id>\(docID)</document_id>\n<processing_date>\(stamp)</processing_date>\n<description>\(derivedBadge) conversion</description>\n"

        let itemXML = Data("""
        <root version="2">
        \(author)
        <name>\(derivedBadge)</name>
        \(origin)<source_name>\(escapedSource)</source_name>
        <document_control_sign>0</document_control_sign>
        <document_controlled>0</document_controlled>
        <channel_count>1</channel_count>
        <rgb_composite>false</rgb_composite>
        <scan_0>
          <transform low_frac="0" high_frac="1" invert="false" gamma="1" highlight_saturate="false"/>
          <colormap>Gray</colormap>
        </scan_0>
        <OpenWBProvenance format="application/json">\(history)</OpenWBProvenance>
        </root>

        """.utf8)

        let imageXML = Data("""
        <root>
        <name>\(derivedBadge)</name>
        \(origin)<creation_date>\(Int(now.timeIntervalSince1970))</creation_date>
        <endian>little</endian>
        <size_pix width="\(w)" height="\(h)"/>
        <org_size_pix width="\(w)" height="\(h)"/>
        <scanner max_value="65535"/>
        <image zero_is="\(inverted ? "white" : "black")"/>
        <scan_attributes>
          <application name="Application" value="\(derivedBadge)" type="0"/>
        </scan_attributes>
        </root>

        """.utf8)

        let protocolXML = Data("""
        <root version="2">
        \(author)
        \(origin)<protocol_settings/>
        </root>

        """.utf8)

        func header(_ type: String, _ desc: String, _ rank: String, _ length: Int?, extra: String = "") -> String {
            var s = "Content-Type: \(type)\r\n"
            if let length { s += "Content-Length: \(length)\r\n" }
            s += "Content-Description: \(desc)\r\nX-EntityRank: \(rank)\r\nX-LastSaveDate: \(saved)\r\n\(extra)\r\n"
            return s
        }

        func part(_ boundary: String, _ type: String, _ desc: String, _ rank: String, _ length: Int? = nil) -> Data {
            Data(("--\(boundary)\r\n" + header(type, desc, rank, length)).utf8)
        }

        let xmlType = #"text/xml; charset="utf8""#
        let outerMime = #"multipart/mixed; boundary="\#(outer)""#
        let innerMime = #"multipart/mixed; boundary="\#(inner)""#
        let pixelByteCount = pixels.count * 2

        var out = Data()
        out.reserveCapacity(pixelByteCount + itemXML.count + imageXML.count + protocolXML.count + 2048)
        out.append(Data(("MIME-Version: 1.0 (Open WB DERIVED; NOT Generated by Image Lab)\r\n" +
            header(outerMime, "Image Lab Image File", "middle", nil,
                   extra: "X-Open-WB-Derived: true\r\nX-Author: Open WB\r\nX-Document-ID: \(docID)\r\n")).utf8))
        out.append(part(outer, xmlType, "ItemHeaderTag", "first", itemXML.count))
        out.append(itemXML)
        out.append(part(outer, innerMime, "ScanImageTag0", "first"))
        out.append(part(inner, "application/octet-stream", "ImageData", "first", pixelByteCount))

        var lePixels = pixels
        #if _endian(big)
        for i in lePixels.indices { lePixels[i] = lePixels[i].littleEndian }
        #endif
        lePixels.withUnsafeBytes { out.append(contentsOf: $0) }

        out.append(part(inner, xmlType, "ImageHeader", "last", imageXML.count))
        out.append(imageXML)
        out.append(Data("--\(inner)--\r\n".utf8))
        out.append(part(outer, xmlType, "ItemProtocolSettingsTag", "middle", protocolXML.count))
        out.append(protocolXML)
        out.append(Data("--\(outer)--\r\n".utf8))

        // Readback verification before returning
        let verified = try read(bytes: out, fileName: "derived.scn")
        guard verified.count == 1,
              verified[0].isDerived,
              (verified[0].windowRange != nil) == (displayParameters != nil),
              verified[0].width == w,
              verified[0].height == h,
              verified[0].pixels == pixels
        else {
            throw WBError.verificationFailed(L10n.tr("SCN 转换结果自检失败，未写入文件。"))
        }
        return out
    }

    // MARK: - Regex / XML Helpers

    private static func xmlEscape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            default:
                if let scalar = ch.unicodeScalars.first, scalar.value < 0x20 {
                    out += " "
                } else {
                    out.append(ch)
                }
            }
        }
        return out
    }

    static func firstRegexCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1, m.range(at: 1).location != NSNotFound
        else { return nil }
        return ns.substring(with: m.range(at: 1))
    }
}
