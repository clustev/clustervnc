import CommonCrypto
import Foundation
import zlib

public struct RFBRemoteFile: Sendable, Equatable, Identifiable {
    public let name: String
    public let size: UInt64
    public let modificationTimeMilliseconds: UInt64
    public let flags: UInt16

    public init(name: String, size: UInt64, modificationTimeMilliseconds: UInt64, flags: UInt16) {
        self.name = name
        self.size = size
        self.modificationTimeMilliseconds = modificationTimeMilliseconds
        self.flags = flags
    }

    public var id: String { name }
    public var isDirectory: Bool { flags & 1 != 0 }
    public var isExecutable: Bool { flags & 2 != 0 }
}

public enum RFBFileTransferDigest {
    /// Hashes a file or its first `byteCount` bytes using the MD5 operation
    /// defined by the TightVNC 2.x file-transfer extension.
    public static func md5(fileAt url: URL, byteCount: UInt64? = nil) throws -> Data {
        var context = CC_MD5_CTX()
        guard CC_MD5_Init(&context) == 1 else { throw RFBError.protocolViolation("MD5 initialization failed") }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var remaining = byteCount
        while remaining == nil || remaining! > 0 {
            let maximum = Int(min(1 << 20, remaining ?? UInt64(1 << 20)))
            guard let block = try handle.read(upToCount: maximum), !block.isEmpty else { break }
            let status = block.withUnsafeBytes { bytes in
                CC_MD5_Update(&context, bytes.baseAddress, CC_LONG(bytes.count))
            }
            guard status == 1 else { throw RFBError.protocolViolation("MD5 update failed") }
            if let value = remaining { remaining = value - UInt64(block.count) }
        }
        if let remaining, remaining > 0 { throw RFBError.protocolViolation("file is shorter than requested MD5 range") }
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        guard CC_MD5_Final(&digest, &context) == 1 else { throw RFBError.protocolViolation("MD5 finalization failed") }
        return Data(digest)
    }
}

public enum RFBFileTransferReply: Sendable, Equatable {
    case compressionSupported(Bool)
    case fileList([RFBRemoteFile])
    case md5(Data)
    case uploadStarted
    case uploadChunkAccepted
    case uploadFinished
    case downloadStarted
    case downloadData(Data)
    case downloadFinished(flags: UInt8, modificationTimeMilliseconds: UInt64)
    case directoryCreated
    case itemRemoved
    case itemRenamed
    case directorySize(UInt64)
    case failed(String)
}

public enum RFBFileTransferRequest: Sendable {
    case compressionSupport
    case list(path: String, compressionLevel: UInt8 = 0)
    case md5(path: String, offset: UInt64, length: UInt64)
    case downloadStart(path: String, offset: UInt64 = 0)
    case downloadData(maximumBytes: UInt32, compressionLevel: UInt8 = 0)
    case uploadStart(path: String, overwrite: Bool, offset: UInt64 = 0)
    case uploadData(Data, compressionLevel: UInt8 = 0)
    case uploadEnd(flags: UInt16, modificationTimeMilliseconds: UInt64)
    case createDirectory(path: String)
    case remove(path: String)
    case rename(from: String, to: String)
    case directorySize(path: String)

    func encoded(using deflater: FileTransferDeflater? = nil) throws -> Data {
        var writer = FTWriter()
        switch self {
        case .compressionSupport:
            writer.u32(0xFC000100)
        case .list(let path, let level):
            writer.u32(0xFC000102); writer.u8(level); try writer.string(path)
        case .md5(let path, let offset, let length):
            writer.u32(0xFC000104); try writer.string(path); writer.u64(offset); writer.u64(length)
        case .downloadStart(let path, let offset):
            writer.u32(0xFC00010C); try writer.string(path); writer.u64(offset)
        case .downloadData(let maximumBytes, let level):
            writer.u32(0xFC00010E); writer.u8(level); writer.u32(maximumBytes)
        case .uploadStart(let path, let overwrite, let offset):
            writer.u32(0xFC000106); try writer.string(path); writer.u8(overwrite ? 1 : 0); writer.u64(offset)
        case .uploadData(let data, let level):
            guard data.count <= Int(UInt32.max) else { throw RFBError.protocolViolation("file transfer chunk is too large") }
            guard level <= 9 else { throw RFBError.protocolViolation("invalid upload compression level \(level)") }
            let payload: Data
            if level == 0 {
                payload = data
            } else {
                guard let deflater else { throw RFBError.protocolViolation("upload compression is unavailable") }
                payload = try deflater.deflate(data)
            }
            writer.u32(0xFC000108); writer.u8(level); writer.u32(UInt32(payload.count)); writer.u32(UInt32(data.count)); writer.append(payload)
        case .uploadEnd(let flags, let time):
            writer.u32(0xFC00010A); writer.u16(flags); writer.u64(time)
        case .createDirectory(let path):
            writer.u32(0xFC000111); try writer.string(path)
        case .remove(let path):
            writer.u32(0xFC000113); try writer.string(path)
        case .rename(let from, let to):
            writer.u32(0xFC000115); try writer.string(from); try writer.string(to)
        case .directorySize(let path):
            writer.u32(0xFC000117); try writer.string(path)
        }
        return writer.data
    }
}

/// A stateful zlib stream matching TightVNC's per-session upload inflater.
/// Calls are serialized by RFBClient's shared state lock.
final class FileTransferDeflater: @unchecked Sendable {
    private let stream: UnsafeMutablePointer<z_stream>

    init(level: Int32 = Z_DEFAULT_COMPRESSION) throws {
        stream = .allocate(capacity: 1)
        stream.initialize(to: z_stream())
        let status = deflateInit_(stream, level, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else {
            stream.deinitialize(count: 1); stream.deallocate()
            throw RFBError.protocolViolation("file transfer deflateInit \(status)")
        }
    }

    deinit {
        deflateEnd(stream)
        stream.deallocate()
    }

    func deflate(_ input: Data) throws -> Data {
        guard input.count <= Int(UInt32.max) else { throw RFBError.protocolViolation("file transfer chunk is too large") }
        let capacity = input.count + input.count / 100 + 1024
        var output = [UInt8](repeating: 0, count: capacity)
        let result = input.withUnsafeBytes { source -> (Int32, Int) in
            stream.pointee.next_in = UnsafeMutablePointer(mutating: source.baseAddress?.assumingMemoryBound(to: Bytef.self))
            stream.pointee.avail_in = uInt(input.count)
            return output.withUnsafeMutableBytes { destination in
                stream.pointee.next_out = destination.baseAddress?.assumingMemoryBound(to: Bytef.self)
                stream.pointee.avail_out = uInt(capacity)
                let status = zlib.deflate(stream, Z_SYNC_FLUSH)
                return (status, capacity - Int(stream.pointee.avail_out))
            }
        }
        guard result.0 == Z_OK, stream.pointee.avail_in == 0 else {
            throw RFBError.protocolViolation("invalid compressed TightVNC upload block")
        }
        return Data(output.prefix(result.1))
    }
}

struct FileTransferDecoder {
    private let reader: Reader
    private let inflater: FileTransferInflater

    init(reader: Reader, inflater: FileTransferInflater) {
        self.reader = reader
        self.inflater = inflater
    }

    func readReply(_ code: UInt32) async throws -> RFBFileTransferReply {
        switch code {
        case 0xFC000101:
            return .compressionSupported(try await reader.readU8() == 1)
        case 0xFC000103:
            let block = try await compressedBlock()
            var input = FTReader(data: block)
            let count = try input.u32()
            guard count <= 1_000_000 else { throw RFBError.protocolViolation("file list count \(count)") }
            var files: [RFBRemoteFile] = []
            files.reserveCapacity(Int(count))
            // TightVNC stores each entry as size, modification time, flags, name.
            for _ in 0..<count {
                let size = try input.u64()
                let modified = try input.u64()
                let flags = try input.u16()
                let name = try input.string()
                guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
                    throw RFBError.protocolViolation("invalid remote file name")
                }
                files.append(RFBRemoteFile(name: name, size: size, modificationTimeMilliseconds: modified, flags: flags))
            }
            guard input.isAtEnd else { throw RFBError.protocolViolation("trailing bytes in file list") }
            return .fileList(files)
        case 0xFC000105:
            return .md5(try await reader.readData(16))
        case 0xFC000107: return .uploadStarted
        case 0xFC000109: return .uploadChunkAccepted
        case 0xFC00010B: return .uploadFinished
        case 0xFC00010D: return .downloadStarted
        case 0xFC00010F: return .downloadData(try await compressedBlock())
        case 0xFC000110:
            let flags = try await reader.readU8()
            let modified = try await reader.readU64()
            return .downloadFinished(flags: flags, modificationTimeMilliseconds: modified)
        case 0xFC000112: return .directoryCreated
        case 0xFC000114: return .itemRemoved
        case 0xFC000116: return .itemRenamed
        case 0xFC000118: return .directorySize(try await reader.readU64())
        case 0xFC000119:
            let count = try await reader.readU32()
            guard count <= 1 << 20 else { throw RFBError.protocolViolation("file transfer error text is too long") }
            return .failed(try decodeFTString(await reader.readData(Int(count))))
        default:
            throw RFBError.protocolViolation(String(format: "unknown TightVNC file transfer reply 0x%08x", code))
        }
    }

    private func compressedBlock() async throws -> Data {
        let level = try await reader.readU8()
        guard level <= 9 else { throw RFBError.protocolViolation("invalid file transfer compression level \(level)") }
        let compressedSize = try await reader.readU32()
        let uncompressedSize = try await reader.readU32()
        guard compressedSize <= 64 << 20, uncompressedSize <= 128 << 20 else {
            throw RFBError.protocolViolation("TightVNC file transfer block is too large")
        }
        let bytes = try await reader.readData(Int(compressedSize))
        if level == 0 {
            guard compressedSize == uncompressedSize else { throw RFBError.protocolViolation("invalid uncompressed file transfer block") }
            return bytes
        }
        return try inflater.inflate(bytes, expected: Int(uncompressedSize))
    }
}

final class FileTransferInflater {
    private let stream: UnsafeMutablePointer<z_stream>

    init() throws {
        stream = .allocate(capacity: 1)
        stream.initialize(to: z_stream())
        let status = inflateInit_(stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else {
            stream.deinitialize(count: 1); stream.deallocate()
            throw RFBError.protocolViolation("file transfer inflateInit \(status)")
        }
    }

    deinit {
        inflateEnd(stream)
        stream.deallocate()
    }

    func inflate(_ input: Data, expected: Int) throws -> Data {
        guard expected >= 0, expected < Int.max else { throw RFBError.protocolViolation("invalid decompressed file transfer size") }
        // Keep one sentinel byte so a block that expands beyond its declared
        // size is rejected rather than silently truncating the zlib stream.
        var output = [UInt8](repeating: 0, count: expected + 1)
        let result = input.withUnsafeBytes { source -> (Int32, Int) in
            stream.pointee.next_in = UnsafeMutablePointer(mutating: source.baseAddress?.assumingMemoryBound(to: Bytef.self))
            stream.pointee.avail_in = uInt(input.count)
            return output.withUnsafeMutableBytes { destination in
                stream.pointee.next_out = destination.baseAddress?.assumingMemoryBound(to: Bytef.self)
                stream.pointee.avail_out = uInt(expected + 1)
                let status = zlib.inflate(stream, Z_SYNC_FLUSH)
                return (status, expected + 1 - Int(stream.pointee.avail_out))
            }
        }
        guard (result.0 == Z_OK || result.0 == Z_STREAM_END || result.0 == Z_BUF_ERROR),
              result.1 == expected, stream.pointee.avail_in == 0 else {
            throw RFBError.protocolViolation("invalid compressed TightVNC file transfer block")
        }
        return Data(output.prefix(expected))
    }
}

private struct FTWriter {
    var data = Data()
    mutating func u8(_ value: UInt8) { data.append(value) }
    mutating func u16(_ value: UInt16) { u8(UInt8(truncatingIfNeeded: value >> 8)); u8(UInt8(truncatingIfNeeded: value)) }
    mutating func u32(_ value: UInt32) { u16(UInt16(truncatingIfNeeded: value >> 16)); u16(UInt16(truncatingIfNeeded: value)) }
    mutating func u64(_ value: UInt64) { u32(UInt32(truncatingIfNeeded: value >> 32)); u32(UInt32(truncatingIfNeeded: value)) }
    mutating func append(_ bytes: Data) { data.append(bytes) }
    mutating func string(_ string: String) throws {
        guard !string.utf8.contains(0) else { throw RFBError.protocolViolation("file transfer path contains a NUL byte") }
        let bytes = Data(string.utf8)
        guard bytes.count <= Int(UInt32.max) else { throw RFBError.protocolViolation("file transfer path is too long") }
        u32(UInt32(bytes.count)); append(bytes)
    }
}

private struct FTReader {
    let data: Data
    private(set) var offset = 0
    var isAtEnd: Bool { offset == data.count }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= data.count - offset else { throw RFBError.protocolViolation("truncated file transfer response") }
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }
    mutating func u8() throws -> UInt8 { try take(1)[0] }
    mutating func u16() throws -> UInt16 {
        let high = try u8()
        let low = try u8()
        return UInt16(high) << 8 | UInt16(low)
    }
    mutating func u32() throws -> UInt32 {
        let high = try u16()
        let low = try u16()
        return UInt32(high) << 16 | UInt32(low)
    }
    mutating func u64() throws -> UInt64 {
        let high = try u32()
        let low = try u32()
        return UInt64(high) << 32 | UInt64(low)
    }
    mutating func string() throws -> String {
        let length = try u32()
        guard length <= 1 << 20 else { throw RFBError.protocolViolation("file transfer file name is too long") }
        return try decodeFTString(take(Int(length)))
    }
}

// TightVNC's writeUTF8 may include a terminating C NUL in the length.
// It is framing, not part of a filename; embedded NULs are invalid.
private func decodeFTString(_ data: Data) throws -> String {
    var bytes = data
    if bytes.last == 0 { bytes.removeLast() }
    guard !bytes.contains(0), let value = String(data: bytes, encoding: .utf8) else {
        throw RFBError.protocolViolation("invalid TightVNC UTF-8 string")
    }
    return value
}
