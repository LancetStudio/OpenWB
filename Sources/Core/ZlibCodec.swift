import CryptoKit
import Foundation
import zlib

enum WBError: LocalizedError, Sendable {
    case invalidData(String)
    case unsupported(String)
    case limitExceeded(String)
    case verificationFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidData(let m), .unsupported(let m), .limitExceeded(let m), .verificationFailed(let m):
            return m
        }
    }
}

enum ZlibCodec {
    static let maxBlockBytes = 256 * 1024 * 1024

    static func crc32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            var acc = zlib.crc32(0, nil, 0)
            var offset = 0
            let total = raw.count
            while offset < total {
                let chunk = min(total - offset, 64 * 1024 * 1024)
                acc = zlib.crc32(acc, ptr.advanced(by: offset), uInt(chunk))
                offset += chunk
            }
            return UInt32(truncatingIfNeeded: acc)
        }
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ pixels: [UInt16]) -> String {
        var hasher = SHA256()
        pixels.withUnsafeBytes { raw in
            hasher.update(bufferPointer: raw)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Streaming inflate with hard output size limit.
    /// - Parameters:
    ///   - input: Compressed bytes (may be a slice of a larger Data).
    ///   - expectedSize: Exact decompressed byte count expected (for ZIP/PNG/TIFF) or nil for bounded upper cap.
    ///   - maxOutputSize: Upper bound to guard against decompression bombs.
    ///   - rawDeflate: `true` for ZIP raw DEFLATE (`-MAX_WBITS`), `false` for zlib-wrapped PNG/TIFF (`MAX_WBITS`).
    static func inflate(
        _ input: Data,
        expectedSize: Int? = nil,
        maxOutputSize: Int = maxBlockBytes,
        rawDeflate: Bool
    ) throws -> Data {
        let cap = min(expectedSize ?? maxOutputSize, maxOutputSize)
        guard cap >= 0 else { throw WBError.limitExceeded(L10n.tr("解压尺寸无效。")) }
        if cap == 0 {
            if input.isEmpty { return Data() }
        }

        var stream = z_stream()
        let windowBits: Int32 = rawDeflate ? -MAX_WBITS : MAX_WBITS
        let initStatus = inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw WBError.invalidData(L10n.tr("无法初始化压缩流解码器。"))
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        output.reserveCapacity(min(cap, min(expectedSize ?? max(input.count * 4, 4096), 16 * 1024 * 1024)))

        let chunkSize = 65_536
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        try input.withUnsafeBytes { rawIn in
            guard let baseIn = rawIn.bindMemory(to: Bytef.self).baseAddress else {
                if expectedSize == 0 { return }
                throw WBError.invalidData(L10n.tr("压缩数据为空。"))
            }
            var inOffset = 0
            let totalIn = rawIn.count

            while true {
                if stream.avail_in == 0 && inOffset < totalIn {
                    let feed = min(totalIn - inOffset, 65_536)
                    stream.next_in = UnsafeMutablePointer(mutating: baseIn.advanced(by: inOffset))
                    stream.avail_in = uInt(feed)
                    inOffset += feed
                }

                let status: Int32 = buffer.withUnsafeMutableBufferPointer { buf in
                    stream.next_out = buf.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    let ret = zlib.inflate(&stream, Z_NO_FLUSH)
                    let produced = chunkSize - Int(stream.avail_out)
                    if produced > 0 {
                        if output.count + produced > cap {
                            return Z_BUF_ERROR - 100
                        }
                        output.append(buf.baseAddress!, count: produced)
                    }
                    return ret
                }

                if status == Z_BUF_ERROR - 100 {
                    throw WBError.limitExceeded(L10n.tr("解压数据超过预期长度上限。"))
                }
                if status == Z_STREAM_END {
                    break
                }
                if status == Z_OK {
                    continue
                }
                if status == Z_BUF_ERROR && inOffset < totalIn {
                    continue
                }
                throw WBError.invalidData(L10n.tr("压缩数据损坏或校验失败。"))
            }
        }

        if let expectedSize, output.count != expectedSize {
            throw WBError.invalidData(L10n.tr("解压后的图像或文件长度与声明不符。"))
        }
        return output
    }

    /// Zlib-wrapped or raw-DEFLATE compression.
    static func deflate(_ input: Data, rawDeflate: Bool, level: Int32 = Z_DEFAULT_COMPRESSION) throws -> Data {
        var stream = z_stream()
        let windowBits: Int32 = rawDeflate ? -MAX_WBITS : MAX_WBITS
        let initStatus = deflateInit2_(
            &stream,
            level,
            Z_DEFLATED,
            windowBits,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw WBError.invalidData(L10n.tr("无法初始化压缩编码器。"))
        }
        defer { deflateEnd(&stream) }

        var output = Data()
        output.reserveCapacity(max(64, input.count / 2))
        let chunkSize = 65_536
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        try input.withUnsafeBytes { rawIn in
            let baseIn = rawIn.bindMemory(to: Bytef.self).baseAddress
            var inOffset = 0
            let totalIn = rawIn.count

            while true {
                if stream.avail_in == 0 && inOffset < totalIn, let baseIn {
                    let feed = min(totalIn - inOffset, 65_536)
                    stream.next_in = UnsafeMutablePointer(mutating: baseIn.advanced(by: inOffset))
                    stream.avail_in = uInt(feed)
                    inOffset += feed
                }
                let flush = (inOffset >= totalIn && stream.avail_in == 0) ? Z_FINISH : Z_NO_FLUSH
                let status: Int32 = buffer.withUnsafeMutableBufferPointer { buf in
                    stream.next_out = buf.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    let ret = zlib.deflate(&stream, flush)
                    let produced = chunkSize - Int(stream.avail_out)
                    if produced > 0 {
                        output.append(buf.baseAddress!, count: produced)
                    }
                    return ret
                }
                if status == Z_STREAM_END {
                    break
                }
                if status != Z_OK && status != Z_BUF_ERROR {
                    throw WBError.invalidData(L10n.tr("数据压缩失败。"))
                }
            }
        }
        return output
    }
}

// MARK: - Little / Big Endian Safe Readers

extension Data {
    @inline(__always)
    func readUInt16LE(at offset: Int) -> UInt16 {
        let b0 = UInt16(self[startIndex + offset])
        let b1 = UInt16(self[startIndex + offset + 1])
        return b0 | (b1 << 8)
    }

    @inline(__always)
    func readUInt16BE(at offset: Int) -> UInt16 {
        let b0 = UInt16(self[startIndex + offset])
        let b1 = UInt16(self[startIndex + offset + 1])
        return (b0 << 8) | b1
    }

    @inline(__always)
    func readUInt32LE(at offset: Int) -> UInt32 {
        let b0 = UInt32(self[startIndex + offset])
        let b1 = UInt32(self[startIndex + offset + 1])
        let b2 = UInt32(self[startIndex + offset + 2])
        let b3 = UInt32(self[startIndex + offset + 3])
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    @inline(__always)
    func readUInt32BE(at offset: Int) -> UInt32 {
        let b0 = UInt32(self[startIndex + offset])
        let b1 = UInt32(self[startIndex + offset + 1])
        let b2 = UInt32(self[startIndex + offset + 2])
        let b3 = UInt32(self[startIndex + offset + 3])
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    mutating func appendUInt16LE(_ v: UInt16) {
        append(UInt8(v & 0xFF))
        append(UInt8((v >> 8) & 0xFF))
    }

    mutating func appendUInt32LE(_ v: UInt32) {
        append(UInt8(v & 0xFF))
        append(UInt8((v >> 8) & 0xFF))
        append(UInt8((v >> 16) & 0xFF))
        append(UInt8((v >> 24) & 0xFF))
    }

    mutating func appendUInt32BE(_ v: UInt32) {
        append(UInt8((v >> 24) & 0xFF))
        append(UInt8((v >> 16) & 0xFF))
        append(UInt8((v >> 8) & 0xFF))
        append(UInt8(v & 0xFF))
    }

    mutating func writeUInt16LE(_ v: UInt16, at offset: Int) {
        let idx = startIndex + offset
        self[idx] = UInt8(v & 0xFF)
        self[idx + 1] = UInt8((v >> 8) & 0xFF)
    }

    mutating func writeUInt32LE(_ v: UInt32, at offset: Int) {
        let idx = startIndex + offset
        self[idx] = UInt8(v & 0xFF)
        self[idx + 1] = UInt8((v >> 8) & 0xFF)
        self[idx + 2] = UInt8((v >> 16) & 0xFF)
        self[idx + 3] = UInt8((v >> 24) & 0xFF)
    }
}
