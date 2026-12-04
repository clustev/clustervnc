import Darwin
import Foundation

@MainActor
final class SSHTunnel {
    let localPort: UInt16
    private let process: Process

    private init(localPort: UInt16, process: Process) {
        self.localPort = localPort
        self.process = process
    }

    var isRunning: Bool { process.isRunning }

    static func start(sshEndpoint: String, sshPort: UInt16, targetHost: String, targetPort: UInt16) throws -> SSHTunnel {
        let endpoint = sshEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty, !endpoint.hasPrefix("-"), !endpoint.contains(where: \.isNewline),
              !endpoint.contains(where: \.isWhitespace), sshPort > 0, targetPort > 0 else {
            throw SSHTunnelError.invalidConfiguration
        }
        let localPort = try availableLoopbackPort()
        let destinationHost = targetHost.contains(":") && !targetHost.hasPrefix("[") ? "[\(targetHost)]" : targetHost
        let forward = "127.0.0.1:\(localPort):\(destinationHost):\(targetPort)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-N", "-T",
            "-o", "BatchMode=yes",
            "-o", "PreferredAuthentications=publickey",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "ControlMaster=no",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
            "-p", String(sshPort),
            "-L", forward,
            "--", endpoint,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return SSHTunnel(localPort: localPort, process: process)
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }

    private static func availableLoopbackPort() throws -> UInt16 {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw SSHTunnelError.portAllocation }
        defer { Darwin.close(descriptor) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        let parsed = "127.0.0.1".withCString { inet_aton($0, &address.sin_addr) }
        guard parsed != 0 else { throw SSHTunnelError.portAllocation }
        let bindStatus = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindStatus == 0 else { throw SSHTunnelError.portAllocation }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameStatus = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        guard nameStatus == 0 else { throw SSHTunnelError.portAllocation }
        let port = UInt16(bigEndian: address.sin_port)
        guard port > 0 else { throw SSHTunnelError.portAllocation }
        return port
    }
}

enum SSHTunnelError: LocalizedError {
    case invalidConfiguration
    case portAllocation
    case exited

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            "Enter an SSH host (optionally user@host) and a valid SSH port."
        case .portAllocation:
            "Could not allocate a local port for the SSH tunnel."
        case .exited:
            "SSH tunnel exited during startup. Check the SSH host key in known_hosts and confirm key or ssh-agent authentication works."
        }
    }

    static var exitedError: any Error { SSHTunnelError.exited }
}
