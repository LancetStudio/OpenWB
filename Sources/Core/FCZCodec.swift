import Foundation

/// FluorChem E (FCZ) archive reader and display-only derived copy writer.
/// Always keeps original sensor PNGs and run.xml untouched byte-for-byte.
enum FCZCodec {
    private static func normalized(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "\\", with: "/")
        while out.hasPrefix("./") { out.removeFirst(2) }
        return out.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func isPreviewPNG(_ name: String) -> Bool {
        name.lowercased().range(of: #"^preview[_-]?\d*\.png$"#, options: .regularExpression) != nil
    }

    private static func isPreview(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasPrefix("thumb") || isPreviewPNG(lower)
    }

    private static func decodeXML(_ entry: ZipEntry?) throws -> InstrumentXML? {
        guard let entry else { return nil }
        guard entry.bytes.count < 4 * 1024 * 1024, let xml = String(data: entry.bytes, encoding: .utf8) else {
            throw WBError.invalidData(L10n.tr("FCZ 索引 XML 大小或编码异常。"))
        }
        return try InstrumentXML(xml)
    }

    private static func fields(_ block: XMLElement, _ key: String) -> [XMLElement] {
        (block.children ?? []).compactMap { $0 as? XMLElement }.filter { $0.localName?.lowercased() == key }
    }

    private static func xmlField(_ block: XMLElement, _ key: String) -> String {
        let matches = fields(block, key)
        guard matches.count == 1, !(matches[0].children ?? []).contains(where: { $0 is XMLElement }) else { return "" }
        return matches[0].stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func referencedFile(_ block: XMLElement) throws -> String {
        let keys = ["file_name", "file"]
        let paths = keys.map { xmlField(block, $0) }.filter { !$0.isEmpty }
        guard keys.allSatisfy({ fields(block, $0).count <= 1 }),
              let path = paths.first, Set(paths.map(normalized)).count == 1 else {
            throw WBError.invalidData(L10n.tr("FCZ 图像索引缺少文件名或有冲突的引用。"))
        }
        return path
    }

    private static func parseCalibration(bits: Int, field: (String) -> String) -> WBDisplayCalibration? {
        let factor = bits == 8 ? 257 : 1
        guard let rawLo = Int(field("black")),
              let rawHi = Int(field("white")),
              rawLo >= 0, rawHi >= 0, rawLo <= 65_535, rawHi <= 65_535
        else { return nil }
        let lo = rawLo * factor
        let hi = rawHi * factor
        let gammaText = field("gamma")
        let gamma = gammaText.isEmpty ? 1.0 : (Double(gammaText) ?? -1)
        let invStr = field("invert").lowercased()
        let inv = (invStr == "true" || invStr == "1")
        guard lo >= 0, hi <= 65_535, hi > lo, gamma >= 0.01, gamma <= 100 else { return nil }
        return WBDisplayCalibration(lo: lo, hi: hi, gamma: gamma, inv: inv, bg: 0, round: false, rounding: nil)
    }

    static func calibratedLevel(_ value: Int, calibration s: WBDisplayCalibration) -> Int {
        let t = pow(min(1.0, max(0.0, Double(value - s.lo) / Double(max(1, s.hi - s.lo)))), s.gamma)
        return Int(floor(65535.0 * (s.inv ? (1.0 - t) : t)))
    }

    private static func calibrateRounding(page: inout DecodedRasterPage, screen: DecodedRasterPage) {
        guard var s = page.calibration, page.width == screen.width, page.height == screen.height else { return }
        var mapping = [Int16](repeating: -1, count: 65_536)
        let src = page.pixels
        let out = screen.pixels
        for i in 0..<src.count {
            let v = Int(src[i])
            let gray = Int16((Int(out[i]) + 128) / 257)
            if mapping[v] < 0 {
                let expected = calibratedLevel(v, calibration: s) >> 8
                if abs(expected - Int(gray)) > 1 { return }
                mapping[v] = gray
            } else if mapping[v] != gray {
                return
            }
        }
        var previous: Int16 = -1
        for g in mapping where g >= 0 {
            if previous >= 0 && (s.inv ? g > previous : g < previous) { return }
            previous = g
        }
        s.rounding = mapping
        page.calibration = s
    }

    // MARK: - Read FCZ

    // Old projects stored only an ordinal. Reproduce the old indexer's references as a
    // cross-check only. Never select or decode an exposure from these text matches.
    private static func legacyField(_ block: String, _ key: String) -> String {
        let pattern = "<\(key)(?:\\s[^>]*)?>([^<]*)</\(key)>"
        guard let value = ExposureCodec.firstRegexCapture(in: block, pattern: pattern) else { return "" }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
    }

    private static func verifiedLegacyBlocks(
        archive: [ZipEntry], folder: String, aliases: [String: String], paths: [String]
    ) throws -> [String] {
        let mismatch = WBError.verificationFailed(L10n.tr("旧项目的 FCZ 曝光图与当前索引不一致。为避免泳道错配，已停止打开。请重新导入原始 FCZ 并核对标注。"))
        let analysis = archive.first { $0.name.lowercased() == "analysis.xml" }
        let run = archive.first { $0.name.lowercased() == "run.xml" }
        guard let first = analysis ?? run, normalized(String(first.path.dropLast(first.name.count))) == folder else {
            throw mismatch
        }
        let allPaths = Set(archive.map { normalized($0.path) })
        let pattern = try NSRegularExpression(pattern: #"<image(?:\s[^>]*)?>([\s\S]*?)</image>"#, options: .caseInsensitive)
        var seen = Set<String>()
        var blocks: [String] = []
        for (entry, isAnalysis) in [(analysis, true), (run, false)] {
            guard let entry else { continue }
            guard normalized(entry.path) == folder + entry.name.lowercased(),
                  entry.bytes.count < 4 * 1024 * 1024, let xml = String(data: entry.bytes, encoding: .utf8) else { throw mismatch }
            let ns = xml as NSString
            for match in pattern.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
                let block = ns.substring(with: match.range(at: 1))
                var name = legacyField(block, isAnalysis ? "file_name" : "file")
                if name.isEmpty { name = legacyField(block, isAnalysis ? "file" : "file_name") }
                if name.isEmpty { continue }
                if isAnalysis { name = aliases[normalized(name)] ?? name }
                let relative = normalized(folder + name)
                var key = allPaths.contains(relative) ? relative : normalized(name)
                if !allPaths.contains(key) {
                    // The legacy reader also allowed one unambiguous leaf match.
                    guard let leaf = key.split(separator: "/").last.map(String.init),
                          leaf.hasSuffix(".png"), !isPreview(leaf) else { throw mismatch }
                    let candidates = archive.filter {
                        normalized($0.name) == leaf &&
                        !normalized($0.path).hasPrefix("open wb/") && !normalized($0.path).hasPrefix("magic wb/")
                    }
                    guard candidates.count == 1 else { throw mismatch }
                    key = normalized(candidates[0].path)
                }
                if seen.insert(key).inserted {
                    guard blocks.count < paths.count, paths[blocks.count] == key else { throw mismatch }
                    blocks.append(block)
                }
            }
        }
        guard blocks.count == paths.count else { throw mismatch }
        return blocks
    }

    static func read(bytes: Data, verifyLegacyChannels: Bool = false) throws -> [DecodedRasterPage] {
        let archive = try ZipArchive.unzip(bytes, mode: .fcz)

        // A root index is authoritative. Otherwise accept just one enclosing directory.
        // Never pair analysis.xml and run.xml from different runs, or depend on ZIP order.
        let folders = Set(archive.compactMap { entry -> String? in
            guard ["analysis.xml", "run.xml"].contains(entry.name.lowercased()) else { return nil }
            return normalized(String(entry.path.dropLast(entry.name.count)))
        })
        guard let first = folders.first else {
            throw WBError.invalidData(L10n.tr("未找到 FluorChem 的 analysis.xml 或 run.xml。"))
        }
        guard folders.contains("") || folders.count == 1 else {
            throw WBError.invalidData(L10n.tr("FCZ 中存在多套索引，无法确定曝光图。"))
        }
        let folder = folders.contains("") ? "" : first
        // The image references and every generation of derived.json share the same relative root.
        let folderDepth = folder.split(separator: "/").count
        let entries = archive.compactMap { entry -> ZipEntry? in
            if folder.isEmpty { return entry }
            guard normalized(entry.path).hasPrefix(folder) else { return nil }
            let relative = entry.path.split(separator: "/").dropFirst(folderDepth).joined(separator: "/")
            return ZipEntry(name: entry.name, path: relative, bytes: entry.bytes)
        }
        var lookup: [String: ZipEntry] = [:]
        for entry in entries {
            let key = normalized(entry.path)
            guard lookup[key] == nil else {
                throw WBError.invalidData(L10n.tr("FCZ 中有同名记录，不能确定曝光图。"))
            }
            lookup[key] = entry
        }
        let indexEntry = lookup["analysis.xml"]
        let analysisXML = try decodeXML(indexEntry)
        let runXML = try decodeXML(lookup["run.xml"])
        let definitions = try analysisXML?.elements("image") ?? []
        let acquired = try runXML?.elements("image") ?? []

        func isProvenanceFolder(_ path: String) -> Bool {
            path.lowercased().split(separator: "/").dropLast().contains { $0 == "open wb" || $0 == "magic wb" }
        }

        // Parse historical Open WB / legacy Magic WB provenance files in chronological generation order:
        // derived.json (gen 1) < derived (2).json (gen 2) < derived (10).json (gen 10)
        func historyGeneration(_ path: String) -> (Int, Int) {
            let lower = normalized(path)
            let era = lower.hasPrefix("open wb/") ? 2 : 1
            if lower == "open wb/derived.json" || lower == "magic wb/derived.json" { return (era, 1) }
            if let numStr = ExposureCodec.firstRegexCapture(in: lower, pattern: #"^(?:open|magic) wb/derived \((\d+)\)\.json$"#),
               let n = Int(numStr) {
                return (era, n)
            }
            return (era, Int.max)
        }
        let historyEntries = entries.filter {
            let lower = normalized($0.path)
            return lower == "open wb/derived.json" ||
                lower == "magic wb/derived.json" ||
                lower.range(of: #"^(?:open|magic) wb/derived \(\d+\)\.json$"#, options: .regularExpression) != nil
        }.sorted { historyGeneration($0.path) < historyGeneration($1.path) }

        var aliases: [String: String] = [:]
        struct HistoryLayer {
            let index: Int
            let path: String
            let view: WBDisplayCalibration?
        }
        struct HistoryRecord {
            let layers: [HistoryLayer]
            let expectedHashes: [Int: String]
        }
        var records: [HistoryRecord] = []

        for hist in historyEntries {
            guard hist.bytes.count <= 1024 * 1024,
                  let obj = try? JSONSerialization.jsonObject(with: hist.bytes) as? [String: Any],
                  (obj["status"] as? String) == "DERIVED",
                  let sw = obj["software"] as? String, (sw.hasPrefix("OpenWB") || sw.hasPrefix("Open WB") || sw.hasPrefix("Magic WB")),
                  let rawLayers = obj["layers"] as? [[String: Any]],
                  let rawChannels = obj["channels"] as? [[String: Any]]
            else {
                throw WBError.invalidData(L10n.tr("无法识别 FCZ 中的派生数据。"))
            }
            var hashes: [Int: String] = [:]
            for ch in rawChannels {
                if let idx = ch["index"] as? Int, let sha = ch["outputGraySHA256"] as? String {
                    hashes[idx] = sha
                }
            }
            var parsedLayers: [HistoryLayer] = []
            for item in rawLayers {
                guard let idx = item["index"] as? Int, let path = item["path"] as? String else {
                    throw WBError.invalidData(L10n.tr("FCZ 派生层索引异常。"))
                }
                if let analysisPath = item["analysisPath"] as? String,
                   let originalPath = item["originalPath"] as? String {
                    let apKey = normalized(analysisPath)
                    let opKey = normalized(originalPath)
                    guard apKey.range(of: #"^(?:open wb/owb|magic wb/mwb)-[\w-]+\.png$"#, options: .regularExpression) != nil,
                          lookup[apKey] != nil,
                          !isProvenanceFolder(opKey),
                          lookup[opKey] != nil
                    else {
                        throw WBError.invalidData(L10n.tr("FCZ 派生映射校验失败。"))
                    }
                    guard aliases[apKey] == nil || aliases[apKey].map(normalized) == opKey else {
                        throw WBError.invalidData(L10n.tr("FCZ 派生数据中存在冲突的曝光图映射。"))
                    }
                    aliases[apKey] = originalPath
                }
                var viewCal: WBDisplayCalibration?
                if let view = item["view"] as? [String: Any],
                   let lo = view["lo"] as? Int,
                   let hi = view["hi"] as? Int,
                   let bg = view["bg"] as? Int,
                   let gamma = (view["gamma"] as? NSNumber)?.doubleValue,
                   let inv = view["inv"] as? Bool {
                    guard lo >= 0, lo < hi, hi <= 65_535, bg >= -100, bg <= 100, gamma >= 0.01, gamma <= 100 else {
                        throw WBError.invalidData(L10n.tr("FCZ 派生显示参数超出范围。"))
                    }
                    let round = (view["round"] as? Bool) ?? true
                    viewCal = WBDisplayCalibration(lo: lo, hi: hi, gamma: gamma, inv: inv, bg: bg, round: round, rounding: nil)
                }
                parsedLayers.append(HistoryLayer(index: idx, path: path, view: viewCal))
            }
            records.append(HistoryRecord(layers: parsedLayers, expectedHashes: hashes))
        }

        var files: [(entry: ZipEntry, xml: XMLElement)] = []
        var usedPaths = Set<String>()

        func appendFile(_ name: String, xml: XMLElement) throws {
            let key = normalized(name)
            guard !isProvenanceFolder(key), let file = lookup[key],
                  file.name.lowercased().hasSuffix(".png"), !isPreview(file.name) else {
                throw WBError.invalidData(L10n.tr("FCZ 引用的曝光图缺失或仅有预览图。"))
            }
            if usedPaths.insert(key).inserted {
                files.append((file, xml))
            }
        }

        for def in definitions {
            let rawName = try referencedFile(def)
            let mapped = aliases[normalized(rawName)] ?? rawName
            try appendFile(mapped, xml: def)
        }
        for acq in acquired {
            try appendFile(referencedFile(acq), xml: acq)
        }
        guard !files.isEmpty else {
            throw WBError.invalidData(L10n.tr("FCZ 中未找到可确认的曝光数据。"))
        }
        var legacyBlocks: [String]?
        if verifyLegacyChannels {
            // Earlier readers only recognized derived records at the archive root.
            if !folder.isEmpty, !historyEntries.isEmpty || archive.contains(where: {
                normalized($0.path).range(of: #"^(?:open|magic) wb/derived(?: \(\d+\))?\.json$"#, options: .regularExpression) != nil
            }) {
                throw WBError.verificationFailed(L10n.tr("无法核实旧项目中 FCZ 派生图的来源，请重新导入原始 FCZ 并核对标注。"))
            }
            legacyBlocks = try verifiedLegacyBlocks(archive: archive, folder: folder, aliases: aliases,
                                                     paths: files.map { folder + normalized($0.entry.path) })
        }

        let dimBlock = try analysisXML?.elements("image_size").first
        let expectedW = dimBlock.flatMap { Int(xmlField($0, "x")) } ?? 0
        let expectedH = dimBlock.flatMap { Int(xmlField($0, "y")) } ?? 0

        var pages: [DecodedRasterPage] = []
        var totalPixels = 0
        for (file, xml) in files {
            var page = try RasterCodec.decodePNG(file.bytes, rejectExifOrientation: verifyLegacyChannels)
            totalPixels += page.width * page.height
            guard totalPixels <= ExposureCodec.maxTotalPixels else {
                throw WBError.limitExceeded(L10n.tr("FCZ 总像素数过大。"))
            }
            if (expectedW > 0 && page.width != expectedW) || (expectedH > 0 && page.height != expectedH) {
                throw WBError.invalidData(L10n.tr("曝光图尺寸与 FCZ 索引不符。"))
            }
            page.label = file.name.replacingOccurrences(of: #"\.png$"#, with: "", options: [.regularExpression, .caseInsensitive])
            page.calibration = parseCalibration(bits: page.bits) { xmlField(xml, $0) }
            if let legacyBlocks {
                let block = legacyBlocks[pages.count]
                let previous = parseCalibration(bits: page.bits) { legacyField(block, $0) }
                page.legacyCalibrationChanged = previous != page.calibration
            }
            page.displayInverted = page.calibration?.inv ?? false
            page.originalArchivePath = folder + file.path
            // Preserve decoded PNG derived flag — never clear an imported derived PNG to false.
            pages.append(page)
        }

        // Apply verified derived layers (strictly marking page.isDerived = true so they never masquerade as sensor originals!)
        for rec in records {
            for layer in rec.layers {
                guard layer.index >= 0, layer.index < pages.count,
                      let entry = lookup[normalized(layer.path)],
                      normalized(entry.path).range(of: #"^(?:open wb/owb|magic wb/mwb)-[\w-]+\.png$"#, options: .regularExpression) != nil
                else {
                    throw WBError.invalidData(L10n.tr("FCZ 派生层路径校验失败。"))
                }
                let decoded = try RasterCodec.decodePNG(entry.bytes, rejectExifOrientation: verifyLegacyChannels)
                guard decoded.width == pages[layer.index].width,
                      decoded.height == pages[layer.index].height,
                      decoded.bits == pages[layer.index].bits
                else {
                    throw WBError.invalidData(L10n.tr("FCZ 派生图层尺寸或位深不符。"))
                }
                if let expectedSHA = rec.expectedHashes[layer.index] {
                    guard ZlibCodec.sha256Hex(decoded.pixels) == expectedSHA else {
                        throw WBError.verificationFailed(L10n.tr("FCZ 派生图层校验失败。"))
                    }
                }
                pages[layer.index].pixels = decoded.pixels
                if let view = layer.view {
                    pages[layer.index].calibration = view
                    pages[layer.index].legacyCalibrationChanged = false
                    pages[layer.index].displayInverted = view.inv
                }
            }
            for i in pages.indices {
                pages[i].isDerived = true
            }
        }

        // Optional display rounding calibration on unmodified single-channel FCZ
        let displayCandidates = entries.filter {
            $0.path == $0.name && $0.name.lowercased().hasSuffix(".png") && !isPreview($0.name) &&
            !usedPaths.contains(normalized($0.path)) && $0.bytes.count > 32 && $0.bytes[24] == 8
        }
        if pages.count == 1, displayCandidates.count == 1,
           let cal = pages[0].calibration, cal.bg == 0, !cal.round {
            let disp = displayCandidates[0]
            let dw = Int(disp.bytes.readUInt32BE(at: 16))
            let dh = Int(disp.bytes.readUInt32BE(at: 20))
            if pages[0].width == dw && pages[0].height == dh {
                if let decodedDisplay = try? RasterCodec.decodePNG(disp.bytes) {
                    calibrateRounding(page: &pages[0], screen: decodedDisplay)
                }
            }
        }

        // Determine export availability during import, while the archive and index are already decoded.
        if folder.isEmpty, pages.count == 1, let indexEntry, indexEntry.path == indexEntry.name,
           definitions.count == 1, presentationFileKey(in: definitions[0]) != nil,
           !isProvenanceFolder(files[0].entry.path) {
            pages[0].canExportDerivedFCZ = true
        }
        return pages
    }

    // MARK: - Single-Channel Verified Derived FCZ Writer

    private static func presentationFileKey(in block: XMLElement) -> String? {
        guard fields(block, "file_name").count + fields(block, "file").count == 1 else { return nil }
        let key = xmlField(block, "file_name").isEmpty ? "file" : "file_name"
        guard [key, "black", "white", "gamma", "invert"].allSatisfy({ !xmlField(block, $0).isEmpty }) else {
            return nil
        }
        return key
    }

    private static func nearestResize(_ data: [UInt16], fromW: Int, fromH: Int, toW: Int, toH: Int) -> [UInt16] {
        if fromW == toW && fromH == toH { return data }
        var out = [UInt16](repeating: 0, count: toW * toH)
        for y in 0..<toH {
            let sy = min(fromH - 1, Int((Double(y) + 0.5) * Double(fromH) / Double(toH)))
            let srcRow = sy * fromW
            let dstRow = y * toW
            for x in 0..<toW {
                let sx = min(fromW - 1, Int((Double(x) + 0.5) * Double(fromW) / Double(toW)))
                out[dstRow + x] = data[srcRow + sx]
            }
        }
        return out
    }

    private static func isSensorProtectedName(_ path: String) -> Bool {
        let separators = CharacterSet(charactersIn: "/_. -")
        let tokens = path.uppercased().components(separatedBy: separators)
        let forbidden: Set<String> = ["RAW", "SENSOR", "DARK", "NOFILTER", "ACQUISITION"]
        return tokens.contains { forbidden.contains($0) }
    }

    static func deriveDisplayCopy(frame: WBFrame) throws -> Data {
        guard let container = frame.container,
              container.fileExtension == "fcz",
              container.channelCount == 1
        else {
            throw WBError.unsupported(L10n.tr("仅单通道 FluorChem FCZ 支持导出原格式显示副本，请改用 PNG 或 TIFF。"))
        }
        guard ZlibCodec.sha256Hex(container.bytes) == container.sha256 else {
            throw WBError.verificationFailed(L10n.tr("FCZ 来源校验失败。"))
        }
        let originals = try read(bytes: container.bytes)
        guard originals.count == 1,
              originals[0].width == frame.width,
              originals[0].height == frame.height,
              originals[0].bits == frame.bits,
              originals[0].pixels == frame.rawPixels,
              let originalPath = originals[0].originalArchivePath,
              !originalPath.lowercased().hasPrefix("open wb/"),
              !originalPath.lowercased().hasPrefix("magic wb/")
        else {
            throw WBError.unsupported(L10n.tr("FCZ 结构不符合单通道派生条件，请改用 PNG 或 TIFF 导出。"))
        }

        let files = try ZipArchive.unzip(container.bytes, mode: .fcz)
        guard let indexEntry = files.first(where: { $0.path == $0.name && normalized($0.path) == "analysis.xml" }) else {
            throw WBError.unsupported(L10n.tr("FCZ 缺少可验证的 analysis.xml，请改用 PNG 或 TIFF 导出。"))
        }
        let runEntry = files.first(where: { $0.path == $0.name && normalized($0.path) == "run.xml" })
        let infoEntry = files.first(where: { $0.path == $0.name && normalized($0.path) == "info.xml" })
        guard let xml = try decodeXML(indexEntry) else { throw WBError.invalidData(L10n.tr("FCZ 缺少分析索引。")) }
        let acquired = try decodeXML(runEntry)?.elements("image") ?? []
        let blocks = try xml.elements("image")
        guard blocks.count == 1 else {
            throw WBError.unsupported(L10n.tr("多图 FCZ 不支持原格式回写，请改用 PNG 或 TIFF 导出。"))
        }
        guard let key = presentationFileKey(in: blocks[0]) else {
            throw WBError.unsupported(L10n.tr("FCZ 分析参数结构不完整，请改用 PNG 或 TIFF 导出。"))
        }

        var protectedNames: Set<String> = [normalized(originalPath)]
        for item in acquired + blocks {
            for k in ["file", "file_name"] {
                let ref = normalized(xmlField(item, k))
                if !ref.isEmpty {
                    protectedNames.insert(ref)
                    if let leaf = ref.split(separator: "/").last {
                        protectedNames.insert(String(leaf))
                    }
                }
            }
        }

        let lut = WBDisplayEngine.grayMap(for: frame)
        let screen = WBDisplayEngine.screenMap(for: frame, grayMap: lut)
        let layerName = "OWB-\(UUID().uuidString.lowercased()).png"
        let layerBytes = try RasterCodec.writePNG(width: frame.width, height: frame.height, pixels: frame.rawPixels, bits: frame.bits)
        var additions: [ZipAddition] = [ZipAddition(name: layerName, bytes: layerBytes)]

        let viewCal = frame.currentViewCalibration()
        var analysisPath = "Open WB/\(layerName)"
        var xmlLo = viewCal.lo
        var xmlHi = viewCal.hi
        var xmlGamma = viewCal.gamma
        var xmlInv = viewCal.inv

        // Non-linear global midtone adjustment after inversion cannot be represented in FluorChem XML directly;
        // write a dedicated labelled 16-bit display view while keeping raw sensor PNG untouched.
        if frame.midtone != 0 || frame.bits != 16 {
            let baked = frame.rawPixels.map { lut[Int($0)] }
            let viewName = "OWB-view-\(UUID().uuidString.lowercased()).png"
            additions.append(ZipAddition(
                name: viewName,
                bytes: try RasterCodec.writePNG(width: frame.width, height: frame.height, pixels: baked, bits: 16)
            ))
            analysisPath = "Open WB/\(viewName)"
            xmlLo = 0
            xmlHi = 65_535
            xmlGamma = 1.0
            xmlInv = false
        }

        let updates: [(String, String)] = [
            (key, analysisPath),
            ("black", String(xmlLo)),
            ("white", String(xmlHi)),
            ("gamma", String(xmlGamma)),
            ("invert", xmlInv ? "True" : "False"),
        ]
        for (k, v) in updates {
            guard let field = fields(blocks[0], k).first else {
                throw WBError.verificationFailed(L10n.tr("FCZ 分析图索引校验失败。"))
            }
            field.stringValue = v
        }
        let analysisData = xml.document.xmlData
        // The history layer overrides the displayed calibration on readback. Verify the actual
        // instrument XML separately so it cannot pass with stale parameters behind that layer.
        let written = try InstrumentXML(String(decoding: analysisData, as: UTF8.self)).elements("image")
        guard written.count == 1, updates.allSatisfy({ xmlField(written[0], $0.0) == $0.1 }) else {
            throw WBError.verificationFailed(L10n.tr("FCZ 分析图索引校验失败。"))
        }
        var presentation: [String: Data] = [indexEntry.path: analysisData]
        if let infoEntry, let meta = try decodeXML(infoEntry) {
            let tag = "Open WB DERIVED - "
            let labels = try meta.elements("name") + meta.elements("title")
            if let label = labels.first, let text = label.stringValue, !text.hasPrefix(tag),
               !(label.children ?? []).contains(where: { $0 is XMLElement }) {
                label.stringValue = tag + text
                presentation[infoEntry.path] = meta.document.xmlData
            }
        }

        let display16 = frame.rawPixels.map { UInt16(screen[Int($0)]) * 257 }
        for file in files {
            if file.path != file.name ||
                protectedNames.contains(normalized(file.path)) ||
                isSensorProtectedName(file.path) ||
                file.bytes.count < 33 {
                continue
            }
            let lower = file.name.lowercased()
            let isFull = lower.range(of: #"^(?:fce_(?:.*_)?\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}|display(?:[ _.-].*)?)\.png$"#, options: .regularExpression) != nil
            let isPrev = isPreviewPNG(lower)
            if !isFull && !isPrev { continue }
            let dw = Int(file.bytes.readUInt32BE(at: 16))
            let dh = Int(file.bytes.readUInt32BE(at: 20))
            let dbits = Int(file.bytes[24])
            if dw <= 0 || dh <= 0 || dw > 65_536 || dh > 65_536 || (dbits != 8 && dbits != 16) { continue }
            if isFull && (dw != frame.width || dh != frame.height || dbits != 8) { continue }
            if isPrev && (dw > 2048 || dh > 2048 || dw * dh > 2048 * 2048) { continue }
            let srcView = dbits == 8 ? display16 : frame.rawPixels.map { lut[Int($0)] }
            let resized = nearestResize(srcView, fromW: frame.width, fromH: frame.height, toW: dw, toH: dh)
            presentation[file.path] = try RasterCodec.writePNG(width: dw, height: dh, pixels: resized, bits: dbits)
        }

        let sha = ZlibCodec.sha256Hex(frame.rawPixels)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let provenance: [String: Any] = [
            "software": "Open WB \(WBAppVersion.current)",
            "status": "DERIVED",
            "createdAt": iso.string(from: Date()),
            "sourceName": container.name,
            "sourceHash": container.sha256,
            "sourceDerived": container.isDerived || frame.isDerived,
            "mode": "display",
            "channels": [[
                "index": 0,
                "label": frame.name,
                "width": frame.width,
                "height": frame.height,
                "bits": frame.bits,
                "changedPixels": 0,
                "originalGraySHA256": sha,
                "outputGraySHA256": sha,
                "inverted": frame.displayInverted,
            ]],
            "layers": [[
                "index": 0,
                "path": "Open WB/\(layerName)",
                "originalPath": originalPath,
                "analysisPath": analysisPath,
                "view": [
                    "lo": viewCal.lo,
                    "hi": viewCal.hi,
                    "inv": viewCal.inv,
                    "bg": viewCal.bg,
                    "gamma": viewCal.gamma,
                    "round": viewCal.round,
                ] as [String: Any],
            ]],
        ]
        let provBytes = try JSONSerialization.data(withJSONObject: provenance, options: [.sortedKeys])
        additions.append(ZipAddition(name: "derived.json", bytes: provBytes))

        let out = try ZipArchive.bundleResults(
            sourceZip: container.bytes,
            additions: additions,
            fczPresentation: presentation
        )
        let verified = try read(bytes: out)
        guard verified.count == 1,
              verified[0].isDerived,
              verified[0].width == frame.width,
              verified[0].height == frame.height,
              verified[0].pixels == frame.rawPixels,
              verified[0].calibration?.lo == viewCal.lo,
              verified[0].calibration?.hi == viewCal.hi,
              verified[0].calibration?.inv == viewCal.inv,
              verified[0].calibration?.bg == viewCal.bg
        else {
            throw WBError.verificationFailed(L10n.tr("FCZ 副本自检失败，未写入文件。"))
        }
        return out
    }
}
