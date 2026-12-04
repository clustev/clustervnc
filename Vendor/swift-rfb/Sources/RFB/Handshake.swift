import CommonCrypto
import Foundation

public struct RFBServerInfo: Sendable, Equatable {
    public var version: String
    public var security: UInt8
    public var name: String
    public var width: Int
    public var height: Int
    public var supportsTightFileTransfer: Bool
    public var supportsTightFileTransferMD5: Bool
}

enum Handshake {
    static let securityNone: UInt8 = 1
    static let securityVNC: UInt8 = 2
    static let securityTight: UInt8 = 16
    static let securityVeNCrypt: UInt8 = 19

    private static let veNCryptX509None: UInt32 = 260
    private static let veNCryptX509VNC: UInt32 = 261

    // negotiate runs version, security and init, and returns the server's
    // announcement; the reader is positioned at the first server message.
    // The last security step, ClientInit and `opening` leave in one write
    // without waiting for SecurityResult or ServerInit: the server reads
    // them in order, so a session costs one round trip per server reply it
    // cannot do without.
    // Eager sends everything up front, before the banner, for a server known
    // to speak 3.8 without authentication.
    static func negotiate(_ reader: Reader, transport: any RFBTransport, password: String?, shared: Bool, eager: Bool, requireTLS: Bool, opening: [UInt8]) async throws -> RFBServerInfo {
        guard !eager || !requireTLS else { throw RFBError.protocolViolation("eager handshake cannot require VeNCrypt TLS") }
        if eager {
            var write = Message()
            write.append("RFB 003.008\n".utf8)
            write.u8(securityNone)
            write.u8(shared ? 1 : 0)
            write.append(opening)
            transport.send(write.data)
        }
        try await reader.need(12)
        let banner = String(decoding: reader.bytes(12), as: UTF8.self)
        let minor = try minorVersion(banner)
        if eager {
            guard minor == 8 else { throw RFBError.unsupportedVersion(banner) }
            try await eagerSecurity(reader)
            return try await serverInit(reader, minor: minor, security: securityNone)
        }
        transport.send(Data(String(format: "RFB 003.%03d\n", minor).utf8))

        var write = Message()
        let security = try await chooseSecurity(reader, minor: minor, password: password, requireTLS: requireTLS)
        if minor > 3 { write.u8(security) }
        if security == securityTight {
            transport.send(write.data)
            let authentication = try await tightAuthentication(reader, transport: transport, password: password)
            write = Message()
            if authentication == 2 {
                guard let password else { throw RFBError.passwordRequired }
                try await reader.need(16)
                transport.send(Data(try vncResponse(challenge: Array(reader.bytes(16)), password: password)))
            }
            write.u8(shared ? 1 : 0)
            write.append(opening)
            transport.send(write.data)
            if authentication == 2 || minor >= 8 {
                try await securityResult(reader, minor: minor)
            }
            return try await serverInit(reader, minor: minor, security: security)
        }
        if security == securityVeNCrypt {
            transport.send(write.data)
            let subtype = try await veNCryptAuthentication(reader, transport: transport, password: password)
            write = Message()
            if subtype == veNCryptX509VNC {
                guard let password else { throw RFBError.passwordRequired }
                try await reader.need(16)
                transport.send(Data(try vncResponse(challenge: Array(reader.bytes(16)), password: password)))
            }
            try await securityResult(reader, minor: minor)
            write.u8(shared ? 1 : 0)
            write.append(opening)
            transport.send(write.data)
            return try await serverInit(reader, minor: minor, security: security)
        }
        if security == securityVNC {
            guard let password else { throw RFBError.passwordRequired }
            if minor > 3 {
                transport.send(write.data)
                write = Message()
            }
            try await reader.need(16)
            write.append(try vncResponse(challenge: Array(reader.bytes(16)), password: password))
        }
        write.u8(shared ? 1 : 0)
        write.append(opening)
        transport.send(write.data)

        if security == securityVNC || minor >= 8 {
            try await securityResult(reader, minor: minor)
        }
        return try await serverInit(reader, minor: minor, security: security)
    }

    private static func eagerSecurity(_ reader: Reader) async throws {
        let count = Int(try await reader.readU8())
        if count == 0 { throw RFBError.serverRefused(try await reason(reader)) }
        try await reader.need(count)
        let offered = Array(reader.bytes(count))
        guard offered.contains(securityNone) else { throw RFBError.unsupportedSecurity(offered) }
        try await securityResult(reader, minor: 8)
    }

    private static func securityResult(_ reader: Reader, minor: Int) async throws {
        let result = try await reader.readU32()
        if result != 0 {
            throw RFBError.authenticationFailed(minor >= 8 ? try await reason(reader) : "security result \(result)")
        }
    }

    private static func serverInit(_ reader: Reader, minor: Int, security: UInt8) async throws -> RFBServerInfo {
        try await reader.need(24)
        let width = Int(reader.u16())
        let height = Int(reader.u16())
        _ = reader.bytes(16)
        let nameLength = Int(reader.u32())
        let name = try await reader.readString(nameLength)
        var supportsFileTransfer = false
        var supportsFileTransferMD5 = false
        if security == securityTight {
            try await reader.need(8)
            let serverMessages = Int(reader.u16())
            let clientMessages = Int(reader.u16())
            let encodings = Int(reader.u16())
            _ = reader.u16()
            guard serverMessages <= 4096, clientMessages <= 4096, encodings <= 4096 else {
                throw RFBError.protocolViolation("Tight capability count is too large")
            }
            for index in 0..<(serverMessages + clientMessages + encodings) {
                try await reader.need(16)
                let code = reader.u32()
                let vendor = Array(reader.bytes(4))
                let signature = Array(reader.bytes(8))
                if index < serverMessages, code == 0xFC000103,
                   vendor == Array("TGHT".utf8), signature == Array("FTSFLRLY".utf8) {
                    supportsFileTransfer = true
                }
                if index < serverMessages, code == 0xFC000105,
                   vendor == Array("TGHT".utf8), signature == Array("FTSM5RLY".utf8) {
                    supportsFileTransferMD5 = true
                }
            }
        }
        return RFBServerInfo(version: "3.\(minor)", security: security, name: name, width: width, height: height, supportsTightFileTransfer: supportsFileTransfer, supportsTightFileTransferMD5: supportsFileTransferMD5)
    }

    static func minorVersion(_ banner: String) throws -> Int {
        let parts = banner.dropFirst(4).dropLast().split(separator: ".")
        guard banner.hasPrefix("RFB "), banner.hasSuffix("\n"), parts.count == 2,
            let major = Int(parts[0]), let minor = Int(parts[1]), major >= 3
        else { throw RFBError.unsupportedVersion(banner) }
        if major > 3 || minor >= 8 { return 8 }
        if minor == 7 { return 7 }
        return 3
    }

    private static func chooseSecurity(_ reader: Reader, minor: Int, password: String?, requireTLS: Bool) async throws -> UInt8 {
        if minor == 3 {
            let type = try await reader.readU32()
            if type == 0 { throw RFBError.serverRefused(try await reason(reader)) }
            guard !requireTLS else { throw RFBError.unsupportedSecurity([UInt8(truncatingIfNeeded: type)]) }
            guard type == UInt32(securityNone) || type == UInt32(securityVNC) else {
                throw RFBError.unsupportedSecurity([UInt8(truncatingIfNeeded: type)])
            }
            return UInt8(type)
        }
        let count = Int(try await reader.readU8())
        if count == 0 { throw RFBError.serverRefused(try await reason(reader)) }
        try await reader.need(count)
        let offered = Array(reader.bytes(count))
        let choice: UInt8
        if requireTLS {
            guard offered.contains(securityVeNCrypt) else { throw RFBError.unsupportedSecurity(offered) }
            choice = securityVeNCrypt
        } else if offered.contains(securityTight) {
            choice = securityTight
        } else if offered.contains(securityVeNCrypt) {
            choice = securityVeNCrypt
        } else if offered.contains(securityVNC), password != nil {
            choice = securityVNC
        } else if offered.contains(securityNone) {
            choice = securityNone
        } else if offered.contains(securityVNC) {
            throw RFBError.passwordRequired
        } else {
            throw RFBError.unsupportedSecurity(offered)
        }
        return choice
    }

    private static func veNCryptAuthentication(_ reader: Reader, transport: any RFBTransport, password: String?) async throws -> UInt32 {
        try await reader.need(2)
        let major = reader.u8()
        let minor = reader.u8()
        guard major == 0, minor >= 2 else {
            throw RFBError.unsupportedVersion("VeNCrypt \(major).\(minor); version 0.2 is required")
        }
        transport.send(Data([0, 2]))
        let versionAcknowledgement = try await reader.readU8()
        guard versionAcknowledgement == 0 else {
            throw RFBError.authenticationFailed("VeNCrypt version negotiation was rejected")
        }

        let count = Int(try await reader.readU8())
        guard count > 0, count <= 64 else {
            throw RFBError.protocolViolation("invalid VeNCrypt subtype count \(count)")
        }
        try await reader.need(count * 4)
        var offered: [UInt32] = []
        offered.reserveCapacity(count)
        for _ in 0..<count { offered.append(reader.u32()) }

        let selected: UInt32
        if password != nil, offered.contains(veNCryptX509VNC) {
            selected = veNCryptX509VNC
        } else if password == nil, offered.contains(veNCryptX509None) {
            selected = veNCryptX509None
        } else if password != nil, offered.contains(veNCryptX509None) {
            throw RFBError.authenticationFailed("The server offers certificate-verified TLS but no password authentication subtype")
        } else if password == nil, offered.contains(veNCryptX509VNC) {
            throw RFBError.passwordRequired
        } else {
            let codes = offered.map(String.init).joined(separator: ", ")
            throw RFBError.protocolViolation("VeNCrypt offers no supported X.509 authentication subtype (server offered: \(codes))")
        }

        var selection = Message()
        selection.u32(selected)
        transport.send(selection.data)
        let subtypeAcknowledgement = try await reader.readU8()
        guard subtypeAcknowledgement == 1 else {
            throw RFBError.authenticationFailed("VeNCrypt TLS subtype was rejected")
        }
        try await transport.startTLS()
        return selected
    }

    private static func tightAuthentication(_ reader: Reader, transport: any RFBTransport, password: String?) async throws -> UInt32 {
        let tunnelCount = try await reader.readU32()
        guard tunnelCount <= 4096 else { throw RFBError.protocolViolation("Tight tunnel count \(tunnelCount)") }
        if tunnelCount > 0 {
            var supportsNoTunnel = false
            for _ in 0..<tunnelCount {
                let cap = try await readCapability(reader)
                if cap.code == 0, cap.vendor == Array("TGHT".utf8), cap.signature == Array("NOTUNNEL".utf8) {
                    supportsNoTunnel = true
                }
            }
            guard supportsNoTunnel else { throw RFBError.unsupportedSecurity([securityTight]) }
            transport.send(Data([0, 0, 0, 0]))
        }

        let authCount = try await reader.readU32()
        guard authCount <= 4096 else { throw RFBError.protocolViolation("Tight authentication count \(authCount)") }
        if authCount == 0 { return 1 }
        var supportsNone = false
        var supportsVNC = false
        for _ in 0..<authCount {
            let cap = try await readCapability(reader)
            if cap.code == 1, cap.signature == Array("NOAUTH__".utf8),
               (cap.vendor == Array("STDV".utf8) || cap.vendor == Array("TGHT".utf8)) {
                supportsNone = true
            }
            if cap.code == 2, cap.signature == Array("VNCAUTH_".utf8),
               (cap.vendor == Array("STDV".utf8) || cap.vendor == Array("TGHT".utf8)) {
                supportsVNC = true
            }
        }
        let selected: UInt32
        if supportsVNC, password != nil { selected = 2 }
        else if supportsNone { selected = 1 }
        else if supportsVNC { throw RFBError.passwordRequired }
        else { throw RFBError.unsupportedSecurity([securityTight]) }
        transport.send(Data([UInt8(selected >> 24), UInt8(selected >> 16), UInt8(selected >> 8), UInt8(selected)]))
        return selected
    }

    private static func readCapability(_ reader: Reader) async throws -> (code: UInt32, vendor: [UInt8], signature: [UInt8]) {
        try await reader.need(16)
        let code = reader.u32()
        return (code, Array(reader.bytes(4)), Array(reader.bytes(8)))
    }

    private static func reason(_ reader: Reader) async throws -> String {
        let length = Int(try await reader.readU32())
        return try await reader.readString(length)
    }

    // vncResponse encrypts the challenge with DES keyed by the password,
    // each key byte bit-reversed as VNC Authentication requires.
    static func vncResponse(challenge: [UInt8], password: String) throws -> [UInt8] {
        var key = [UInt8](repeating: 0, count: kCCKeySizeDES)
        for (i, byte) in password.utf8.prefix(8).enumerated() {
            var reversed: UInt8 = 0
            for bit in 0..<8 where byte & (1 << bit) != 0 {
                reversed |= 0x80 >> bit
            }
            key[i] = reversed
        }
        var out = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmDES), CCOptions(kCCOptionECBMode),
            key, kCCKeySizeDES, nil, challenge, 16, &out, 16, &moved)
        guard status == kCCSuccess, moved == 16 else { throw RFBError.authenticationFailed("DES status \(status)") }
        return out
    }
}
