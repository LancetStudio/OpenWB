import CoreGraphics
import Foundation

@main
struct VerifyCore {
    static func main() throws {
        try testTIFFRoundTripAndVariants()
        try testPNGRoundTripAndSimulationReject()
        try testSCNAndMSCN()
        try test1SCAndCLX()
        try testFCZReadCalibrateAndDerive()
        try testZipSecurityAndBundling()
        try testDisplayPipelineOrder()
        try testLegacyProjectsAndMergeExport()
        print("PASS: all 8 core format, security, LUT, project, and export regression suites")
    }

    // MARK: - 1. TIFF (16-bit full range, 8-bit, WhiteIsZero, BE, Orientation, Deflate, PackBits, Predictor)

    static func testTIFFRoundTripAndVariants() throws {
        // Full 65,536 adjacent 16-bit grayscale values (256x256)
        var full16 = [UInt16](repeating: 0, count: 65_536)
        for i in 0..<65_536 { full16[i] = UInt16(i) }
        let tiff16Raw = try RasterCodec.writeTIFF(width: 256, height: 256, pixels: full16, bits: 16, markDerived: false)
        let decoded16Raw = try RasterCodec.decodeTIFF(tiff16Raw)
        precondition(decoded16Raw.count == 1 && !decoded16Raw[0].isDerived)
        precondition(decoded16Raw[0].width == 256 && decoded16Raw[0].height == 256 && decoded16Raw[0].bits == 16)
        precondition(decoded16Raw[0].pixels == full16)

        // Derived TIFF Tag 270 round-trip
        let tiff16Derived = try RasterCodec.writeTIFF(width: 256, height: 256, pixels: full16, bits: 16, markDerived: true)
        let decoded16Derived = try RasterCodec.decodeTIFF(tiff16Derived)
        precondition(decoded16Derived[0].isDerived == true, "Derived TIFF must preserve Magic WB DERIVED tag")
        precondition(decoded16Derived[0].pixels == full16)

        // 8-bit TIFF round-trip
        let gray8: [UInt16] = (0..<256).map { UInt16($0 * 257) }
        let tiff8 = try RasterCodec.writeTIFF(width: 16, height: 16, pixels: gray8, bits: 8)
        let decoded8 = try RasterCodec.decodeTIFF(tiff8)
        precondition(decoded8[0].bits == 8 && decoded8[0].pixels == gray8)

        // Big-endian, WhiteIsZero, Deflate + Horizontal Predictor 2, Orientation 6 (90° CW)
        // Original 2x3 image (rows): [10, 40], [70, 100], [130, 160] (8-bit WhiteIsZero -> BlackIsZero: 255 - v)
        var rawRows = Data()
        let srcVals: [[UInt8]] = [[10, 40], [70, 100], [130, 160]]
        for row in srcVals {
            // Predictor 2 delta per row
            rawRows.append(row[0])
            rawRows.append(row[1] &- row[0])
        }
        let deflated = try ZlibCodec.deflate(rawRows, rawDeflate: false)
        let beTiff = buildSyntheticBETIFF(
            w: 2, h: 3, bits: 8, compression: 8, photo: 0, predictor: 2, orientation: 6, strip: deflated
        )
        let decodedBE = try RasterCodec.decodeTIFF(beTiff)
        precondition(decodedBE[0].width == 3 && decodedBE[0].height == 2)
        // Orientation 6: swap(x,y) + flipX -> (x=0,y=0)->(u=0,v=0)->dx=2,dy=0
        let expected00 = UInt16((255 - 10) * 257)
        precondition(decodedBE[0].pixels[0 * 3 + 2] == expected00)

        // PackBits compressed TIFF
        let packStrip = Data([0xFE, 0x2A, 0x01, 0x10, 0x20]) // 3x 0x2A, then literal 0x10, 0x20 -> 5 bytes? wait 2x2=4 bytes: 0xFF 0x2A (2x), 0x01 0x10 0x20 (2x)
        _ = packStrip
        let pb4 = Data([0xFF, 0x2A, 0x01, 0x10, 0x20]) // 2x 0x2A + 2 literals = 4 pixels
        let pbTiff = buildSyntheticBETIFF(
            w: 2, h: 2, bits: 8, compression: 32773, photo: 1, predictor: 1, orientation: 1, strip: pb4
        )
        let decPB = try RasterCodec.decodeTIFF(pbTiff)
        let expectedPB: [UInt16] = [UInt16(0x2A * 257), UInt16(0x2A * 257), UInt16(0x10 * 257), UInt16(0x20 * 257)]
        precondition(decPB[0].pixels == expectedPB)
    }

    static func buildSyntheticBETIFF(
        w: Int, h: Int, bits: Int, compression: Int, photo: Int, predictor: Int, orientation: Int, strip: Data
    ) -> Data {
        let tags: [(UInt16, UInt16, UInt32)] = [
            (256, 4, UInt32(w)),
            (257, 4, UInt32(h)),
            (258, 3, UInt32(bits)),
            (259, 3, UInt32(compression)),
            (262, 3, UInt32(photo)),
            (273, 4, UInt32(8 + 2 + 12 * 12 + 4)),
            (274, 3, UInt32(orientation)),
            (277, 3, 1),
            (278, 4, UInt32(h)),
            (279, 4, UInt32(strip.count)),
            (317, 3, UInt32(predictor)),
            (339, 3, 1),
        ]
        var out = Data([77, 77, 0, 42, 0, 0, 0, 8])
        func put16BE(_ v: UInt16) { out.append(UInt8(v >> 8)); out.append(UInt8(v & 0xFF)) }
        put16BE(UInt16(tags.count))
        for (id, type, val) in tags {
            put16BE(id)
            put16BE(type)
            out.appendUInt32BE(1)
            if type == 3 {
                put16BE(UInt16(val))
                put16BE(0)
            } else {
                out.appendUInt32BE(val)
            }
        }
        out.appendUInt32BE(0)
        out.append(strip)
        return out
    }

    // MARK: - 2. PNG (16-bit full precision, Window tEXt, DERIVED badge, SIMULATION reject)

    static func testPNGRoundTripAndSimulationReject() throws {
        var pixels = [UInt16](repeating: 0, count: 65_536)
        for i in 0..<65_536 { pixels[i] = UInt16(i) }
        let png16 = try RasterCodec.writePNG(width: 256, height: 256, pixels: pixels, bits: 16, windowRange: (1200, 48000))
        let dec = try RasterCodec.decodePNG(png16)
        precondition(dec.width == 256 && dec.height == 256 && dec.bits == 16)
        precondition(dec.pixels == pixels)
        precondition(dec.isDerived == true)
        precondition(dec.pngWindowRange?.lo == 1200 && dec.pngWindowRange?.hi == 48000)

        // Inject Magic WB SIMULATION and assert rejection
        let simPayload = Data("Description\0Magic WB SIMULATION".utf8)
        let typeData = Data("tEXt".utf8)
        var crcIn = Data()
        crcIn.append(typeData)
        crcIn.append(simPayload)
        var badPNG = Data()
        badPNG.append(png16.subdata(in: 0..<33))
        badPNG.appendUInt32BE(UInt32(simPayload.count))
        badPNG.append(crcIn)
        badPNG.appendUInt32BE(ZlibCodec.crc32(crcIn))
        badPNG.append(png16.subdata(in: 33..<png16.count))
        var rejected = false
        do { _ = try RasterCodec.decodePNG(badPNG) } catch { rejected = true }
        precondition(rejected, "Magic WB SIMULATION PNG must be rejected")
    }

    // MARK: - 3. Bio-Rad SCN / MSCN

    static func testSCNAndMSCN() throws {
        let w = 16, h = 12
        let pix: [UInt16] = (0..<(w * h)).map { UInt16($0 * 300) }
        let scn = try ExposureCodec.createDerivedSCN(
            width: w,
            height: h,
            pixels: pix,
            sourceName: "trypsin_digest_gel.tif",
            sourceHash: nil,
            sourceDerived: false,
            inverted: true,
            displayParameters: nil
        )
        let pages = try ExposureCodec.read(bytes: scn, fileName: "derived.scn")
        precondition(pages.count == 1)
        precondition(pages[0].isDerived == true)
        precondition(pages[0].displayInverted == true)
        precondition(pages[0].pixels == pix)

        // Test Bio-Rad quirk: missing trailing "--" on inner boundary & dual-channel MSCN
        let raw1 = Data([1, 0, 2, 0, 3, 0, 4, 0])
        let raw2 = Data([10, 0, 20, 0, 30, 0, 40, 0])
        let itemXML = Data("<root><channel_count>2</channel_count></root>".utf8)
        let imgXML1 = Data(#"<root><size_pix width="2" height="2"/><image zero_is="black"/><application value="Chemi"/></root>"#.utf8)
        let imgXML2 = Data(#"<root><size_pix width="2" height="2"/><image zero_is="white"/><application value="Colorimetric"/></root>"#.utf8)
        var mscn = Data()
        mscn.append(Data("MIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=\"OUT\"\r\n\r\n".utf8))
        mscn.append(Data("--OUT\r\nContent-Type: text/xml\r\nContent-Description: ItemHeaderTag\r\nContent-Length: \(itemXML.count)\r\n\r\n".utf8))
        mscn.append(itemXML)
        mscn.append(Data("--OUT\r\nContent-Type: multipart/mixed; boundary=\"IN1\"\r\nContent-Description: ScanImageTag0\r\n\r\n".utf8))
        mscn.append(Data("--IN1\r\nContent-Type: application/octet-stream\r\nContent-Description: ImageData\r\nContent-Length: \(raw1.count)\r\n\r\n".utf8))
        mscn.append(raw1) // binary touches next delimiter directly!
        mscn.append(Data("--IN1\r\nContent-Type: text/xml\r\nContent-Description: ImageHeader\r\nContent-Length: \(imgXML1.count)\r\n\r\n".utf8))
        mscn.append(imgXML1)
        // Intentionally omit --IN1-- and jump straight to --OUT!
        mscn.append(Data("--OUT\r\nContent-Type: multipart/mixed; boundary=\"IN2\"\r\nContent-Description: ScanImageTag1\r\n\r\n".utf8))
        mscn.append(Data("--IN2\r\nContent-Type: application/octet-stream\r\nContent-Description: ImageData\r\nContent-Length: \(raw2.count)\r\n\r\n".utf8))
        mscn.append(raw2)
        mscn.append(Data("--IN2\r\nContent-Type: text/xml\r\nContent-Description: ImageHeader\r\nContent-Length: \(imgXML2.count)\r\n\r\n".utf8))
        mscn.append(imgXML2)
        mscn.append(Data("--IN2--\r\n--OUT--\r\n".utf8))
        let multi = try ExposureCodec.read(bytes: mscn, fileName: "dual.mscn")
        precondition(multi.count == 2)
        precondition(multi[0].label == "Chemi" && multi[0].pixels == [1, 2, 3, 4] && multi[0].displayInverted == false)
        precondition(multi[1].label == "Colorimetric" && multi[1].pixels == [10, 20, 30, 40] && multi[1].displayInverted == true)
    }

    // MARK: - 4. Legacy 1SC & CLX

    static func test1SCAndCLX() throws {
        // Synthetic CLX: 36-byte header + 4x2 16-bit pixels
        var clx = Data(count: 16) // arbitrary prefix
        clx.append(Data(count: 12))
        clx.appendUInt32LE(4) // w
        clx.appendUInt32LE(2) // h
        clx.appendUInt32LE(16) // bits
        clx.append(Data(count: 8))
        clx.appendUInt32LE(16) // byte len
        let expected: [UInt16] = [100, 200, 300, 400, 500, 600, 700, 800]
        for v in expected { clx.appendUInt16LE(v) }
        let decCLX = try ExposureCodec.read(bytes: clx, fileName: "test.clx")
        precondition(decCLX.count == 1 && decCLX[0].width == 4 && decCLX[0].height == 2 && decCLX[0].pixels == expected)

        // Synthetic 1SC (2x2 16-bit bottom-up flip)
        var fsc = Data(count: 380)
        fsc[0] = 175; fsc[1] = 175
        let intel = Data("Intel Format".utf8)
        fsc.replaceSubrange(32..<(32 + intel.count), with: intel)

        // Build Block 128 (schema names + key + item)
        var b128 = Data(count: 8)
        func appendNameField(id: UInt32, str: String) {
            let bytes = Data((str + "\0").utf8)
            b128.appendUInt16LE(16)
            b128.appendUInt16LE(UInt16(8 + bytes.count))
            b128.appendUInt32LE(id)
            b128.append(bytes)
        }
        appendNameField(id: 1, str: "SCN")
        appendNameField(id: 2, str: "nxpix")
        appendNameField(id: 3, str: "nypix")
        appendNameField(id: 4, str: "bytes_per_pix")
        appendNameField(id: 5, str: "endian")

        // Key field (type 100, id 50): 4 descriptors * 36 bytes
        var keyBody = Data()
        func appendDesc(dataType: UInt16, offset: UInt32, nameID: UInt32, size: UInt32) {
            keyBody.appendUInt16LE(dataType)
            keyBody.appendUInt16LE(0)
            keyBody.appendUInt32LE(1) // count = 1
            keyBody.appendUInt32LE(offset)
            keyBody.appendUInt32LE(nameID)
            keyBody.appendUInt32LE(0)
            keyBody.appendUInt32LE(size)
            keyBody.append(Data(count: 12))
        }
        appendDesc(dataType: 4, offset: 0, nameID: 2, size: 2) // nxpix
        appendDesc(dataType: 4, offset: 2, nameID: 3, size: 2) // nypix
        appendDesc(dataType: 2, offset: 4, nameID: 4, size: 1) // bytes_per_pix
        appendDesc(dataType: 2, offset: 5, nameID: 5, size: 1) // endian
        b128.appendUInt16LE(100)
        b128.appendUInt16LE(UInt16(8 + keyBody.count))
        b128.appendUInt32LE(50)
        b128.append(keyBody)

        // Item field (type 101): 20 bytes
        var itemBody = Data(count: 20)
        itemBody.writeUInt16LE(77, at: 0) // scan payload field type
        itemBody.writeUInt32LE(50, at: 8) // key id
        itemBody.writeUInt32LE(1, at: 16) // name id "SCN"
        b128.appendUInt16LE(101)
        b128.appendUInt16LE(UInt16(8 + itemBody.count))
        b128.appendUInt32LE(60)
        b128.append(itemBody)
        b128.append(Data(count: 8)) // terminator type 0

        // Block 129 (payload)
        var b129 = Data(count: 8)
        b129.appendUInt16LE(77)
        b129.appendUInt16LE(8 + 6)
        b129.appendUInt32LE(0)
        b129.appendUInt16LE(2) // nxpix = 2
        b129.appendUInt16LE(2) // nypix = 2
        b129.append(2) // bytes_per_pix = 2
        b129.append(0) // endian = 0
        b129.append(Data(count: 8)) // terminator

        // Block 130 (pixels bottom-up: row0=[30,40], row1=[10,20] -> top-down [10,20,30,40])
        var b130 = Data()
        for v: UInt16 in [30, 40, 10, 20] { b130.appendUInt16LE(v) }

        let off128 = fsc.count
        fsc.append(b128)
        let off129 = fsc.count
        fsc.append(b129)
        let off130 = fsc.count
        fsc.append(b130)

        func writeBlockDir(slot: Int, type: UInt16, start: Int, len: Int) {
            let p = 160 + slot * 20
            fsc.writeUInt16LE(type, at: p)
            fsc.writeUInt32LE(UInt32(start), at: p + 8)
            fsc.writeUInt32LE(UInt32(len), at: p + 12)
        }
        writeBlockDir(slot: 0, type: 128, start: off128, len: b128.count)
        writeBlockDir(slot: 1, type: 129, start: off129, len: b129.count)
        writeBlockDir(slot: 2, type: 130, start: off130, len: b130.count)

        let dec1SC = try ExposureCodec.read(bytes: fsc, fileName: "gel.1sc")
        precondition(dec1SC.count == 1 && dec1SC[0].pixels == [10, 20, 30, 40])
    }

    // MARK: - 5. FCZ Read, Calibration, Derived Copy, & NoFilter Sensor Guard

    static func testFCZReadCalibrateAndDerive() throws {
        let w = 8, h = 8
        let sensorPixels: [UInt16] = (0..<(w * h)).map { UInt16(5000 + $0 * 800) }
        // True unmodified sensor PNG carries NO Magic WB DERIVED tag
        let sensorPNG = try RasterCodec.writePNG(width: w, height: h, pixels: sensorPixels, bits: 16, markDerived: false)
        let dispPixels: [UInt16] = sensorPixels.map { v in
            let t = min(1.0, max(0.0, Double(Int(v) - 5000) / 51000.0))
            let g8 = Int(floor(65535.0 * t)) >> 8
            return UInt16(g8 * 257)
        }
        let dispPNG = try RasterCodec.writePNG(width: w, height: h, pixels: dispPixels, bits: 8, markDerived: false)
        let noFilterPNG = try RasterCodec.writePNG(width: w, height: h, pixels: dispPixels, bits: 8, markDerived: false)
        let analysisXML = Data("""
        <analysis>
          <image_size><x>\(w)</x><y>\(h)</y></image_size>
          <image>
            <file_name>sensor_raw.png</file_name>
            <black>5000</black><white>56000</white><gamma>1</gamma><invert>False</invert>
          </image>
        </analysis>
        """.utf8)
        let runXML = Data("<run><image><file>sensor_raw.png</file></image></run>".utf8)
        let infoXML = Data("<info><name>BlotRun01</name></info>".utf8)

        let fczBytes = buildSimpleZip([
            ("analysis.xml", analysisXML),
            ("run.xml", runXML),
            ("info.xml", infoXML),
            ("sensor_raw.png", sensorPNG),
            ("display.png", dispPNG),
            ("FCE_NoFilter_2026-12-25_09-00-00.png", noFilterPNG),
            ("preview.png", dispPNG),
        ])

        let loaded = try WBFileLoader.load(bytes: fczBytes, fileName: "Chemi.fcz")
        precondition(loaded.frames.count == 1)
        var frame = loaded.frames[0]
        precondition(!frame.isDerived, "True sensor FCZ must not be marked derived")
        precondition(frame.rawPixels == sensorPixels)
        precondition(frame.canExportDerivedFCZ)

        // First derivation: lo=8000, hi=45000, inv=true
        frame.lo = 8000
        frame.hi = 45000
        frame.displayInverted = true
        let derivedFCZ1 = try FCZCodec.deriveDisplayCopy(frame: frame)

        // Second derivation from derivedFCZ1: lo=12000, hi=40000, inv=false (tests derived.json vs derived (2).json ordering!)
        let loaded2 = try WBFileLoader.load(bytes: derivedFCZ1, fileName: "Chemi_MagicWB_DERIVED.fcz")
        var frame2 = loaded2.frames[0]
        precondition(frame2.isDerived == true)
        precondition(frame2.lo == 8000 && frame2.hi == 45000 && frame2.displayInverted == true)
        frame2.lo = 12000
        frame2.hi = 40000
        frame2.displayInverted = false
        let derivedFCZ2 = try FCZCodec.deriveDisplayCopy(frame: frame2)

        let reloaded2 = try FCZCodec.read(bytes: derivedFCZ2)
        precondition(reloaded2.count == 1 && reloaded2[0].isDerived == true)
        precondition(reloaded2[0].pixels == sensorPixels)
        precondition(reloaded2[0].calibration?.lo == 12000 && reloaded2[0].calibration?.hi == 40000 && reloaded2[0].calibration?.inv == false,
                     "Second-generation FCZ derivation must take precedence over first generation")

        let entries = try ZipArchive.unzip(derivedFCZ2, mode: .fcz)
        let origSensor = entries.first { $0.name == "sensor_raw.png" }
        let origNoFilter = entries.first { $0.name == "FCE_NoFilter_2026-12-25_09-00-00.png" }
        precondition(origSensor?.bytes == sensorPNG, "Original sensor PNG must remain byte-for-byte untouched")
        precondition(origNoFilter?.bytes == noFilterPNG, "NoFilter sensor PNG must remain byte-for-byte untouched")

        // Derived PNG packaged as FCZ sensor must preserve isDerived == true
        let derivedSensorPNG = try RasterCodec.writePNG(width: w, height: h, pixels: sensorPixels, bits: 16, markDerived: true)
        let fczWithDerivedPNG = buildSimpleZip([
            ("analysis.xml", analysisXML),
            ("run.xml", runXML),
            ("sensor_raw.png", derivedSensorPNG),
        ])
        let decDerivedSensor = try FCZCodec.read(bytes: fczWithDerivedPNG)
        precondition(decDerivedSensor[0].isDerived == true, "FCZ containing a Magic WB DERIVED PNG must stay isDerived == true")
    }

    // MARK: - 6. ZIP Security & Lossless Bundling

    static func testZipSecurityAndBundling() throws {
        let png = try RasterCodec.writePNG(width: 4, height: 4, pixels: [UInt16](repeating: 12345, count: 16), bits: 16)
        // Windows backslash + ./ prefix must unpack and bundle cleanly
        let winZip = buildSimpleZip([(".\\sub\\blot.png", png)])
        let res = try WBFileLoader.load(bytes: winZip, fileName: "win.zip")
        precondition(res.frames.count == 1)
        let bundled = try ZipArchive.bundleResults(sourceZip: winZip, additions: [ZipAddition(name: "out.png", bytes: png)])
        let entries = try ZipArchive.unzip(bundled, mode: .general)
        precondition(entries.count == 2)

        // Traversal path must be skipped / rejected when bundling
        let evilZip = buildSimpleZip([("../evil.png", png)])
        var threw = false
        do { _ = try ZipArchive.bundleResults(sourceZip: evilZip, additions: [ZipAddition(name: "a.png", bytes: png)]) } catch { threw = true }
        precondition(threw, "Traversal path must be rejected during bundling")

        // Corrupted CRC must be rejected on unzip
        var corruptZip = winZip
        corruptZip[14] ^= 0xFF // corrupt CRC in local header
        var crcFailed = false
        do { _ = try ZipArchive.unzip(corruptZip, mode: .general) } catch { crcFailed = true }
        precondition(crcFailed, "CRC corruption must be rejected")

        // Empty ZIP, directory-only ZIP, and text-only ZIP must NEVER crash (0 entries -> clean empty / error)
        let emptyZip = buildSimpleZip([])
        let emptyEntries = try ZipArchive.unzip(emptyZip, mode: .general)
        precondition(emptyEntries.isEmpty)
        var emptyRejected = false
        do { _ = try WBFileLoader.load(bytes: emptyZip, fileName: "empty.zip") } catch { emptyRejected = true }
        precondition(emptyRejected, "Empty ZIP must throw user-facing error instead of crashing")

        let textOnlyZip = buildSimpleZip([("notes.txt", Data("hello".utf8)), ("folder/", Data())])
        let textEntries = try ZipArchive.unzip(textOnlyZip, mode: .general)
        precondition(textEntries.isEmpty)
        var textRejected = false
        do { _ = try WBFileLoader.load(bytes: textOnlyZip, fileName: "notes.zip") } catch { textRejected = true }
        precondition(textRejected, "Non-image ZIP must throw user-facing error instead of crashing")
    }

    // MARK: - 7. Display LUT Pipeline Exact Order

    static func testDisplayPipelineOrder() throws {
        let cal = WBDisplayCalibration(lo: 0, hi: 65535, gamma: 2.0, inv: false, bg: 0, round: false, rounding: nil)
        let lut = WBDisplayEngine.grayMap(lo: 0, hi: 65535, inv: true, midtone: 35, calibration: cal, useCalibration: true)
        // For i = 32768 (~0.5):
        // 1. normalize = 0.5000076
        // 2. instrument gamma^2 = 0.2500076
        // 3. invert = 0.7499924
        // 4. midtone gamma 2^(-35/70) = 2^(-0.5) = 0.7071068 -> 0.75^0.7071 = 0.8159 -> ~53470
        let v = 32768.0 / 65535.0
        let expected = UInt16((65535.0 * pow(1.0 - pow(v, 2.0), pow(2.0, -35.0 / 70.0))).rounded())
        precondition(lut[32768] == expected, "Display LUT order mismatch: got \(lut[32768]), expected \(expected)")
    }

    // MARK: - 8. Legacy .magicwb v1/v2/v3 Handling & Merge Export

    static func testLegacyProjectsAndMergeExport() throws {
        let w = 8, h = 6
        let raw: [UInt16] = (0..<(w * h)).map { UInt16($0 * 1000) }
        let page = DecodedRasterPage(width: w, height: h, pixels: raw, bits: 16, label: "")
        var frame = WBFileLoader.makeFrame(
            page: page, displayName: "Actin.tif", sourceName: "Actin.tif",
            sourceURL: nil, sourceHash: nil, container: nil, archive: nil, channelIndex: 0
        )
        frame.lanes = [WBLane(x: 1, end: 4, name: "Ctrl", sample: "WT"), WBLane(x: 4, end: 7, name: "Drug", sample: "KO")]
        frame.marker = WBFileLoader.makeMarker(from: frame, targetWidth: w, targetHeight: h)

        // Normal v2 pack & unpack
        let projData = try WBProjectCodec.pack(frames: [frame])
        let loaded = try WBProjectCodec.unpack(bytes: projData, remainingDecodedBytes: 100_000_000)
        precondition(loaded.frames.count == 1)
        precondition(!loaded.mustSaveAsNewProject)
        precondition(loaded.frames[0].lanes.count == 2 && loaded.frames[0].lanes[0].name == "Ctrl")
        precondition(loaded.frames[0].marker != nil)

        // Legacy v2 with non-null local edits must warn + force Save As new project (never silent!)
        var obj = try JSONSerialization.jsonObject(with: projData) as! [String: Any]
        var framesArr = obj["frames"] as! [[String: Any]]
        framesArr[0]["edits"] = "AAAA"
        obj["frames"] = framesArr
        let legacyEditData = try JSONSerialization.data(withJSONObject: obj)
        let resLegacyEdit = try WBProjectCodec.unpack(bytes: legacyEditData, remainingDecodedBytes: 100_000_000)
        precondition(resLegacyEdit.skippedLocalEditsCount == 1)
        precondition(resLegacyEdit.mustSaveAsNewProject == true)
        precondition(!resLegacyEdit.warnings.isEmpty)

        // Legacy v3 mixed with simulation frame
        obj["version"] = 3
        framesArr.append(["kind": "simulation", "name": "OldDraw"])
        obj["frames"] = framesArr
        let legacyV3 = try JSONSerialization.data(withJSONObject: obj)
        let resV3 = try WBProjectCodec.unpack(bytes: legacyV3, remainingDecodedBytes: 100_000_000)
        precondition(resV3.frames.count == 1 && resV3.skippedSimulationCount == 1 && resV3.mustSaveAsNewProject)

        // Pure simulation v3 must reject
        obj["frames"] = [["kind": "simulation", "name": "OnlyDraw"]]
        let pureSim = try JSONSerialization.data(withJSONObject: obj)
        var simRejected = false
        do { _ = try WBProjectCodec.unpack(bytes: pureSim, remainingDecodedBytes: 100_000_000) } catch { simRejected = true }
        precondition(simRejected, "Pure simulation project must be rejected")

        // Legacy v1 project & non-string edits object must trigger non-silent warning + mustSaveAsNewProject
        var objV1 = try JSONSerialization.jsonObject(with: projData) as! [String: Any]
        objV1["version"] = 1
        objV1.removeValue(forKey: "sources")
        var fArrV1 = objV1["frames"] as! [[String: Any]]
        fArrV1[0]["edits"] = ["legacy": true]
        objV1["frames"] = fArrV1
        let v1Data = try JSONSerialization.data(withJSONObject: objV1)
        let resV1 = try WBProjectCodec.unpack(bytes: v1Data, remainingDecodedBytes: 100_000_000)
        precondition(resV1.skippedLocalEditsCount == 1 && resV1.mustSaveAsNewProject)

        // TIFF Marker premultiplied alpha test (0%, 50%, 100% white marker over black blot)
        let blackPage = DecodedRasterPage(width: 4, height: 4, pixels: [UInt16](repeating: 0, count: 16), bits: 16, label: "")
        var blackFrame = WBFileLoader.makeFrame(
            page: blackPage, displayName: "Black.tif", sourceName: "Black.tif",
            sourceURL: nil, sourceHash: nil, container: nil, archive: nil, channelIndex: 0
        )
        blackFrame.lo = 0; blackFrame.hi = 65_535
        let whiteMarkerPixels = [UInt16](repeating: 65_535, count: 16)
        for (alphaPct, expectedRange) in [(0.0, 0...0), (50.0, 30000...35500), (100.0, 65000...65535)] {
            blackFrame.marker = WBMarker(
                name: "White.png", sourceName: "White.png", width: 4, height: 4, bits: 16,
                rawPixels: whiteMarkerPixels, lo: 0, hi: 65_535, inv: false, midtone: 0,
                calibration: nil, useCalibration: false, x: 0, y: 0, scale: 1.0,
                alpha: alphaPct, show: true, isDerived: false, sourceHash: nil
            )
            var tOpts = WBExportOptions()
            tOpts.isMerge = true
            tOpts.format = .tiff16
            tOpts.includeMarker = true
            tOpts.includeLaneBoxes = false
            tOpts.includeLaneLabels = false
            let (_, mergedTIFF) = try WBExporter.encodeSingle(frame: blackFrame, options: tOpts)
            let decM = try RasterCodec.decodeTIFF(mergedTIFF)[0]
            precondition(decM.isDerived == true)
            let centerVal = Int(decM.pixels[5])
            precondition(expectedRange.contains(centerVal), "TIFF marker alpha \(alphaPct)% got \(centerVal), expected \(expectedRange)")
        }

        // Merge PNG + Save Copy verification
        var mergeOpts = WBExportOptions()
        mergeOpts.isMerge = true
        mergeOpts.format = .png
        let (_, mergePNG) = try WBExporter.encodeSingle(frame: frame, options: mergeOpts)
        let decMerge = try RasterCodec.decodePNG(mergePNG)
        precondition(decMerge.isDerived && decMerge.width == w && decMerge.height > h)

        let copyTIFF = try WBExporter.encodeSaveCopy(frame: frame)
        let decCopy = try RasterCodec.decodeTIFF(copyTIFF)
        precondition(decCopy[0].isDerived && decCopy[0].width == w && decCopy[0].height == h && decCopy[0].bits == 16)
    }

    // MARK: - Helper: Minimal Uncompressed ZIP Builder for Synthetic Tests

    static func buildSimpleZip(_ items: [(String, Data)]) -> Data {
        var locals = Data()
        var central = Data()
        for (name, body) in items {
            let nameBytes = Data(name.utf8)
            let crc = ZlibCodec.crc32(body)
            let localOffset = locals.count
            locals.appendUInt32LE(0x0403_4B50)
            locals.appendUInt16LE(20)
            locals.appendUInt16LE(0x0800)
            locals.appendUInt16LE(0)
            locals.appendUInt16LE(0)
            locals.appendUInt16LE(0)
            locals.appendUInt32LE(crc)
            locals.appendUInt32LE(UInt32(body.count))
            locals.appendUInt32LE(UInt32(body.count))
            locals.appendUInt16LE(UInt16(nameBytes.count))
            locals.appendUInt16LE(0)
            locals.append(nameBytes)
            locals.append(body)

            central.appendUInt32LE(0x0201_4B50)
            central.appendUInt16LE(20)
            central.appendUInt16LE(20)
            central.appendUInt16LE(0x0800)
            central.appendUInt16LE(0)
            central.appendUInt16LE(0)
            central.appendUInt16LE(0)
            central.appendUInt32LE(crc)
            central.appendUInt32LE(UInt32(body.count))
            central.appendUInt32LE(UInt32(body.count))
            central.appendUInt16LE(UInt16(nameBytes.count))
            central.appendUInt16LE(0)
            central.appendUInt16LE(0)
            central.appendUInt16LE(0)
            central.appendUInt16LE(0)
            central.appendUInt32LE(0)
            central.appendUInt32LE(UInt32(localOffset))
            central.append(nameBytes)
        }
        var out = Data()
        out.append(locals)
        out.append(central)
        out.appendUInt32LE(0x0605_4B50)
        out.appendUInt16LE(0)
        out.appendUInt16LE(0)
        out.appendUInt16LE(UInt16(items.count))
        out.appendUInt16LE(UInt16(items.count))
        out.appendUInt32LE(UInt32(central.count))
        out.appendUInt32LE(UInt32(locals.count))
        out.appendUInt16LE(0)
        return out
    }
}
