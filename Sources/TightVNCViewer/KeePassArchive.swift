import Foundation
import KDBXKit

struct ArchivedConnection: Sendable {
    var profile: SavedConnectionProfile
    var password: String
}

enum KeePassArchive {
    enum Failure: LocalizedError {
        case emptyPassword, noConnections, invalidConnection, fileTooLarge, encodingFailed, wrongPassword
        var errorDescription: String? {
            switch self {
            case .emptyPassword: "A database password is required."
            case .noConnections: "This database contains no ClusterVNC or VNC connection entries."
            case .invalidConnection: "A connection in this database has invalid or incomplete settings."
            case .fileTooLarge: "The KeePass database is too large to import."
            case .encodingFailed: "Could not prepare the encrypted database."
            case .wrongPassword: "The KeePass database password is incorrect."
            }
        }
    }

    static func encode(_ records: [ArchivedConnection], password: String) throws -> Data {
        guard !password.isEmpty else { throw Failure.emptyPassword }
        var content = KDBXContent.makeEmpty(databaseName: "ClusterVNC", generator: "ClusterVNC")
        for record in records {
            var components = URLComponents()
            components.scheme = "vnc"
            components.host = record.profile.host
            components.port = Int(record.profile.port)
            let metadata = try JSONEncoder().encode(record.profile).base64EncodedString()
            let fields: [KDBX.ProtectedString] = [
                .init(key: "Title", value: .regular(record.profile.name)),
                .init(key: "URL", value: .regular(components.string ?? "")),
                .init(key: "Password", value: .unprotected(record.password)),
                .init(key: "ClusterVNC.Profile", value: .regular(metadata))
            ]
            content.database.root.group.entries.append(.init(uuid: UUID(), strings: fields))
        }
        let stream = OutputStream(toMemory: ())
        stream.open()
        defer { stream.close() }
        try KDBXWriter(to: stream).write(content, unlockData: UnlockData(masterPassword: password))
        guard let data = stream.property(forKey: .dataWrittenToMemoryStreamKey) as? Data else { throw Failure.encodingFailed }
        return data
    }

    static func decode(_ data: Data, password: String) throws -> [ArchivedConnection] {
        guard !password.isEmpty else { throw Failure.emptyPassword }
        guard data.count <= 64 * 1024 * 1024 else { throw Failure.fileTooLarge }
        let content: KDBXContent
        do {
            content = try KDBXReader.parse(data, unlockData: UnlockData(masterPassword: password))
        } catch KDBXReader.Error.wrongCredentials {
            throw Failure.wrongPassword
        }
        var records: [ArchivedConnection] = []
        var invalid = false
        content.database.visitEntries(in: content.database.root.group) { entry in
            func value(_ key: String) -> String? {
                entry.strings.first(where: { $0.key == key })?.value.revealedString
            }
            let encodedProfile = value("ClusterVNC.Profile")
            let url = value("URL").flatMap(URLComponents.init(string:))
            let vncURL = url?.scheme?.lowercased() == "vnc" ? url : nil
            guard encodedProfile != nil || vncURL != nil else { return }
            var profile: SavedConnectionProfile
            if let encodedProfile {
                guard let bytes = Data(base64Encoded: encodedProfile),
                      let decoded = try? JSONDecoder().decode(SavedConnectionProfile.self, from: bytes) else {
                    invalid = true; return
                }
                profile = decoded
            } else {
                profile = SavedConnectionProfile(id: UUID(), name: "", host: "", port: "5900")
            }
            if let host = vncURL?.host, !host.isEmpty {
                profile.host = host
                profile.port = String(vncURL?.port ?? 5900)
            }
            if let title = value("Title"), !title.isEmpty { profile.name = title }
            guard !profile.name.isEmpty, !profile.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let port = UInt16(profile.port), port > 0 else { invalid = true; return }
            profile.id = UUID()
            records.append(ArchivedConnection(profile: profile, password: value("Password") ?? ""))
        }
        guard !invalid else { throw Failure.invalidConnection }
        guard !records.isEmpty else { throw Failure.noConnections }
        return records
    }
}
