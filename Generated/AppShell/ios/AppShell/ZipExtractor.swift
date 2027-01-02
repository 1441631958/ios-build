import Compression
import Foundation

enum ZipError: LocalizedError {
    case invalidArchive
    case unsupportedCompression(UInt16)
    case pathTraversal(String)
    case decompressionFailed

    var errorDescription: String? {
        switch self {
        case .invalidArchive: return "热更新包格式无效"
        case .unsupportedCompression(let m): return "不支持的压缩方式：\(m)"
        case .pathTraversal(let p): return "非法热更包路径：\(p)"
        case .decompressionFailed: return "热更包解压失败"
        }
    }
}

/// 零第三方依赖的安全 ZIP 解压器（使用 iOS 原生 Compression 框架支持 Stored / Deflate）。
enum ZipExtractor {
    static func extract(zipURL: URL, to destinationDir: URL) throws {
        let data = try Data(contentsOf: zipURL)
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 22 else { throw ZipError.invalidArchive }

        // 查找 End of Central Directory (0x06054b50)
        var eocdOffset = -1
        let minOffset = max(0, count - 65557)
        var i = count - 22
        while i >= minOffset {
            if readUInt32(bytes, i) == 0x06054b50 {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard eocdOffset >= 0 else { throw ZipError.invalidArchive }

        let totalEntries = Int(readUInt16(bytes, eocdOffset + 10))
        let cdOffset = Int(readUInt32(bytes, eocdOffset + 16))
        guard cdOffset >= 0, cdOffset < count else { throw ZipError.invalidArchive }

        let fm = FileManager.default
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        let canonicalRoot = destinationDir.standardizedFileURL.path

        var cursor = cdOffset
        for _ in 0..<totalEntries {
            guard cursor + 46 <= count, readUInt32(bytes, cursor) == 0x02014b50 else {
                throw ZipError.invalidArchive
            }
            let method = readUInt16(bytes, cursor + 10)
            let compressedSize = Int(readUInt32(bytes, cursor + 20))
            let uncompressedSize = Int(readUInt32(bytes, cursor + 24))
            let nameLen = Int(readUInt16(bytes, cursor + 28))
            let extraLen = Int(readUInt16(bytes, cursor + 30))
            let commentLen = Int(readUInt16(bytes, cursor + 32))
            let localHeaderOffset = Int(readUInt32(bytes, cursor + 42))

            let nameStart = cursor + 46
            guard nameStart + nameLen <= count else { throw ZipError.invalidArchive }
            let rawName = String(bytes: bytes[nameStart..<(nameStart + nameLen)], encoding: .utf8) ?? ""
            cursor = nameStart + nameLen + extraLen + commentLen

            let cleanName = rawName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if cleanName.isEmpty || cleanName.hasPrefix("__MACOSX") { continue }

            let outURL = destinationDir.appendingPathComponent(cleanName).standardizedFileURL
            if !outURL.path.hasPrefix(canonicalRoot + "/") && outURL.path != canonicalRoot {
                throw ZipError.pathTraversal(rawName)
            }

            if rawName.hasSuffix("/") {
                try fm.createDirectory(at: outURL, withIntermediateDirectories: true)
                continue
            }

            guard localHeaderOffset + 30 <= count, readUInt32(bytes, localHeaderOffset) == 0x04034b50 else {
                throw ZipError.invalidArchive
            }
            let localNameLen = Int(readUInt16(bytes, localHeaderOffset + 26))
            let localExtraLen = Int(readUInt16(bytes, localHeaderOffset + 28))
            let dataStart = localHeaderOffset + 30 + localNameLen + localExtraLen
            let dataEnd = dataStart + compressedSize
            guard dataStart >= 0, dataEnd <= count else { throw ZipError.invalidArchive }

            let payload: Data
            if method == 0 {
                payload = Data(bytes[dataStart..<dataEnd])
            } else if method == 8 {
                let compressed = Data(bytes[dataStart..<dataEnd])
                payload = try inflateRaw(compressed, expectedSize: uncompressedSize)
            } else {
                throw ZipError.unsupportedCompression(method)
            }

            try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: outURL, options: .atomic)
        }
    }

    private static func inflateRaw(_ data: Data, expectedSize: Int) throws -> Data {
        if expectedSize == 0 { return Data() }
        let capacity = max(expectedSize, 64 * 1024)
        var dst = Data(count: capacity)
        let decodedSize = data.withUnsafeBytes { srcPtr -> Int in
            guard let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return dst.withUnsafeMutableBytes { dstPtr -> Int in
                guard let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstBase,
                    capacity,
                    srcBase,
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedSize > 0 else { throw ZipError.decompressionFailed }
        dst.count = decodedSize
        return dst
    }

    private static func readUInt16(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }

    private static func readUInt32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }
}
