import Foundation

protocol RectDecoder: AnyObject {
    func decode(_ rect: RFBRect, from reader: Reader, into framebuffer: RFBFramebuffer) async throws
}

final class RawDecoder: RectDecoder {
    func decode(_ rect: RFBRect, from reader: Reader, into framebuffer: RFBFramebuffer) async throws {
        let rowBytes = rect.width * reader.pixelFormat.bytesPerPixel
        let rowsPerRead = max(1, (256 << 10) / max(rowBytes, 1))
        var y = 0
        while y < rect.height {
            let rows = min(rowsPerRead, rect.height - y)
            try await reader.need(rows * rowBytes)
            for r in 0..<rows {
                reader.copyPixels(rect.width, into: framebuffer.row(rect.y + y + r, x: rect.x))
            }
            y += rows
        }
    }
}

final class CopyRectDecoder: RectDecoder {
    func decode(_ rect: RFBRect, from reader: Reader, into framebuffer: RFBFramebuffer) async throws {
        try await reader.need(4)
        let source = RFBRect(x: Int(reader.u16()), y: Int(reader.u16()), width: rect.width, height: rect.height)
        guard source.x + source.width <= framebuffer.width, source.y + source.height <= framebuffer.height else {
            throw RFBError.protocolViolation("copyrect source \(source) outside framebuffer")
        }
        framebuffer.copy(from: source, toX: rect.x, y: rect.y)
    }
}

final class RREDecoder: RectDecoder {
    private let compactCoordinates: Bool

    init(compactCoordinates: Bool = false) {
        self.compactCoordinates = compactCoordinates
    }

    func decode(_ rect: RFBRect, from reader: Reader, into framebuffer: RFBFramebuffer) async throws {
        let count = Int(try await reader.readU32())
        let area = rect.width * rect.height
        guard count <= area else { throw RFBError.protocolViolation("RRE subrectangle count \(count) exceeds rectangle area") }
        let coordinateBytes = compactCoordinates ? 4 : 8
        let bytesPerPixel = reader.pixelFormat.bytesPerPixel
        let bytesPerSubrect = bytesPerPixel + coordinateBytes
        guard count <= (Int.max - 4) / bytesPerSubrect else { throw RFBError.protocolViolation("RRE subrectangle count overflows") }
        try await reader.need(bytesPerPixel + count * bytesPerSubrect)
        framebuffer.fill(rect, reader.pixel())
        for _ in 0..<count {
            let pixel = reader.pixel()
            let x = compactCoordinates ? Int(reader.u8()) : Int(reader.u16())
            let y = compactCoordinates ? Int(reader.u8()) : Int(reader.u16())
            let width = compactCoordinates ? Int(reader.u8()) : Int(reader.u16())
            let height = compactCoordinates ? Int(reader.u8()) : Int(reader.u16())
            guard width > 0, height > 0, x + width <= rect.width, y + height <= rect.height else {
                throw RFBError.protocolViolation("RRE subrectangle outside update rectangle")
            }
            framebuffer.fill(RFBRect(x: rect.x + x, y: rect.y + y, width: width, height: height), pixel)
        }
    }
}

final class ZlibDecoder: RectDecoder {
    private let inflater: Inflater
    private var scratch = Scratch()

    init() throws {
        inflater = try Inflater()
    }

    func decode(_ rect: RFBRect, from reader: Reader, into framebuffer: RFBFramebuffer) async throws {
        let length = Int(try await reader.readU32())
        guard length <= 64 << 20 else { throw RFBError.protocolViolation("zlib rectangle payload exceeds 64 MiB") }
        let bytesPerPixel = reader.pixelFormat.bytesPerPixel
        let (rowBytes, rowOverflow) = rect.width.multipliedReportingOverflow(by: bytesPerPixel)
        let (expected, imageOverflow) = rowBytes.multipliedReportingOverflow(by: rect.height)
        guard !rowOverflow, !imageOverflow else { throw RFBError.protocolViolation("zlib rectangle dimensions overflow") }
        try await reader.need(length)
        let produced = try inflater.inflate(reader.bytes(length), into: &scratch, exact: expected, limit: expected)
        for row in 0..<rect.height {
            let destination = framebuffer.row(rect.y + row, x: rect.x)
            for column in 0..<rect.width {
                destination[column] = reader.pixelFormat.decodeWirePixel(scratch.base + row * rowBytes + column * bytesPerPixel)
            }
        }
        guard produced == expected else { throw RFBError.protocolViolation("zlib rectangle pixel count mismatch") }
    }
}

final class HextileDecoder: RectDecoder {
    private static let raw: UInt8 = 1
    private static let backgroundSpecified: UInt8 = 2
    private static let foregroundSpecified: UInt8 = 4
    private static let anySubrects: UInt8 = 8
    private static let subrectsColoured: UInt8 = 16

    func decode(_ rect: RFBRect, from reader: Reader, into framebuffer: RFBFramebuffer) async throws {
        var background: UInt32 = 0
        var foreground: UInt32 = 0
        for ty in stride(from: 0, to: rect.height, by: 16) {
            for tx in stride(from: 0, to: rect.width, by: 16) {
                let tile = RFBRect(x: rect.x + tx, y: rect.y + ty, width: min(16, rect.width - tx), height: min(16, rect.height - ty))
                let flags = try await reader.readU8()
                if flags & Self.raw != 0 {
                    let bytesPerPixel = reader.pixelFormat.bytesPerPixel
                    try await reader.need(tile.width * tile.height * bytesPerPixel)
                    for r in 0..<tile.height {
                        reader.copyPixels(tile.width, into: framebuffer.row(tile.y + r, x: tile.x))
                    }
                    continue
                }
                let bytesPerPixel = reader.pixelFormat.bytesPerPixel
                let header = (flags & Self.backgroundSpecified != 0 ? bytesPerPixel : 0) + (flags & Self.foregroundSpecified != 0 ? bytesPerPixel : 0) + (flags & Self.anySubrects != 0 ? 1 : 0)
                try await reader.need(header)
                if flags & Self.backgroundSpecified != 0 { background = reader.pixel() }
                if flags & Self.foregroundSpecified != 0 { foreground = reader.pixel() }
                framebuffer.fill(tile, background)
                guard flags & Self.anySubrects != 0 else { continue }
                let count = Int(reader.u8())
                let coloured = flags & Self.subrectsColoured != 0
                try await reader.need(count * (coloured ? bytesPerPixel + 2 : 2))
                for _ in 0..<count {
                    let pixel = coloured ? reader.pixel() : foreground
                    let xy = reader.u8()
                    let wh = reader.u8()
                    let sub = RFBRect(x: tile.x + Int(xy >> 4), y: tile.y + Int(xy & 15), width: Int(wh >> 4) + 1, height: Int(wh & 15) + 1)
                    guard sub.x + sub.width <= tile.x + tile.width, sub.y + sub.height <= tile.y + tile.height else {
                        throw RFBError.protocolViolation("hextile subrect \(sub) outside tile \(tile)")
                    }
                    framebuffer.fill(sub, pixel)
                }
            }
        }
    }
}

private struct HextileTileCursor {
    let data: UnsafeRawBufferPointer
    let pixelFormat: RFBPixelFormat
    private(set) var offset = 0

    mutating func u8() throws -> UInt8 {
        guard offset < data.count else { throw RFBError.protocolViolation("truncated ZlibHex tile") }
        defer { offset += 1 }
        return data[offset]
    }

    mutating func pixel() throws -> UInt32 {
        let value = try bytes(pixelFormat.bytesPerPixel)
        return pixelFormat.decodeWirePixel(value.baseAddress!)
    }

    mutating func bytes(_ count: Int) throws -> UnsafeRawBufferPointer {
        guard count >= 0, count <= data.count - offset else { throw RFBError.protocolViolation("truncated ZlibHex tile") }
        defer { offset += count }
        return UnsafeRawBufferPointer(start: data.baseAddress?.advanced(by: offset), count: count)
    }
}

final class ZlibHexDecoder: RectDecoder {
    private static let raw: UInt8 = 1
    private static let backgroundSpecified: UInt8 = 2
    private static let foregroundSpecified: UInt8 = 4
    private static let anySubrects: UInt8 = 8
    private static let subrectsColoured: UInt8 = 16
    private static let zlibRaw: UInt8 = 32
    private static let zlib: UInt8 = 64

    private let rawInflater: Inflater
    private let tileInflater: Inflater
    private var rawScratch = Scratch()
    private var tileScratch = Scratch()

    init() throws {
        rawInflater = try Inflater()
        tileInflater = try Inflater()
    }

    func decode(_ rect: RFBRect, from reader: Reader, into framebuffer: RFBFramebuffer) async throws {
        var background: UInt32 = 0
        var foreground: UInt32 = 0
        for ty in stride(from: 0, to: rect.height, by: 16) {
            for tx in stride(from: 0, to: rect.width, by: 16) {
                let tile = RFBRect(x: rect.x + tx, y: rect.y + ty, width: min(16, rect.width - tx), height: min(16, rect.height - ty))
                let flags = try await reader.readU8()
                if flags & Self.zlibRaw != 0 {
                    let length = Int(try await reader.readU16())
                    let bytesPerPixel = reader.pixelFormat.bytesPerPixel
                    let expected = tile.width * tile.height * bytesPerPixel
                    try await reader.need(length)
                    let produced = try rawInflater.inflate(reader.bytes(length), into: &rawScratch, exact: expected, limit: expected)
                    guard produced == expected else { throw RFBError.protocolViolation("ZlibHex raw tile size mismatch") }
                    for row in 0..<tile.height {
                        let destination = framebuffer.row(tile.y + row, x: tile.x)
                        for column in 0..<tile.width {
                            destination[column] = reader.pixelFormat.decodeWirePixel(rawScratch.base + (row * tile.width + column) * bytesPerPixel)
                        }
                    }
                } else if flags & Self.zlib != 0 {
                    let length = Int(try await reader.readU16())
                    try await reader.need(length)
                    let produced = try tileInflater.inflate(reader.bytes(length), into: &tileScratch, limit: 64 << 10)
                    guard produced <= 64 << 10 else { throw RFBError.protocolViolation("ZlibHex tile exceeds 64 KiB") }
                    var cursor = HextileTileCursor(data: UnsafeRawBufferPointer(start: tileScratch.base, count: produced), pixelFormat: reader.pixelFormat)
                    try decodeTile(tile, flags: flags & 0x1F, from: &cursor, into: framebuffer, background: &background, foreground: &foreground)
                    guard cursor.offset == produced else { throw RFBError.protocolViolation("trailing bytes in ZlibHex tile") }
                } else {
                    try await decodeTile(tile, flags: flags, from: reader, into: framebuffer, background: &background, foreground: &foreground)
                }
            }
        }
    }

    private func decodeTile(_ tile: RFBRect, flags: UInt8, from reader: Reader, into framebuffer: RFBFramebuffer, background: inout UInt32, foreground: inout UInt32) async throws {
        if flags & Self.raw != 0 {
            let bytesPerPixel = reader.pixelFormat.bytesPerPixel
            let count = tile.width * tile.height * bytesPerPixel
            try await reader.need(count)
            for row in 0..<tile.height {
                reader.copyPixels(tile.width, into: framebuffer.row(tile.y + row, x: tile.x))
            }
            return
        }
        let bytesPerPixel = reader.pixelFormat.bytesPerPixel
        let header = (flags & Self.backgroundSpecified != 0 ? bytesPerPixel : 0) + (flags & Self.foregroundSpecified != 0 ? bytesPerPixel : 0) + (flags & Self.anySubrects != 0 ? 1 : 0)
        try await reader.need(header)
        if flags & Self.backgroundSpecified != 0 { background = reader.pixel() }
        if flags & Self.foregroundSpecified != 0 { foreground = reader.pixel() }
        framebuffer.fill(tile, background)
        guard flags & Self.anySubrects != 0 else { return }
        let count = Int(reader.u8())
        let coloured = flags & Self.subrectsColoured != 0
        try await reader.need(count * (coloured ? bytesPerPixel + 2 : 2))
        for _ in 0..<count {
            let pixel = coloured ? reader.pixel() : foreground
            let xy = reader.u8()
            let wh = reader.u8()
            try fillSubrect(tile, x: Int(xy >> 4), y: Int(xy & 15), width: Int(wh >> 4) + 1, height: Int(wh & 15) + 1, pixel: pixel, into: framebuffer)
        }
    }

    private func decodeTile(_ tile: RFBRect, flags: UInt8, from cursor: inout HextileTileCursor, into framebuffer: RFBFramebuffer, background: inout UInt32, foreground: inout UInt32) throws {
        if flags & Self.raw != 0 {
            let count = tile.width * tile.height * cursor.pixelFormat.bytesPerPixel
            let source = try cursor.bytes(count)
            for row in 0..<tile.height {
                let destination = framebuffer.row(tile.y + row, x: tile.x)
                for column in 0..<tile.width {
                    destination[column] = cursor.pixelFormat.decodeWirePixel(source.baseAddress! + (row * tile.width + column) * cursor.pixelFormat.bytesPerPixel)
                }
            }
            return
        }
        if flags & Self.backgroundSpecified != 0 { background = try cursor.pixel() }
        if flags & Self.foregroundSpecified != 0 { foreground = try cursor.pixel() }
        framebuffer.fill(tile, background)
        guard flags & Self.anySubrects != 0 else { return }
        let count = Int(try cursor.u8())
        let coloured = flags & Self.subrectsColoured != 0
        for _ in 0..<count {
            let pixel = coloured ? try cursor.pixel() : foreground
            let xy = try cursor.u8()
            let wh = try cursor.u8()
            try fillSubrect(tile, x: Int(xy >> 4), y: Int(xy & 15), width: Int(wh >> 4) + 1, height: Int(wh & 15) + 1, pixel: pixel, into: framebuffer)
        }
    }

    private func fillSubrect(_ tile: RFBRect, x: Int, y: Int, width: Int, height: Int, pixel: UInt32, into framebuffer: RFBFramebuffer) throws {
        guard x + width <= tile.width, y + height <= tile.height else {
            throw RFBError.protocolViolation("ZlibHex subrectangle outside tile")
        }
        framebuffer.fill(RFBRect(x: tile.x + x, y: tile.y + y, width: width, height: height), pixel)
    }
}

// Palette holds up to 128 decoded colours for ZRLE and Tight.
final class Palette {
    let colors = UnsafeMutablePointer<UInt32>.allocate(capacity: 256)

    deinit {
        colors.deallocate()
    }
}

final class ZRLEDecoder: RectDecoder {
    private let inflater: Inflater
    private var scratch = Scratch()
    private let palette = Palette()

    init() throws {
        inflater = try Inflater()
    }

    func decode(_ rect: RFBRect, from reader: Reader, into framebuffer: RFBFramebuffer) async throws {
        let length = Int(try await reader.readU32())
        try await reader.need(length)
        let tileCount = (rect.width + 63) / 64 * ((rect.height + 63) / 64)
        let limit = rect.width * rect.height * reader.pixelFormat.zrleBytesPerPixel + tileCount * 400
        let produced = try inflater.inflate(reader.bytes(length), into: &scratch, limit: limit)
        scratch.reserve(produced + 4, keeping: produced)
        try tiles(UnsafeRawBufferPointer(start: scratch.base, count: produced), reader.pixelFormat, rect, framebuffer)
    }

    private func tiles(_ data: UnsafeRawBufferPointer, _ format: RFBPixelFormat, _ rect: RFBRect, _ framebuffer: RFBFramebuffer) throws {
        let src = data.baseAddress!.assumingMemoryBound(to: UInt8.self)
        let count = data.count
        var at = 0
        let bytesPerPixel = format.zrleBytesPerPixel
        func need(_ n: Int) throws {
            guard at + n <= count else { throw RFBError.protocolViolation("ZRLE tile data truncated") }
        }
        @inline(__always) func cpixel(_ p: UnsafePointer<UInt8>) -> UInt32 {
            format.decodeWirePixel(UnsafeRawPointer(p), byteCount: bytesPerPixel)
        }
        func runLength() throws -> Int {
            var length = 1
            while true {
                try need(1)
                let byte = src[at]
                at += 1
                length += Int(byte)
                if byte != 255 { return length }
            }
        }
        let colors = palette.colors
        for ty in stride(from: 0, to: rect.height, by: 64) {
            for tx in stride(from: 0, to: rect.width, by: 64) {
                let x0 = rect.x + tx
                let y0 = rect.y + ty
                let tw = min(64, rect.width - tx)
                let th = min(64, rect.height - ty)
                try need(1)
                let sub = src[at]
                at += 1
                switch sub {
                case 0:
                    try need(tw * th * bytesPerPixel)
                    for y in 0..<th {
                        let row = framebuffer.row(y0 + y, x: x0)
                        for x in 0..<tw {
                            row[x] = cpixel(src + at + (y * tw + x) * bytesPerPixel)
                        }
                    }
                    at += tw * th * bytesPerPixel
                case 1:
                    try need(bytesPerPixel)
                    framebuffer.fill(RFBRect(x: x0, y: y0, width: tw, height: th), cpixel(src + at))
                    at += bytesPerPixel
                case 2...16:
                    let size = Int(sub)
                    try need(size * bytesPerPixel)
                    for i in 0..<size {
                        colors[i] = cpixel(src + at)
                        at += bytesPerPixel
                    }
                    let bits = size == 2 ? 1 : size <= 4 ? 2 : 4
                    let rowBytes = (tw * bits + 7) / 8
                    try need(rowBytes * th)
                    let mask = UInt8((1 << bits) - 1)
                    for y in 0..<th {
                        let row = framebuffer.row(y0 + y, x: x0)
                        let packed = src + at
                        for x in 0..<tw {
                            let bit = x * bits
                            let index = Int((packed[bit >> 3] >> UInt8(8 - bits - (bit & 7))) & mask)
                            guard index < size else { throw RFBError.protocolViolation("ZRLE palette index \(index) of \(size)") }
                            row[x] = colors[index]
                        }
                        at += rowBytes
                    }
                case 128, 130...255:
                    let size = sub == 128 ? 0 : Int(sub) - 128
                    try need(size * bytesPerPixel)
                    for i in 0..<size {
                        colors[i] = cpixel(src + at)
                        at += bytesPerPixel
                    }
                    var x = 0
                    var y = 0
                    var remaining = tw * th
                    while remaining > 0 {
                        let pixel: UInt32
                        var run = 1
                        if size == 0 {
                            try need(bytesPerPixel)
                            pixel = cpixel(src + at)
                            at += bytesPerPixel
                            run = try runLength()
                        } else {
                            try need(1)
                            let index = Int(src[at] & 0x7F)
                            let isRun = src[at] & 0x80 != 0
                            at += 1
                            guard index < size else { throw RFBError.protocolViolation("ZRLE palette index \(index) of \(size)") }
                            pixel = colors[index]
                            if isRun { run = try runLength() }
                        }
                        guard run <= remaining else { throw RFBError.protocolViolation("ZRLE run \(run) exceeds tile") }
                        remaining -= run
                        while run > 0 {
                            let span = min(run, tw - x)
                            framebuffer.row(y0 + y, x: x0 + x).update(repeating: pixel, count: span)
                            run -= span
                            x += span
                            if x == tw {
                                x = 0
                                y += 1
                            }
                        }
                    }
                default:
                    throw RFBError.protocolViolation("ZRLE subencoding \(sub)")
                }
            }
        }
    }
}

final class TightDecoder: RectDecoder {
    private var streams: [Inflater]
    private var scratch = Scratch()
    private let palette = Palette()
    private var gradientRow: [Int] = []

    init() throws {
        streams = try (0..<4).map { _ in try Inflater() }
    }

    func decode(_ rect: RFBRect, from reader: Reader, into framebuffer: RFBFramebuffer) async throws {
        let control = try await reader.readU8()
        for i in 0..<4 where control & (1 << i) != 0 {
            streams[i].reset()
        }
        let kind = control >> 4
        switch kind {
        case 8:
            let bytesPerPixel = reader.pixelFormat.tightBytesPerPixel
            try await reader.need(bytesPerPixel)
            let p = reader.bytes(bytesPerPixel)
            framebuffer.fill(rect, reader.pixelFormat.decodeTightPixel(p.baseAddress!.assumingMemoryBound(to: UInt8.self)))
        case 9:
            let length = try await compactLength(reader)
            try await reader.need(length)
            try JPEG.decode(reader.bytes(length), into: framebuffer, rect: rect)
        case 0...7:
            try await basic(kind, rect, reader, framebuffer)
        default:
            throw RFBError.protocolViolation("tight compression \(kind)")
        }
    }

    private func basic(_ kind: UInt8, _ rect: RFBRect, _ reader: Reader, _ framebuffer: RFBFramebuffer) async throws {
        let filter = kind & 4 != 0 ? try await reader.readU8() : 0
        var colours = 0
        let size: Int
        switch filter {
        case 0, 2:
            size = rect.width * rect.height * reader.pixelFormat.tightBytesPerPixel
        case 1:
            colours = Int(try await reader.readU8()) + 1
            let tightBytesPerPixel = reader.pixelFormat.tightBytesPerPixel
            try await reader.need(colours * tightBytesPerPixel)
            let p = reader.bytes(colours * tightBytesPerPixel).baseAddress!.assumingMemoryBound(to: UInt8.self)
            for i in 0..<colours {
                palette.colors[i] = reader.pixelFormat.decodeTightPixel(p + i * tightBytesPerPixel)
            }
            size = colours == 2 ? (rect.width + 7) / 8 * rect.height : rect.width * rect.height
        default:
            throw RFBError.protocolViolation("tight filter \(filter)")
        }
        let data: UnsafePointer<UInt8>
        if size < 12 {
            try await reader.need(size)
            data = reader.bytes(size).baseAddress!.assumingMemoryBound(to: UInt8.self)
        } else {
            let length = try await compactLength(reader)
            try await reader.need(length)
            _ = try streams[Int(kind & 3)].inflate(reader.bytes(length), into: &scratch, exact: size)
            scratch.reserve(size + 4, keeping: size)
            data = UnsafePointer(scratch.base.assumingMemoryBound(to: UInt8.self))
        }
        switch filter {
        case 0 where size < 12:
            let tightBytesPerPixel = reader.pixelFormat.tightBytesPerPixel
            for y in 0..<rect.height {
                let row = framebuffer.row(rect.y + y, x: rect.x)
                for x in 0..<rect.width {
                    row[x] = reader.pixelFormat.decodeTightPixel(data + (y * rect.width + x) * tightBytesPerPixel)
                }
            }
        case 0:
            let tightBytesPerPixel = reader.pixelFormat.tightBytesPerPixel
            for y in 0..<rect.height {
                let row = framebuffer.row(rect.y + y, x: rect.x)
                for x in 0..<rect.width {
                    row[x] = reader.pixelFormat.decodeTightPixel(data + (y * rect.width + x) * tightBytesPerPixel)
                }
            }
        case 1 where colours == 2:
            let rowBytes = (rect.width + 7) / 8
            let colors = palette.colors
            for y in 0..<rect.height {
                let row = framebuffer.row(rect.y + y, x: rect.x)
                let bits = data + y * rowBytes
                for x in 0..<rect.width {
                    row[x] = colors[Int(bits[x >> 3] >> UInt8(7 - (x & 7)) & 1)]
                }
            }
        case 1:
            let colors = palette.colors
            for y in 0..<rect.height {
                let row = framebuffer.row(rect.y + y, x: rect.x)
                let src = data + y * rect.width
                for x in 0..<rect.width {
                    let index = Int(src[x])
                    guard index < colours else { throw RFBError.protocolViolation("tight palette index \(index) of \(colours)") }
                    row[x] = colors[index]
                }
            }
        default:
            guard reader.pixelFormat.bitsPerPixel >= 16 else {
                throw RFBError.protocolViolation("tight gradient filter requires at least 16 bits per pixel")
            }
            gradient(data, rect, reader.pixelFormat, framebuffer)
        }
    }

    private func gradient(_ data: UnsafePointer<UInt8>, _ rect: RFBRect, _ format: RFBPixelFormat, _ framebuffer: RFBFramebuffer) {
        let stride = rect.width * 3
        let maxima = [Int(format.redMax), Int(format.greenMax), Int(format.blueMax)]
        let shifts = [format.redShift, format.greenShift, format.blueShift]
        if gradientRow.count < stride * 2 {
            gradientRow = [Int](repeating: 0, count: stride * 2)
        }
        gradientRow.withUnsafeMutableBufferPointer { rows in
            let previous = rows.baseAddress!
            let current = previous + stride
            previous.update(repeating: 0, count: stride)
            for y in 0..<rect.height {
                let src = data + y * rect.width * format.tightBytesPerPixel
                let row = framebuffer.row(rect.y + y, x: rect.x)
                for x in 0..<rect.width {
                    let raw = format.rawTightPixel(src + x * format.tightBytesPerPixel)
                    for c in 0..<3 {
                        let i = x * 3 + c
                        let left = x > 0 ? current[i - 3] : 0
                        let upLeft = x > 0 ? previous[i - 3] : 0
                        let maximum = maxima[c]
                        let estimate = min(max(left + previous[i] - upLeft, 0), maximum)
                        let component = Int((raw >> UInt32(shifts[c])) & UInt32(maximum))
                        current[i] = (estimate + component) & maximum
                    }
                    let value = UInt32(current[x * 3]) << UInt32(format.redShift)
                        | UInt32(current[x * 3 + 1]) << UInt32(format.greenShift)
                        | UInt32(current[x * 3 + 2]) << UInt32(format.blueShift)
                    row[x] = format.decodeRawValue(value)
                }
                previous.update(from: current, count: stride)
            }
        }
    }

    private func compactLength(_ reader: Reader) async throws -> Int {
        var length = 0
        for i in 0..<3 {
            let byte = Int(try await reader.readU8())
            if i == 2 {
                return length | byte << 14
            }
            length |= (byte & 0x7F) << (7 * i)
            if byte & 0x80 == 0 { break }
        }
        return length
    }
}
