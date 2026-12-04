import Foundation

public enum RFBColorDepth: Int, CaseIterable, Identifiable, Sendable {
    case low = 8
    case high = 16
    case full = 32

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .low: "256 colors (8-bit)"
        case .high: "High color (16-bit)"
        case .full: "True color (32-bit)"
        }
    }

    var pixelFormat: RFBPixelFormat {
        switch self {
        case .low:
            RFBPixelFormat(bitsPerPixel: 8, depth: 8, redMax: 7, greenMax: 7, blueMax: 3, redShift: 5, greenShift: 2, blueShift: 0)
        case .high:
            RFBPixelFormat(bitsPerPixel: 16, depth: 16, redMax: 31, greenMax: 63, blueMax: 31, redShift: 11, greenShift: 5, blueShift: 0)
        case .full:
            RFBPixelFormat(bitsPerPixel: 32, depth: 24, redMax: 255, greenMax: 255, blueMax: 255, redShift: 16, greenShift: 8, blueShift: 0)
        }
    }
}

struct RFBPixelFormat: Sendable {
    let bitsPerPixel: Int
    let depth: Int
    let redMax: UInt16
    let greenMax: UInt16
    let blueMax: UInt16
    let redShift: Int
    let greenShift: Int
    let blueShift: Int

    var bytesPerPixel: Int { bitsPerPixel / 8 }
    var hasCompact24BitPixel: Bool { bitsPerPixel == 32 && depth == 24 && redMax == 255 && greenMax == 255 && blueMax == 255 }
    var tightBytesPerPixel: Int { hasCompact24BitPixel ? 3 : bytesPerPixel }
    var zrleBytesPerPixel: Int { hasCompact24BitPixel ? 3 : bytesPerPixel }

    func decodeWirePixel(_ source: UnsafeRawPointer, byteCount: Int? = nil) -> UInt32 {
        let count = byteCount ?? bytesPerPixel
        return decodeRawValue(rawValue(source, byteCount: count))
    }

    func rawValue(_ source: UnsafeRawPointer, byteCount: Int? = nil) -> UInt32 {
        let count = byteCount ?? bytesPerPixel
        var value: UInt32 = 0
        for index in 0..<count {
            value |= UInt32(source.load(fromByteOffset: index, as: UInt8.self)) << UInt32(index * 8)
        }
        return value
    }

    func rawTightPixel(_ source: UnsafePointer<UInt8>) -> UInt32 {
        if hasCompact24BitPixel {
            return UInt32(source[0]) << 16 | UInt32(source[1]) << 8 | UInt32(source[2])
        }
        return rawValue(UnsafeRawPointer(source))
    }

    func decodeRawValue(_ value: UInt32) -> UInt32 {
        let red = (value >> UInt32(redShift)) & UInt32(redMax)
        let green = (value >> UInt32(greenShift)) & UInt32(greenMax)
        let blue = (value >> UInt32(blueShift)) & UInt32(blueMax)
        let r = normalize(red, maximum: UInt32(redMax))
        let g = normalize(green, maximum: UInt32(greenMax))
        let b = normalize(blue, maximum: UInt32(blueMax))
        return r << 16 | g << 8 | b
    }

    func decodeTightPixel(_ source: UnsafePointer<UInt8>) -> UInt32 {
        if hasCompact24BitPixel {
            return UInt32(source[0]) << 16 | UInt32(source[1]) << 8 | UInt32(source[2])
        }
        return decodeWirePixel(UnsafeRawPointer(source))
    }

    func encode() -> [UInt8] {
        [
            UInt8(bitsPerPixel), UInt8(depth), 0, 1,
            UInt8(redMax >> 8), UInt8(redMax),
            UInt8(greenMax >> 8), UInt8(greenMax),
            UInt8(blueMax >> 8), UInt8(blueMax),
            UInt8(redShift), UInt8(greenShift), UInt8(blueShift),
            0, 0, 0,
        ]
    }

    private func normalize(_ value: UInt32, maximum: UInt32) -> UInt32 {
        (value * 255 + maximum / 2) / maximum
    }
}
