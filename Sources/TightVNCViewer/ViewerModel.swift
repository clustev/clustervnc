import AppKit
import Combine
import Darwin
import Foundation
import RFB
import UniformTypeIdentifiers

enum RemoteDisplaySelection: String, CaseIterable {
    case first
    case second
    case all
}

enum FileTransferIndicatorState: Equatable {
    case idle, transferring, completed, failed
}

enum RFBCompressionType: String, CaseIterable, Identifiable {
    case automatic
    case tight
    case zrle
    case hextile
    case zlib
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: "Automatic (Tight first)"
        case .tight: "Tight"
        case .zrle: "ZRLE"
        case .hextile: "Hextile"
        case .zlib: "Zlib"
        case .none: "Off (Raw)"
        }
    }

    var encodings: [RFBEncoding] {
        switch self {
        case .automatic: [.tight, .zrle, .hextile, .zlib, .zlibHex, .copyRect, .rre, .corre, .raw]
        case .tight: [.tight, .copyRect, .raw]
        case .zrle: [.zrle, .copyRect, .raw]
        case .hextile: [.hextile, .copyRect, .raw]
        case .zlib: [.zlib, .copyRect, .raw]
        case .none: [.copyRect, .raw]
        }
    }

    var supportsCompression: Bool { self != .none }
    var supportsJPEG: Bool { self == .automatic || self == .tight }
}

@MainActor
final class ViewerModel: ObservableObject {
    private enum QualitySetting {
        case colorDepth
        case compressionType
        case jpegQuality
        case compressionLevel
    }

    let windowID = UUID()

    @Published var host = "" { didSet { publishSessionState() } }
    @Published var port = "5900"
    @Published var password = ""
    @Published var requireTLS = false {
        didSet { UserDefaults.standard.set(requireTLS, forKey: "viewer-require-tls-v1") }
    }
    @Published var useSSHTunnel = false
    @Published var sshEndpoint = ""
    @Published var sshPort = "22"
    @Published private(set) var connectionProfiles: [SavedConnectionProfile] = []
    @Published private(set) var isArchivingProfiles = false
    @Published var selectedProfileID: UUID? {
        didSet {
            guard oldValue != selectedProfileID else { return }
            guard let selectedProfileID,
                  let profile = connectionProfiles.first(where: { $0.id == selectedProfileID }) else {
                if oldValue != nil { applyGlobalQualitySettings() }
                return
            }
            apply(profile)
        }
    }
    @Published var selectedPane = "desktop" {
        didSet {
            if selectedPane == "files", oldValue != selectedPane { refreshRemote() }
        }
    }
    @Published var updatesPaused = false { didSet { client?.setUpdatesPaused(updatesPaused) } }
    @Published var viewOnly = false { didSet { client?.setViewOnly(viewOnly) } }
    @Published var clipboardSharing = true { didSet { client?.setClipboardEnabled(clipboardSharing) } }
    @Published var colorDepth: RFBColorDepth = .full {
        didSet { qualitySettingsDidChange(.colorDepth) }
    }
    @Published var compressionType: RFBCompressionType = .automatic {
        didSet {
            applyImageEncodingOptions()
            qualitySettingsDidChange(.compressionType)
        }
    }
    @Published var jpegQuality = 0 {
        didSet {
            applyImageEncodingOptions()
            qualitySettingsDidChange(.jpegQuality)
        }
    }
    @Published var compressionLevel = 6 {
        didSet {
            applyImageEncodingOptions()
            qualitySettingsDidChange(.compressionLevel)
        }
    }
    @Published var desktopScale = DesktopScale.fit
    @Published var selectedDisplay: RemoteDisplaySelection = .first
    @Published private(set) var remoteDisplays: [RFBScreen] = []
    @Published private(set) var status = "Not connected" { didSet { publishSessionState() } }
    @Published private(set) var remoteName = "" { didSet { publishSessionState() } }
    @Published private(set) var framebuffer: RFBFramebuffer?
    @Published private(set) var framebufferSnapshot: RFBFramebufferSnapshot?
    @Published private(set) var framebufferRevision = 0
    @Published private(set) var trafficReceivedBytes: UInt64 = 0
    @Published private(set) var trafficSentBytes: UInt64 = 0
    @Published private(set) var remoteCursor: RFBCursor?
    @Published private(set) var remotePointerPosition: (x: Int, y: Int)?
    @Published private(set) var supportsFileTransfer = false
    @Published private(set) var supportsFileTransferCompression = false
    @Published private(set) var supportsFileTransferMD5 = false
    @Published private(set) var fileTransferNeedsReconnect = false
    @Published var remotePath = "/"
    @Published var remotePathEntry = "/"
    @Published private(set) var requestedRemotePath = "/"
    @Published private(set) var remoteListDiagnostics = "No folder request yet."
    @Published private(set) var remoteFiles: [RFBRemoteFile] = []
    @Published private(set) var fileTransferError: String?
    @Published var selectedRemoteNames: Set<String> = []
    @Published var remoteSort: RemoteSortKey = .name
    @Published var remoteSortAscending = true
    @Published private(set) var transferStatus = ""
    @Published private(set) var fileTransferIndicator: FileTransferIndicatorState = .idle
    @Published private(set) var transferProgress = 0.0
    @Published private(set) var isPreparingTransfer = false
    @Published private(set) var isTransferProgressIndeterminate = false
    @Published private(set) var isLoadingRemoteFolder = false
    @Published private(set) var isTransferring = false
    @Published private(set) var canCancelTransfer = false
    @Published var alertMessage = ""
    @Published var showingAlert = false

    private var client: RFBClient?
    private var connectingTransport: RFBTCPTransport?
    private var sshTunnel: SSHTunnel?
    private var runTask: Task<Void, Never>?
    private var connectionHealthTask: Task<Void, Never>?
    private var automaticReconnectTask: Task<Void, Never>?
    private var automaticReconnectEligible = false
    private var activeSession = UUID()
    private var remoteListings: [String: [RFBRemoteFile]] = [:]
    private var pendingReplies: [PendingReply] = []
    private var uploadSizePreparationTask: Task<UInt64, any Error>?
    private var cancelTransferRequested = false
    private var transferTotalBytes: UInt64 = 0
    private var transferCompletedBytes: UInt64 = 0
    private var trafficBaseReceivedBytes: UInt64 = 0
    private var trafficBaseSentBytes: UInt64 = 0
    private var isApplyingProfileQualitySettings = false
    private let profilesDefaultsKey = "saved-connection-profiles-v1"

    init() {
        requireTLS = UserDefaults.standard.bool(forKey: "viewer-require-tls-v1")
        applyGlobalQualitySettings()
        guard let data = UserDefaults.standard.data(forKey: profilesDefaultsKey),
              let profiles = try? JSONDecoder().decode([SavedConnectionProfile].self, from: data) else { return }
        connectionProfiles = profiles.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private struct PendingReply {
        let id: UUID
        let matches: (RFBFileTransferReply) -> Bool
        let continuation: CheckedContinuation<RFBFileTransferReply, any Error>
        let poisonOnTimeout: Bool
        var timeoutTask: Task<Void, Never>?
    }

    var selectedRemoteFiles: [RFBRemoteFile] { sortedRemoteFiles.filter { selectedRemoteNames.contains($0.name) } }
    var selectedRemoteFile: RFBRemoteFile? { selectedRemoteFiles.count == 1 ? selectedRemoteFiles[0] : nil }
    var sortedRemoteFiles: [RFBRemoteFile] { sorted(remoteFiles) }

    var connectedClient: RFBClient? { client }

    private var estimatedDualDisplayLayout: [RFBScreen]? {
        guard let framebuffer, framebuffer.width.isMultiple(of: 2) else { return nil }
        let halfWidth = framebuffer.width / 2
        let perDisplayAspectRatio = Double(halfWidth) / Double(framebuffer.height)
        // TightVNC can provide one panoramic framebuffer without a monitor
        // layout. A common two-monitor desktop is two matching 4:3–16:10-ish
        // displays side by side; avoid guessing for ordinary single displays.
        guard (1.3...2.15).contains(perDisplayAspectRatio) else { return nil }
        return [
            RFBScreen(number: 1, rect: RFBRect(x: 0, y: 0, width: halfWidth, height: framebuffer.height)),
            RFBScreen(number: 2, rect: RFBRect(x: halfWidth, y: 0, width: framebuffer.width - halfWidth, height: framebuffer.height)),
        ]
    }

    private var displayLayout: [RFBScreen] {
        if remoteDisplays.count > 1 { return remoteDisplays }
        // Use the server's exact layout whenever it reports multiple screens.
        // Otherwise split only when the framebuffer shape strongly resembles
        // two equal displays arranged horizontally.
        return estimatedDualDisplayLayout ?? remoteDisplays
    }

    var displayLayoutIsEstimated: Bool {
        remoteDisplays.count < 2 && estimatedDualDisplayLayout != nil
    }

    var hasSecondDisplay: Bool { displayLayout.count > 1 }

    var selectedDisplayViewport: RFBRect? {
        guard let framebuffer else { return nil }
        let bounds = framebuffer.bounds
        let requested: RFBRect?
        switch selectedDisplay {
        case .first: requested = displayLayout.first?.rect
        case .second: requested = hasSecondDisplay ? displayLayout.dropFirst().first?.rect : nil
        case .all: requested = bounds
        }
        let clipped = (requested ?? bounds).intersection(bounds)
        return clipped.isEmpty ? bounds : clipped
    }

    private func publishSessionState() {
        SessionRegistry.shared.refresh(self)
    }

    func newConnectionDraft() {
        selectedProfileID = nil
        host = ""
        port = "5900"
        password = ""
        useSSHTunnel = false
        sshEndpoint = ""
        sshPort = "22"
    }

    func saveConnectionProfile() {
        let hostName = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostName.isEmpty, let portNumber = UInt16(port), portNumber > 0 else {
            showError("Enter a valid server address and port before saving a profile.")
            return
        }
        let selected = connectionProfiles.first(where: { $0.id == selectedProfileID })
        guard let name = askForText(
            title: selected == nil ? "Save Connection Profile" : "Update Connection Profile",
            prompt: "Profile name",
            initial: selected?.name ?? hostName
        ) else { return }

        if useSSHTunnel {
            let endpoint = sshEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !endpoint.isEmpty, !endpoint.hasPrefix("-"), !endpoint.contains(where: \.isWhitespace),
                  let tunnelPort = UInt16(sshPort), tunnelPort > 0 else {
                showError("Enter a valid SSH host and port before saving this profile.")
                return
            }
        }
        let profile = SavedConnectionProfile(
            id: selected?.id ?? UUID(), name: name, host: hostName, port: String(portNumber),
            useSSHTunnel: useSSHTunnel, sshEndpoint: sshEndpoint, sshPort: sshPort,
            colorDepth: selected?.colorDepth, compressionType: selected?.compressionType,
            jpegQuality: selected?.jpegQuality, compressionLevel: selected?.compressionLevel
        )
        do {
            try ProfilePasswordStore.set(password, for: profile.id)
            if let index = connectionProfiles.firstIndex(where: { $0.id == profile.id }) {
                connectionProfiles[index] = profile
            } else {
                connectionProfiles.append(profile)
            }
            connectionProfiles.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            persistConnectionProfiles()
            selectedProfileID = profile.id
        } catch {
            showError(error.localizedDescription)
        }
    }

    func removeSelectedConnectionProfile() {
        guard let selectedProfileID else { return }
        removeConnectionProfile(id: selectedProfileID)
    }

    func removeConnectionProfile(id: UUID) {
        guard let profile = connectionProfiles.first(where: { $0.id == id }),
              confirm(title: "Remove Connection Profile", message: "Remove the saved profile \(profile.name)?") else { return }
        do {
            try ProfilePasswordStore.remove(for: profile.id)
            connectionProfiles.removeAll { $0.id == profile.id }
            persistConnectionProfiles()
            if selectedProfileID == id { selectedProfileID = nil }
        } catch {
            showError(error.localizedDescription)
        }
    }

    private func apply(_ profile: SavedConnectionProfile) {
        host = profile.host
        port = profile.port
        useSSHTunnel = profile.useSSHTunnel ?? false
        sshEndpoint = profile.sshEndpoint ?? ""
        sshPort = profile.sshPort ?? "22"
        applyQualitySettings(from: profile)
        do {
            password = try ProfilePasswordStore.password(for: profile.id) ?? ""
        } catch {
            password = ""
            showError(error.localizedDescription)
        }
    }

    private func persistConnectionProfiles() {
        guard let data = try? JSONEncoder().encode(connectionProfiles) else { return }
        UserDefaults.standard.set(data, forKey: profilesDefaultsKey)
    }

    func exportConnectionProfiles() {
        guard !isArchivingProfiles else { return }
        let panel = NSSavePanel()
        panel.title = "Export Address Book"
        panel.nameFieldStringValue = "ClusterVNC.kdbx"
        panel.allowedContentTypes = [UTType(filenameExtension: "kdbx") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url,
              let masterPassword = promptArchivePassword(confirm: true) else { return }
        do {
            let passwords = try ProfilePasswordStore.passwords(for: connectionProfiles.map(\.id))
            let records = connectionProfiles.map {
                ArchivedConnection(profile: $0, password: passwords[$0.id] ?? "")
            }
            isArchivingProfiles = true
            Task {
                defer { isArchivingProfiles = false }
                do {
                    let data = try await Task.detached(priority: .userInitiated) {
                        try KeePassArchive.encode(records, password: masterPassword)
                    }.value
                    try data.write(to: url, options: .atomic)
                    let alert = NSAlert()
                    alert.messageText = "Address Book Exported"
                    alert.informativeText = "Saved \(records.count) connection(s) to \(url.lastPathComponent)."
                    KeePassDialogIcon.install(on: alert, exporting: true)
                    alert.runModal()
                } catch { showArchiveError(error.localizedDescription, exporting: true) }
            }
        } catch { showArchiveError(error.localizedDescription, exporting: true) }
    }

    func importConnectionProfiles() {
        guard !isArchivingProfiles else { return }
        let panel = NSOpenPanel()
        panel.title = "Import Address Book"
        panel.allowedContentTypes = [UTType(filenameExtension: "kdbx") ?? .data]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let masterPassword = promptArchivePassword(confirm: false) else { return }
        isArchivingProfiles = true
        Task {
            defer { isArchivingProfiles = false }
            do {
                let records = try await Task.detached(priority: .userInitiated) {
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    guard size <= 64 * 1024 * 1024 else { throw KeePassArchive.Failure.fileTooLarge }
                    return try KeePassArchive.decode(Data(contentsOf: url), password: masterPassword)
                }.value
                let choice = NSAlert()
                choice.messageText = "Import \(records.count) connection(s)?"
                choice.informativeText = "Add these connections to the address book, or replace all existing connections."
                choice.addButton(withTitle: "Add")
                choice.addButton(withTitle: "Replace All")
                choice.addButton(withTitle: "Cancel")
                KeePassDialogIcon.install(on: choice, exporting: false)
                let response = choice.runModal()
                guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else { return }
                try commitImportedProfiles(records, replacing: response == .alertSecondButtonReturn)
                let success = NSAlert()
                success.messageText = "Address Book Imported"
                success.informativeText = "Imported \(records.count) connection(s)."
                KeePassDialogIcon.install(on: success, exporting: false)
                success.runModal()
            } catch { showArchiveError(error.localizedDescription, exporting: false) }
        }
    }

    private func commitImportedProfiles(_ records: [ArchivedConnection], replacing: Bool) throws {
        let oldProfiles = connectionProfiles
        let merged = (replacing ? [] : oldProfiles) + records.map(\.profile)
        let sorted = merged.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let encoded = try JSONEncoder().encode(sorted)
        var stored: [UUID] = []
        do {
            for record in records {
                try ProfilePasswordStore.set(record.password, for: record.profile.id)
                stored.append(record.profile.id)
            }
        } catch {
            for id in stored { try? ProfilePasswordStore.remove(for: id) }
            throw error
        }
        if replacing { newConnectionDraft() }
        connectionProfiles = sorted
        UserDefaults.standard.set(encoded, forKey: profilesDefaultsKey)
        if replacing {
            for old in oldProfiles { try? ProfilePasswordStore.remove(for: old.id) }
        }
    }

    private func promptArchivePassword(confirm: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = confirm ? "Protect KeePass Database" : "Unlock KeePass Database"
        alert.addButton(withTitle: confirm ? "Export" : "Unlock")
        alert.addButton(withTitle: "Cancel")
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: confirm ? 68 : 30))
        let first = NSSecureTextField(frame: NSRect(x: 0, y: confirm ? 38 : 3, width: 300, height: 24))
        first.placeholderString = "Database password"
        first.setAccessibilityLabel("Database password")
        accessory.addSubview(first)
        let second = NSSecureTextField(frame: NSRect(x: 0, y: 3, width: 300, height: 24))
        second.placeholderString = "Confirm password"
        second.setAccessibilityLabel("Confirm password")
        if confirm {
            accessory.addSubview(second)
            first.nextKeyView = second
        }
        alert.accessoryView = accessory
        KeePassDialogIcon.install(on: alert, exporting: confirm)
        while true {
            alert.layout()
            alert.window.initialFirstResponder = first
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            if first.stringValue.isEmpty {
                alert.informativeText = "Enter a password to protect the database."
            } else if confirm && first.stringValue != second.stringValue {
                alert.informativeText = "Passwords do not match. Please try again."
                second.stringValue = ""
            } else {
                return first.stringValue
            }
        }
    }

    private func showArchiveError(_ message: String, exporting: Bool) {
        let alert = NSAlert()
        alert.messageText = exporting ? "Export Failed" : "Import Failed"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        KeePassDialogIcon.install(on: alert, exporting: exporting)
        alert.runModal()
    }

    private func applyGlobalQualitySettings() {
        applyQualitySettings(from: nil)
    }

    private func applyQualitySettings(from profile: SavedConnectionProfile?) {
        isApplyingProfileQualitySettings = true
        defer { isApplyingProfileQualitySettings = false }

        colorDepth = .full
        compressionType = .automatic
        jpegQuality = 0
        compressionLevel = 6

        if let rawValue = UserDefaults.standard.object(forKey: "viewer-color-depth-v1") as? Int,
           let savedDepth = RFBColorDepth(rawValue: rawValue) {
            colorDepth = savedDepth
        }
        if let rawValue = UserDefaults.standard.string(forKey: "viewer-compression-type-v1"),
           let savedCompressionType = RFBCompressionType(rawValue: rawValue) {
            compressionType = savedCompressionType
        }
        if let value = UserDefaults.standard.object(forKey: "viewer-jpeg-quality-v1") as? Int,
           (0...9).contains(value) {
            jpegQuality = value
        }
        if let value = UserDefaults.standard.object(forKey: "viewer-compression-level-v1") as? Int,
           (0...9).contains(value) {
            compressionLevel = value
        }

        if let rawValue = profile?.colorDepth, let value = RFBColorDepth(rawValue: rawValue) {
            colorDepth = value
        }
        if let rawValue = profile?.compressionType, let value = RFBCompressionType(rawValue: rawValue) {
            compressionType = value
        }
        if let value = profile?.jpegQuality, (0...9).contains(value) {
            jpegQuality = value
        }
        if let value = profile?.compressionLevel, (0...9).contains(value) {
            compressionLevel = value
        }
    }

    private func qualitySettingsDidChange(_ setting: QualitySetting) {
        guard !isApplyingProfileQualitySettings else { return }

        if status.hasPrefix("Connected ·"),
           let selectedProfileID,
           let index = connectionProfiles.firstIndex(where: { $0.id == selectedProfileID }) {
            switch setting {
            case .colorDepth: connectionProfiles[index].colorDepth = colorDepth.rawValue
            case .compressionType: connectionProfiles[index].compressionType = compressionType.rawValue
            case .jpegQuality: connectionProfiles[index].jpegQuality = jpegQuality
            case .compressionLevel: connectionProfiles[index].compressionLevel = compressionLevel
            }
            persistConnectionProfiles()
            return
        }

        switch setting {
        case .colorDepth:
            UserDefaults.standard.set(colorDepth.rawValue, forKey: "viewer-color-depth-v1")
        case .compressionType:
            UserDefaults.standard.set(compressionType.rawValue, forKey: "viewer-compression-type-v1")
        case .jpegQuality:
            UserDefaults.standard.set(jpegQuality, forKey: "viewer-jpeg-quality-v1")
        case .compressionLevel:
            UserDefaults.standard.set(compressionLevel, forKey: "viewer-compression-level-v1")
        }
    }

    func connect() {
        beginConnectionAttempt(isAutomatic: false)
    }

    private func beginConnectionAttempt(isAutomatic: Bool) {
        let hostName = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostName.isEmpty, let portNumber = UInt16(port), portNumber > 0 else {
            if !isAutomatic { showError("Enter a valid server address and port.") }
            return
        }
        let tunnelEndpoint = sshEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !useSSHTunnel || (!tunnelEndpoint.isEmpty && !tunnelEndpoint.hasPrefix("-")
            && !tunnelEndpoint.contains(where: \.isWhitespace) && UInt16(sshPort).map({ $0 > 0 }) == true) else {
            if !isAutomatic { showError("Enter a valid SSH host and port, or turn off the SSH tunnel.") }
            return
        }
        if !isAutomatic {
            cancelAutomaticReconnect(resetEligibility: true)
        }
        stopConnectionResources()
        if !isAutomatic {
            trafficBaseReceivedBytes = 0
            trafficBaseSentBytes = 0
            trafficReceivedBytes = 0
            trafficSentBytes = 0
        }
        SessionRegistry.shared.register(self)
        let token = UUID()
        activeSession = token
        status = useSSHTunnel ? "Starting SSH tunnel to \(tunnelEndpoint)…" : "Connecting to \(hostName)…"
        let secret = password.isEmpty ? nil : password
        let tunnelEnabled = useSSHTunnel
        let tunnelPort = UInt16(sshPort) ?? 22

        Task { [weak self] in
            do {
                var transportHost = hostName
                var transportPort = portNumber
                if tunnelEnabled {
                    let tunnel = try SSHTunnel.start(sshEndpoint: tunnelEndpoint, sshPort: tunnelPort, targetHost: hostName, targetPort: portNumber)
                    guard let self, self.activeSession == token else { tunnel.stop(); return }
                    self.sshTunnel = tunnel
                    try await Task.sleep(for: .milliseconds(350))
                    guard self.activeSession == token else {
                        tunnel.stop()
                        if self.sshTunnel === tunnel { self.sshTunnel = nil }
                        return
                    }
                    guard tunnel.isRunning else {
                        self.sshTunnel = nil
                        throw SSHTunnelError.exitedError
                    }
                    transportHost = "127.0.0.1"
                    transportPort = tunnel.localPort
                    self.status = "Connecting through SSH to \(hostName)…"
                }
                let transport = RFBTCPTransport(host: transportHost, port: transportPort)
                guard let self, self.activeSession == token else { transport.close(); return }
                self.connectingTransport = transport
                try await transport.connect()
                guard self.activeSession == token else { transport.close(); return }
                self.connectingTransport = nil
                var configuration = RFBClient.Configuration()
                configuration.password = secret
                configuration.colorDepth = self.colorDepth
                configuration.encodings = self.compressionType.encodings
                configuration.requireTLS = self.requireTLS
                configuration.jpegQuality = self.compressionType.supportsJPEG && self.jpegQuality > 0 ? self.jpegQuality : nil
                configuration.compressionLevel = self.compressionType.supportsCompression ? self.compressionLevel : nil
                configuration.shared = true
                let newClient = RFBClient(transport: transport, configuration: configuration)
                newClient.setViewOnly(self.viewOnly)
                newClient.setClipboardEnabled(self.clipboardSharing)
                self.client = newClient
                self.status = "Negotiating RFB session…"
                self.runTask = Task { [weak self, newClient] in
                    let (events, continuation) = AsyncStream<RFBEvent>.makeStream()
                    let consumer = Task { @MainActor [weak self] in
                        for await event in events {
                            self?.receive(event, session: token)
                        }
                    }
                    do {
                        try await newClient.run { event in
                            _ = continuation.yield(event)
                        }
                        continuation.finish()
                        await consumer.value
                        self?.finishSession(token, error: nil)
                    } catch {
                        continuation.finish()
                        await consumer.value
                        self?.finishSession(token, error: error)
                    }
                }
            } catch {
                self?.finishSession(token, error: error)
            }
        }
    }

    func disconnect() {
        cancelAutomaticReconnect(resetEligibility: true)
        stopConnectionResources()
        status = "Not connected"
    }

    private func stopConnectionResources() {
        if canCancelTransfer { fileTransferIndicator = .failed }
        activeSession = UUID()
        uploadSizePreparationTask?.cancel()
        uploadSizePreparationTask = nil
        connectionHealthTask?.cancel()
        connectionHealthTask = nil
        connectingTransport?.close()
        connectingTransport = nil
        sshTunnel?.stop()
        sshTunnel = nil
        if let client { commitTrafficCounters(from: client) }
        client?.close()
        client = nil
        runTask?.cancel()
        runTask = nil
        framebuffer = nil
        framebufferSnapshot = nil
        framebufferRevision += 1
        remoteDisplays = []
        selectedDisplay = .first
        remoteCursor = nil
        remotePointerPosition = nil
        remoteName = ""
        supportsFileTransfer = false
        supportsFileTransferCompression = false
        supportsFileTransferMD5 = false
        fileTransferNeedsReconnect = false
        remoteFiles = []
        fileTransferError = nil
        isLoadingRemoteFolder = false
        isTransferring = false
        isPreparingTransfer = false
        canCancelTransfer = false
        cancelTransferRequested = false
        isTransferProgressIndeterminate = false
        transferProgress = 0
        transferCompletedBytes = 0
        transferTotalBytes = 0
        remoteListings = [:]
        selectedRemoteNames = []
        failPendingReplies(RFBError.connectionClosed)
    }

    func refreshRemote() {
        requestRemoteFolder(remotePath)
    }

    var canGoBackFromRemoteError: Bool {
        remoteListings[remotePath] != nil || requestedRemotePath != "/"
    }

    func goBackFromRemoteError() {
        guard !isTransferring, fileTransferError != nil else { return }
        if let previous = remoteListings[remotePath] {
            remoteFiles = previous
            remotePathEntry = remotePath
            requestedRemotePath = remotePath
            selectedRemoteNames = []
            fileTransferError = nil
            return
        }
        let components = requestedRemotePath.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty else { return }
        let parent = components.dropLast().joined(separator: "/")
        openRemotePath(parent.isEmpty ? "/" : "/" + parent)
    }

    private func requestRemoteFolder(_ path: String) {
        guard supportsFileTransfer, !fileTransferNeedsReconnect, !isTransferring else { return }
        let requestedPath = path
        requestedRemotePath = requestedPath
        fileTransferError = nil
        remoteFiles = []
        selectedRemoteNames = []
        isLoadingRemoteFolder = true
        isTransferring = true
        Task {
            defer {
                isLoadingRemoteFolder = false
                isTransferring = false
            }
            await loadRemoteFolder(requestedPath)
        }
    }

    func openRemotePath(_ path: String) {
        guard supportsFileTransfer, !fileTransferNeedsReconnect, !isTransferring else { return }
        let normalizedPath = Self.normalizedRemotePath(path)
        remotePathEntry = normalizedPath
        requestRemoteFolder(normalizedPath)
    }

    func openSelectedFolder() {
        guard !isTransferring, let item = selectedRemoteFile, item.isDirectory else { return }
        openRemoteFolder(item)
    }

    func openRemoteFolder(_ item: RFBRemoteFile) {
        guard !isTransferring, item.isDirectory,
              remoteFiles.contains(where: { $0.name == item.name && $0.isDirectory }) else { return }
        selectedRemoteNames = [item.name]
        openRemotePath(remoteJoin(remotePath, item.name))
    }

    func goToParentFolder() {
        guard !isTransferring, remotePath != "/" else { return }
        let components = remotePath.split(separator: "/", omittingEmptySubsequences: true)
        guard components.count > 1 else {
            openRemotePath("/")
            return
        }
        let parentComponents = components.dropLast().joined(separator: "/")
        openRemotePath("/" + parentComponents)
    }

    func createRemoteFolder() {
        guard let name = askForText(title: "New Remote Folder", prompt: "Folder name") else { return }
        guard !isTransferring else { return }
        let target = remoteJoin(remotePath, name)
        isTransferring = true
        Task {
            defer { isTransferring = false; refreshRemote() }
            do {
                let created = try await ensureRemoteDirectory(target)
                transferStatus = created ? "Created \(name)" : "\(name) already exists"
            } catch { showError(error.localizedDescription) }
        }
    }

    func renameSelectedRemoteItem() {
        guard let item = selectedRemoteFile,
              let name = askForText(title: "Rename Remote Item", prompt: "New name", initial: item.name),
              name != item.name else { return }
        guard !isTransferring else { return }
        isTransferring = true
        Task {
            defer { isTransferring = false; refreshRemote() }
            do {
                _ = try await transact(.rename(from: remoteJoin(remotePath, item.name), to: remoteJoin(remotePath, name)), matching: { if case .itemRenamed = $0 { true } else { false } })
                selectedRemoteNames = []
                transferStatus = "Renamed to \(name)"
            } catch { showError(error.localizedDescription) }
        }
    }

    func deleteSelectedRemoteItem() {
        let items = selectedRemoteFiles
        guard !items.isEmpty else { return }
        let message = items.count == 1
            ? (items[0].isDirectory ? "Delete \(items[0].name) and all of its contents?" : "Delete \(items[0].name)?")
            : "Delete the selected \(items.count) remote items? Folder contents will also be deleted."
        guard confirm(title: "Delete Remote Item", message: message) else { return }
        guard !isTransferring else { return }
        isTransferring = true
        Task {
            defer { isTransferring = false; refreshRemote() }
            do {
                for item in items {
                    try await deleteRemoteTree(remoteJoin(remotePath, item.name), isDirectory: item.isDirectory)
                }
                selectedRemoteNames = []
                transferStatus = "Deleted \(items.count) item(s)"
            } catch { showError(error.localizedDescription) }
        }
    }

    func chooseUpload() {
        guard supportsFileTransfer, !isTransferring else { return }
        let panel = NSOpenPanel()
        panel.title = "Upload to \(remotePath)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        uploadLocalItems(panel.urls)
    }

    func uploadLocalItems(_ urls: [URL]) {
        guard supportsFileTransfer, !fileTransferNeedsReconnect, fileTransferError == nil, !isTransferring, !urls.isEmpty else { return }
        let scopedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
        isTransferring = true
        canCancelTransfer = true
        cancelTransferRequested = false
        fileTransferIndicator = .transferring
        Task {
            defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }
            await upload(urls)
        }
    }

    func showFileDropError(_ message: String) {
        fileTransferIndicator = .failed
        showError(message)
    }

    func cancelTransfer() {
        guard canCancelTransfer else { return }
        cancelTransferRequested = true
        uploadSizePreparationTask?.cancel()
        transferStatus = isPreparingTransfer ? "Stopping preparation…" : "Stopping after the current file-transfer request…"
    }

    func sendControlAltDelete() {
        sendKeySequence([0xFFE3, 0xFFE9, 0xFFFF])
    }

    func sendKeySequence(_ keysyms: [UInt32]) {
        guard !viewOnly, let client, !keysyms.isEmpty else { return }
        for keysym in keysyms { client.key(keysym, down: true) }
        for keysym in keysyms.reversed() { client.key(keysym, down: false) }
    }

    func chooseDownload() {
        guard !isTransferring else { return }
        let items = selectedRemoteFiles
        guard !items.isEmpty else { return }
        let singleFile = items.count == 1 && !items[0].isDirectory
        let destinationFolder: URL
        let singleFileTarget: URL?
        if singleFile {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = items[0].name
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let target = panel.url else { return }
            destinationFolder = target.deletingLastPathComponent()
            singleFileTarget = target
        } else {
            let panel = NSOpenPanel()
            panel.title = "Choose download destination"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let folder = panel.url else { return }
            destinationFolder = folder
            singleFileTarget = nil
        }
        isTransferring = true
        canCancelTransfer = true
        cancelTransferRequested = false
        fileTransferIndicator = .transferring
        Task { await downloadItems(items, to: destinationFolder, singleFileTarget: singleFileTarget) }
    }

    func downloadSelected(to directory: URL) {
        downloadRemoteItems(named: selectedRemoteNames, to: directory)
    }

    func downloadRemoteItems(named names: Set<String>, to directory: URL) {
        guard supportsFileTransfer, !fileTransferNeedsReconnect, fileTransferError == nil, !isTransferring else { return }
        let items = sortedRemoteFiles.filter { names.contains($0.name) }
        guard !items.isEmpty, items.count == names.count else { return }
        isTransferring = true
        canCancelTransfer = true
        cancelTransferRequested = false
        fileTransferIndicator = .transferring
        Task { await downloadItems(items, to: directory, singleFileTarget: nil) }
    }

    private func receive(_ event: RFBEvent, session: UUID) {
        guard activeSession == session else { return }
        switch event {
        case .connected(let info):
            automaticReconnectEligible = true
            if automaticReconnectTask != nil {
                automaticReconnectTask?.cancel()
                automaticReconnectTask = nil
            }
            remoteName = info.name
            supportsFileTransfer = info.supportsTightFileTransfer
            supportsFileTransferMD5 = info.supportsTightFileTransferMD5
            client?.setViewOnly(viewOnly)
            client?.setClipboardEnabled(clipboardSharing)
            client?.setUpdatesPaused(updatesPaused)
            status = "Connected · \(info.width) × \(info.height)"
            startConnectionHealthMonitor(session: session)
            if supportsFileTransfer {
                isTransferring = true
                Task { await negotiateFileTransfer(session: session) }
            }
        case .resized(let frame):
            framebuffer = frame
            framebufferSnapshot = nil
            framebufferRevision += 1
            if status.hasPrefix("Connected ·") {
                status = "Connected · \(frame.width) × \(frame.height)"
            }
        case .screens(let screens):
            let validScreens = screens.filter { screen in
                guard let framebuffer else { return !screen.rect.isEmpty }
                return !screen.rect.intersection(framebuffer.bounds).isEmpty
            }
            remoteDisplays = validScreens
            if selectedDisplay == .second, !hasSecondDisplay { selectedDisplay = .first }
        case .updated(let frame, let snapshot, _):
            framebuffer = frame
            framebufferSnapshot = snapshot
            framebufferRevision += 1
            client?.framebufferConsumed()
        case .clipboard(let text):
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        case .desktopName(let name): remoteName = name
        case .cursor(let cursor): remoteCursor = cursor
        case .pointer(let x, let y): remotePointerPosition = (x, y)
        case .bell: NSSound.beep()
        case .fileTransfer(let reply): receive(reply)
        }
    }

    private func finishSession(_ token: UUID, error: (any Error)?) {
        guard activeSession == token else { return }
        if canCancelTransfer { fileTransferIndicator = .failed }
        connectionHealthTask?.cancel()
        connectionHealthTask = nil
        sshTunnel?.stop()
        sshTunnel = nil
        if let client { commitTrafficCounters(from: client) }
        client = nil
        runTask = nil
        supportsFileTransfer = false
        supportsFileTransferCompression = false
        supportsFileTransferMD5 = false
        isLoadingRemoteFolder = false
        isTransferProgressIndeterminate = false
        if let error {
            status = automaticReconnectEligible
                ? "Connection interrupted · reconnecting…"
                : "Disconnected: \(error.localizedDescription)"
            if !automaticReconnectEligible && !(error is CancellationError) && !(error as? RFBError == .connectionClosed) {
                showError(error.localizedDescription)
            }
        } else {
            status = automaticReconnectEligible ? "Connection interrupted · reconnecting…" : "Disconnected"
        }
        failPendingReplies(error ?? RFBError.connectionClosed)
        if automaticReconnectEligible { startAutomaticReconnect() }
    }

    private func startConnectionHealthMonitor(session: UUID) {
        connectionHealthTask?.cancel()
        connectionHealthTask = Task { [weak self] in
            var lastServerTimestamp: UInt64?
            var lastActivityObserved = ContinuousClock.now
            var lastProbe = ContinuousClock.now
            var wasPaused = false
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) }
                catch { return }
                guard let self, self.activeSession == session, let client = self.client else { return }
                self.updateTrafficCounters(from: client)
                let now = ContinuousClock.now
                let receivedAt = client.lastServerDataUptimeNanoseconds
                if lastServerTimestamp == nil {
                    lastServerTimestamp = receivedAt
                    lastActivityObserved = now
                    lastProbe = now
                } else if receivedAt != lastServerTimestamp {
                    lastServerTimestamp = receivedAt
                    lastActivityObserved = now
                    lastProbe = now
                    wasPaused = false
                }

                if self.updatesPaused {
                    wasPaused = true
                    continue
                }
                if wasPaused {
                    wasPaused = false
                    lastActivityObserved = now
                    lastProbe = now
                    continue
                }

                // A file transfer can spend more than the desktop heartbeat
                // interval writing or verifying a large file on the server.
                // Its individual requests have their own bounded timeouts.
                if self.canCancelTransfer {
                    lastActivityObserved = now
                    if self.pendingReplies.isEmpty, now - lastProbe >= .seconds(2) {
                        lastProbe = now
                        client.probeServerActivity()
                    }
                    continue
                }

                let silence = now - lastActivityObserved
                if silence >= .seconds(10) {
                    self.status = "No server data for 10 seconds · reconnecting…"
                    client.close()
                    return
                }
                if !self.isTransferring, silence >= .seconds(2), now - lastProbe >= .seconds(2) {
                    lastProbe = now
                    client.probeServerActivity()
                }
            }
        }
    }

    private func updateTrafficCounters(from client: RFBClient) {
        let counters = client.trafficCounters
        trafficReceivedBytes = saturatedAdd(trafficBaseReceivedBytes, counters.receivedBytes)
        trafficSentBytes = saturatedAdd(trafficBaseSentBytes, counters.sentBytes)
    }

    private func commitTrafficCounters(from client: RFBClient) {
        updateTrafficCounters(from: client)
        trafficBaseReceivedBytes = trafficReceivedBytes
        trafficBaseSentBytes = trafficSentBytes
    }

    private func startAutomaticReconnect() {
        guard automaticReconnectEligible, automaticReconnectTask == nil else { return }
        automaticReconnectTask = Task { [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            for attempt in 1...10 {
                guard !Task.isCancelled, self.automaticReconnectEligible else { return }
                // This interval ends when the next attempt is due. After the
                // fifth attempt, switch to the slower 15-second cadence.
                let interval: Duration = attempt < 5 ? .seconds(5) : .seconds(15)
                let startedAt = ContinuousClock.now
                self.beginConnectionAttempt(isAutomatic: true)
                let token = self.activeSession
                if self.status.hasPrefix("Connecting") || self.status.hasPrefix("Starting") || self.status.hasPrefix("Negotiating") {
                    self.status = "Reconnecting · attempt \(attempt)/10…"
                }
                let deadline = startedAt.advanced(by: interval)

                while !Task.isCancelled, self.automaticReconnectEligible {
                    if self.status.hasPrefix("Connected ·") {
                        self.automaticReconnectTask = nil
                        return
                    }
                    if self.activeSession != token || !self.isConnectionInProgress { break }
                    let remaining = deadline - ContinuousClock.now
                    if remaining <= .zero { break }
                    do { try await Task.sleep(for: min(remaining, .milliseconds(150))) }
                    catch { return }
                }

                guard !Task.isCancelled, self.automaticReconnectEligible else { return }
                if self.activeSession == token, self.isConnectionInProgress {
                    self.stopConnectionResources()
                    self.status = "Reconnect attempt \(attempt)/10 timed out"
                }
                let remaining = deadline - ContinuousClock.now
                if remaining > .zero {
                    do { try await Task.sleep(for: remaining) }
                    catch { return }
                }
            }
            guard self.automaticReconnectEligible else { return }
            self.automaticReconnectEligible = false
            self.status = "Disconnected · automatic reconnect stopped after 10 attempts"
            self.automaticReconnectTask = nil
        }
    }

    private var isConnectionInProgress: Bool {
        status.hasPrefix("Starting") || status.hasPrefix("Connecting") || status.hasPrefix("Negotiating")
            || status.hasPrefix("Reconnecting")
    }

    private func cancelAutomaticReconnect(resetEligibility: Bool) {
        automaticReconnectTask?.cancel()
        automaticReconnectTask = nil
        if resetEligibility { automaticReconnectEligible = false }
    }

    private func negotiateFileTransfer(session: UUID) async {
        do {
            let reply = try await transact(.compressionSupport, matching: {
                if case .compressionSupported = $0 { true } else { false }
            })
            guard activeSession == session else { return }
            if case .compressionSupported(let supported) = reply {
                supportsFileTransferCompression = supported
            }
        } catch {
            // Compression negotiation is optional; retain compatibility with
            // servers that implement file transfer but not this request.
            guard activeSession == session else { return }
            supportsFileTransferCompression = false
        }
        guard activeSession == session else { return }
        isTransferring = false
        if selectedPane == "files" { refreshRemote() }
    }

    private func remoteMD5(path: String, offset: UInt64, length: UInt64) async throws -> Data {
        guard supportsFileTransferMD5 else { throw TransferFailure.remote("This server does not advertise TightVNC MD5 verification.") }
        let reply = try await transact(.md5(path: path, offset: offset, length: length), matching: {
            if case .md5 = $0 { true } else { false }
        })
        guard case .md5(let digest) = reply else { throw RFBError.protocolViolation("unexpected TightVNC MD5 reply") }
        return digest
    }

    private func checkTransferCancellation() throws {
        if cancelTransferRequested { throw TransferFailure.cancelled }
    }

    private func checkTransferSession(_ session: UUID) throws {
        guard activeSession == session, client != nil else { throw RFBError.connectionClosed }
        try checkTransferCancellation()
    }

    private func applyImageEncodingOptions() {
        client?.setImageEncodingOptions(
            jpegQuality: compressionType.supportsJPEG && jpegQuality > 0 ? jpegQuality : nil,
            compressionLevel: compressionType.supportsCompression ? compressionLevel : nil,
            encodingTypes: compressionType.encodings
        )
    }

    private func receive(_ reply: RFBFileTransferReply) {
        guard !fileTransferNeedsReconnect else { return }
        if let index = pendingReplies.firstIndex(where: { $0.matches(reply) }) {
            let waiter = pendingReplies.remove(at: index)
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(returning: reply)
        }
    }

    private func transact(_ request: RFBFileTransferRequest, matching expected: @escaping (RFBFileTransferReply) -> Bool) async throws -> RFBFileTransferReply {
        guard !fileTransferNeedsReconnect else { throw TransferFailure.desynchronized }
        let reply = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RFBFileTransferReply, any Error>) in
            let accepts: (RFBFileTransferReply) -> Bool = { reply in
                if case .failed = reply { return true }
                return expected(reply)
            }
            guard let client else { continuation.resume(throwing: RFBError.connectionClosed); return }
            let id = UUID()
            let poisonOnTimeout: Bool
            if case .compressionSupport = request { poisonOnTimeout = false }
            else { poisonOnTimeout = true }
            pendingReplies.append(PendingReply(id: id, matches: accepts, continuation: continuation, poisonOnTimeout: poisonOnTimeout, timeoutTask: nil))
            do {
                try client.sendFileTransferRequest(request)
            } catch {
                if let index = pendingReplies.firstIndex(where: { $0.id == id }) {
                    let pending = pendingReplies.remove(at: index)
                    pending.continuation.resume(throwing: error)
                }
                return
            }
            let timeoutSeconds: Int64
            if case .md5(_, _, let length) = request {
                // Slow disks may need several minutes to hash a multi-GB file.
                timeoutSeconds = Int64(max(60, min(3_600, length / (1 << 20))))
            } else {
                timeoutSeconds = 60
            }
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(timeoutSeconds)) }
                catch { return }
                self?.timeoutReply(id, poisonOnTimeout: poisonOnTimeout)
            }
            if let index = pendingReplies.firstIndex(where: { $0.id == id }) {
                pendingReplies[index].timeoutTask = timeout
            }
        }
        if case .failed(let reason) = reply { throw TransferFailure.remote(reason) }
        return reply
    }

    private func timeoutReply(_ id: UUID, poisonOnTimeout: Bool) {
        guard let index = pendingReplies.firstIndex(where: { $0.id == id }) else { return }
        let waiter = pendingReplies.remove(at: index)
        let error = TransferFailure.timeout
        if poisonOnTimeout || waiter.poisonOnTimeout {
            fileTransferNeedsReconnect = true
            let stranded = pendingReplies
            pendingReplies.removeAll()
            stranded.forEach { $0.timeoutTask?.cancel(); $0.continuation.resume(throwing: TransferFailure.desynchronized) }
        }
        waiter.continuation.resume(throwing: error)
    }

    private func failPendingReplies(_ error: any Error) {
        let pending = pendingReplies
        pendingReplies.removeAll()
        pending.forEach { $0.timeoutTask?.cancel(); $0.continuation.resume(throwing: error) }
    }

    private func loadRemoteFolder(_ path: String) async {
        guard supportsFileTransfer else { return }
        remoteListDiagnostics = "Request: \(path)\nWaiting for server reply."
        do {
            let level: UInt8 = supportsFileTransferCompression ? 1 : 0
            let reply = try await transact(.list(path: path, compressionLevel: level), matching: { if case .fileList = $0 { true } else { false } })
            guard case .fileList(let entries) = reply else { return }
            let ordered = sorted(entries)
            remoteListings[path] = ordered
            remotePath = path
            remotePathEntry = path
            remoteFiles = ordered
            remoteListDiagnostics = "Request: \(path)\nReply: \(entries.count) items\nNames: " + entries.prefix(20).map(\.name).joined(separator: ", ")
        } catch {
            fileTransferError = error.localizedDescription
            remoteListDiagnostics = "Request: \(path)\nError: \(error.localizedDescription)"
        }
    }

    func copyRemoteListDiagnostics() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(remoteListDiagnostics, forType: .string)
    }

    private func remoteList(_ path: String) async throws -> [RFBRemoteFile] {
        let level: UInt8 = supportsFileTransferCompression ? 1 : 0
        let reply = try await transact(.list(path: path, compressionLevel: level), matching: { if case .fileList = $0 { true } else { false } })
        guard case .fileList(let files) = reply else { return [] }
        remoteListings[path] = files
        return files
    }

    private func sorted(_ files: [RFBRemoteFile]) -> [RFBRemoteFile] {
        files.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            let comparison: ComparisonResult
            switch remoteSort {
            case .name:
                comparison = lhs.name.localizedStandardCompare(rhs.name)
            case .size:
                comparison = lhs.size == rhs.size ? .orderedSame : (lhs.size < rhs.size ? .orderedAscending : .orderedDescending)
            case .modified:
                comparison = lhs.modificationTimeMilliseconds == rhs.modificationTimeMilliseconds
                    ? .orderedSame
                    : (lhs.modificationTimeMilliseconds < rhs.modificationTimeMilliseconds ? .orderedAscending : .orderedDescending)
            }
            if comparison == .orderedSame { return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
            return remoteSortAscending ? comparison == .orderedAscending : comparison == .orderedDescending
        }
    }

    private func deleteRemoteTree(_ path: String, isDirectory: Bool) async throws {
        if isDirectory {
            let entries = try await remoteList(path)
            for entry in entries {
                try await deleteRemoteTree(remoteJoin(path, entry.name), isDirectory: entry.isDirectory)
            }
        }
        _ = try await transact(.remove(path: path), matching: { if case .itemRemoved = $0 { true } else { false } })
    }

    private func upload(_ urls: [URL]) async {
        let session = activeSession
        transferProgress = 0
        transferCompletedBytes = 0
        transferTotalBytes = 0
        defer {
            if activeSession == session {
                uploadSizePreparationTask = nil
                isPreparingTransfer = false
                isTransferProgressIndeterminate = false
                isTransferring = false
                canCancelTransfer = false
                cancelTransferRequested = false
                transferProgress = 0
                transferCompletedBytes = 0
                transferTotalBytes = 0
                refreshRemote()
            }
        }
        do {
            isPreparingTransfer = true
            transferStatus = "Preparing upload…"
            let preparation = Task.detached(priority: .utility) {
                var total: UInt64 = 0
                for url in urls {
                    try Task.checkCancellation()
                    total = saturatedAdd(total, try localTransferSize(url))
                }
                return total
            }
            uploadSizePreparationTask = preparation
            let totalBytes = try await preparation.value
            guard activeSession == session else { return }
            uploadSizePreparationTask = nil
            transferTotalBytes = totalBytes
            isPreparingTransfer = false
            var uploadedBytes: UInt64 = 0
            for url in urls {
                try checkTransferCancellation()
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
                if values.isSymbolicLink == true { continue }
                if values.isDirectory == true {
                    let target = remoteJoin(remotePath, url.lastPathComponent)
                    try await ensureRemoteDirectory(target)
                    let root = url.standardizedFileURL
                    let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
                    var enumerationError: Error?
                    guard let enumerator = FileManager.default.enumerator(
                        at: root,
                        includingPropertiesForKeys: keys,
                        options: [],
                        errorHandler: { _, error in
                            enumerationError = error
                            return false
                        }
                    ) else {
                        throw TransferFailure.local("Could not enumerate local folder \(root.path).")
                    }
                    while let child = enumerator.nextObject() as? URL {
                        let relative = String(child.standardizedFileURL.path.dropFirst(root.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        guard !relative.isEmpty else { continue }
                        let childValues = try child.resourceValues(forKeys: Set(keys))
                        if childValues.isSymbolicLink == true {
                            enumerator.skipDescendants()
                            continue
                        }
                        let destination = relative.split(separator: "/").reduce(target) { remoteJoin($0, String($1)) }
                        if childValues.isDirectory == true { try await ensureRemoteDirectory(destination) }
                        else if childValues.isRegularFile == true {
                            try checkTransferCancellation()
                            let size = UInt64(max(0, childValues.fileSize ?? 0))
                            guard let overwrite = try await shouldOverwriteRemote(destination) else {
                                advanceTransferProgress(by: size)
                                continue
                            }
                            try await uploadFile(child, to: destination, replaceExisting: overwrite)
                            uploadedBytes = saturatedAdd(uploadedBytes, size)
                        }
                    }
                    if let enumerationError {
                        throw TransferFailure.local("Could not read all contents of \(root.path): \(enumerationError.localizedDescription)")
                    }
                } else {
                    let destination = remoteJoin(remotePath, url.lastPathComponent)
                    let size = UInt64(max(0, values.fileSize ?? 0))
                    guard let overwrite = try await shouldOverwriteRemote(destination) else {
                        advanceTransferProgress(by: size)
                        continue
                    }
                    try await uploadFile(url, to: destination, replaceExisting: overwrite)
                    uploadedBytes = saturatedAdd(uploadedBytes, size)
                }
            }
            transferProgress = 1
            transferStatus = "Upload complete · \(Self.byteString(uploadedBytes))"
            fileTransferIndicator = .completed
        } catch is CancellationError {
            if activeSession == session { report(TransferFailure.cancelled) }
        } catch {
            if activeSession == session { report(error) }
        }
    }

    private func uploadFile(_ source: URL, to destination: String, replaceExisting: Bool) async throws {
        let session = activeSession
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        let date = (attributes[.modificationDate] as? Date) ?? Date()
        let modified = UInt64(max(0, date.timeIntervalSince1970 * 1000))
        let size = UInt64(max(0, (attributes[.size] as? NSNumber)?.uint64Value ?? 0))
        let partialPath = destination + ".tightvnc-partial"
        let parent = (partialPath as NSString).deletingLastPathComponent
        let entries = try await remoteList(parent)
        let existingPartial = entries.first { $0.name == (partialPath as NSString).lastPathComponent }
        var offset: UInt64 = 0
        // TightVNC opens an existing file unless the truncate flag is set.
        // Set it for a new partial file as well as a restarted upload; only
        // a verified or explicitly approved resume may clear it.
        var truncatePartial = true
        if let existingPartial, existingPartial.size <= size {
            if supportsFileTransferMD5 {
                transferStatus = "Checking partial \(source.lastPathComponent) on this Mac…"
                let localPrefix = try await fileMD5(source, byteCount: existingPartial.size)
                try checkTransferSession(session)
                transferStatus = "Checking partial \(source.lastPathComponent) on the remote computer…"
                let remotePrefix = try await remoteMD5(path: partialPath, offset: 0, length: existingPartial.size)
                try checkTransferSession(session)
                if localPrefix == remotePrefix {
                    offset = existingPartial.size
                    truncatePartial = false
                }
            } else {
                switch partialDecision(partialPath, canVerify: false) {
                case .cancel: throw TransferFailure.cancelled
                case .restart: break
                case .resume:
                    offset = existingPartial.size
                    truncatePartial = false
                }
            }
        }
        _ = try await transact(
            .uploadStart(path: partialPath, overwrite: truncatePartial, offset: offset),
            matching: { if case .uploadStarted = $0 { true } else { false } }
        )
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try input.seek(toOffset: offset)
        var sent = offset
        var remaining = size - offset
        while remaining > 0 {
            try checkTransferCancellation()
            let maximum = Int(min(UInt64(256 * 1024), remaining))
            guard let chunk = try input.read(upToCount: maximum), !chunk.isEmpty else {
                throw TransferFailure.local("\(source.lastPathComponent) changed during upload; the remote partial file was retained.")
            }
            // TightVNC Server 2.x does not accept compressed upload blocks.
            _ = try await transact(.uploadData(chunk, compressionLevel: 0), matching: { if case .uploadChunkAccepted = $0 { true } else { false } })
            sent += UInt64(chunk.count)
            remaining -= UInt64(chunk.count)
            updateTransferProgress(currentBytes: sent)
            transferStatus = "Uploading \(source.lastPathComponent) · \(Self.byteString(sent)) / \(Self.byteString(size))"
        }
        try checkTransferCancellation()
        if let extra = try input.read(upToCount: 1), !extra.isEmpty {
            throw TransferFailure.local("\(source.lastPathComponent) grew during upload; the remote partial file was retained.")
        }
        let currentAttributes = try FileManager.default.attributesOfItem(atPath: source.path)
        let currentSize = (currentAttributes[.size] as? NSNumber)?.uint64Value ?? 0
        let currentDate = currentAttributes[.modificationDate] as? Date
        guard currentSize == size, currentDate == date else {
            throw TransferFailure.local("\(source.lastPathComponent) changed during upload; the remote partial file was retained.")
        }
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        let fileFlags: UInt16 = permissions & 0o111 == 0 ? 0 : 2
        _ = try await transact(.uploadEnd(flags: fileFlags, modificationTimeMilliseconds: modified), matching: { if case .uploadFinished = $0 { true } else { false } })
        let parentEntries = try await remoteList(parent)
        guard let completedPartial = parentEntries.first(where: { $0.name == (partialPath as NSString).lastPathComponent }),
              completedPartial.size == size else {
            throw TransferFailure.integrity("The remote partial file has an unexpected size; it was retained.")
        }
        if supportsFileTransferMD5 {
            transferStatus = "Verifying \(source.lastPathComponent) on this Mac…"
            let localDigest = try await fileMD5(source)
            try checkTransferSession(session)
            transferStatus = "Verifying \(source.lastPathComponent) on the remote computer…"
            let remoteDigest = try await remoteMD5(path: partialPath, offset: 0, length: size)
            try checkTransferSession(session)
            guard localDigest == remoteDigest else {
                throw TransferFailure.integrity("The remote copy did not match the local file.")
            }
        }
        try checkTransferCancellation()
        try await promoteRemotePartial(partialPath, to: destination, replacing: replaceExisting)
        advanceTransferProgress(by: size)
    }

    private func promoteRemotePartial(_ partialPath: String, to destination: String, replacing: Bool) async throws {
        let parent = (destination as NSString).deletingLastPathComponent
        let entries = try await remoteList(parent)
        let name = (destination as NSString).lastPathComponent
        let existing = remoteItem(named: name, in: entries)
        var backupPath: String?
        var originalPath: String?
        if let existing {
            guard !existing.isDirectory else { throw TransferFailure.remote("A folder already exists at \(destination).") }
            guard replacing else { throw TransferFailure.remote("A file already exists at \(destination).") }
            let candidate = destination + ".tightvnc-backup-" + UUID().uuidString
            let existingPath = remoteJoin(parent, existing.name)
            _ = try await transact(.rename(from: existingPath, to: candidate), matching: { if case .itemRenamed = $0 { true } else { false } })
            backupPath = candidate
            originalPath = existingPath
        }
        do {
            _ = try await transact(.rename(from: partialPath, to: destination), matching: { if case .itemRenamed = $0 { true } else { false } })
        } catch {
            let promotionError = error
            if let backupPath, let originalPath {
                do {
                    _ = try await transact(.rename(from: backupPath, to: originalPath), matching: { if case .itemRenamed = $0 { true } else { false } })
                } catch {
                    throw TransferFailure.remote("Could not confirm upload or restore the original file. Check \(originalPath), \(destination), and the backup \(backupPath) before retrying. \(error.localizedDescription)")
                }
            }
            throw promotionError
        }
        if let backupPath {
            _ = try? await transact(.remove(path: backupPath), matching: { if case .itemRemoved = $0 { true } else { false } })
        }
    }

    @discardableResult
    private func ensureRemoteDirectory(_ path: String) async throws -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        // Do not ignore a parent-listing failure: otherwise the follow-up
        // create request can report a misleading "already exists" error.
        let listing = try await remoteList(parent)
        if let existing = remoteItem(named: name, in: listing) {
            if existing.isDirectory { return false }
            guard confirm(title: "Replace Remote Item", message: "\(name) exists as a file. Remove it and create a folder?") else { throw TransferFailure.cancelled }
            _ = try await transact(.remove(path: path), matching: { if case .itemRemoved = $0 { true } else { false } })
        }
        do {
            _ = try await transact(.createDirectory(path: path), matching: { if case .directoryCreated = $0 { true } else { false } })
            return true
        } catch {
            // Another client may create it between the listing and this request.
            // Treat that as success only after confirming the directory exists.
            if let refreshed = try? await remoteList(parent),
               let existing = remoteItem(named: name, in: refreshed) {
                if existing.isDirectory { return false }
                throw TransferFailure.remote("An item named \(existing.name) already exists here, and it is a file.")
            }
            throw error
        }
    }

    private func shouldOverwriteRemote(_ path: String) async throws -> Bool? {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let listing = try await remoteList(parent)
        guard let existing = remoteItem(named: name, in: listing) else { return false }
        guard !existing.isDirectory else { throw TransferFailure.remote("A folder already exists at \(path).") }
        return confirm(title: "Replace Remote File", message: "\(name) already exists. Replace it?") ? true : nil
    }

    private func downloadItems(_ items: [RFBRemoteFile], to destinationFolder: URL, singleFileTarget: URL?) async {
        let session = activeSession
        transferProgress = 0
        transferCompletedBytes = 0
        transferTotalBytes = 0
        isTransferProgressIndeterminate = items.contains(where: \.isDirectory)
        defer {
            if activeSession == session {
                isPreparingTransfer = false
                isTransferProgressIndeterminate = false
                isTransferring = false
                canCancelTransfer = false
                cancelTransferRequested = false
                transferProgress = 0
                transferCompletedBytes = 0
                transferTotalBytes = 0
            }
        }
        do {
            if isTransferProgressIndeterminate {
                transferStatus = "Downloading folders…"
            } else {
                transferStatus = "Downloading files…"
                for item in items { transferTotalBytes = saturatedAdd(transferTotalBytes, item.size) }
            }
            for item in items {
                try checkTransferCancellation()
                let remote = remoteJoin(remotePath, item.name)
                let local: URL
                if items.count == 1, let singleFileTarget { local = singleFileTarget }
                else { local = destinationFolder.appendingPathComponent(item.name, isDirectory: item.isDirectory) }
                if item.isDirectory {
                    try rejectLocalSymbolicLink(local)
                    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
                    try await downloadFolderContents(remote, to: local, modified: item.modificationTimeMilliseconds)
                } else {
                    try await downloadFile(remote, to: local, expectedSize: item.size, modified: item.modificationTimeMilliseconds, flags: item.flags)
                }
            }
            transferProgress = 1
            transferStatus = "Download complete · \(items.count) item(s)"
            fileTransferIndicator = .completed
        } catch {
            if activeSession == session { report(error) }
        }
    }

    private func downloadFolderContents(_ remote: String, to local: URL, modified: UInt64) async throws {
        try checkTransferCancellation()
        transferStatus = "Reading \(remote)…"
        let files = try await remoteList(remote)
        for file in files {
            try checkTransferCancellation()
            let remoteItem = remoteJoin(remote, file.name)
            let localItem = local.appendingPathComponent(file.name, isDirectory: file.isDirectory)
            if file.isDirectory {
                try rejectLocalSymbolicLink(localItem)
                try FileManager.default.createDirectory(at: localItem, withIntermediateDirectories: true)
                try await downloadFolderContents(remoteItem, to: localItem, modified: file.modificationTimeMilliseconds)
            } else {
                try await downloadFile(remoteItem, to: localItem, expectedSize: file.size, modified: file.modificationTimeMilliseconds, flags: file.flags)
            }
        }
        if modified > 0 {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(modified) / 1000)], ofItemAtPath: local.path)
        }
    }

    private func downloadFile(_ remote: String, to local: URL, expectedSize: UInt64, modified: UInt64, flags: UInt16) async throws {
        try await downloadFileThrowing(remote, to: local, expectedSize: expectedSize, modified: modified, flags: flags)
    }

    private func downloadFileThrowing(_ remote: String, to local: URL, expectedSize: UInt64, modified: UInt64, flags: UInt16) async throws {
        let session = activeSession
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try rejectLocalSymbolicLink(local)
        if FileManager.default.fileExists(atPath: local.path),
           !confirm(title: "Replace Local File", message: "\(local.lastPathComponent) already exists. Replace it after the download verifies?") {
            throw TransferFailure.cancelled
        }
        let partial = local.appendingPathExtension("tightvnc-partial")
        try rejectLocalSymbolicLink(partial)
        var offset: UInt64 = 0
        if FileManager.default.fileExists(atPath: partial.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: partial.path)
            let partialSize = UInt64(max(0, (attributes[.size] as? NSNumber)?.uint64Value ?? 0))
            if partialSize <= expectedSize {
                switch partialDecision(partial.lastPathComponent, canVerify: supportsFileTransferMD5) {
                case .cancel: throw TransferFailure.cancelled
                case .restart:
                    try FileManager.default.removeItem(at: partial)
                case .resume:
                    if supportsFileTransferMD5 {
                        transferStatus = "Checking partial \(local.lastPathComponent) on this Mac…"
                        let localPrefix = try await fileMD5(partial, byteCount: partialSize)
                        try checkTransferSession(session)
                        transferStatus = "Checking partial \(local.lastPathComponent) on the remote computer…"
                        let remotePrefix = try await remoteMD5(path: remote, offset: 0, length: partialSize)
                        try checkTransferSession(session)
                        if localPrefix == remotePrefix { offset = partialSize }
                        else { try FileManager.default.removeItem(at: partial) }
                    } else {
                        offset = partialSize
                    }
                }
            } else {
                guard confirm(title: "Restart Download", message: "The existing partial file is larger than the current remote file. Delete it and restart?") else {
                    throw TransferFailure.cancelled
                }
                try FileManager.default.removeItem(at: partial)
            }
        }
        if !FileManager.default.fileExists(atPath: partial.path),
           !FileManager.default.createFile(atPath: partial.path, contents: nil) {
            throw TransferFailure.local("Could not create \(partial.path)")
        }
        let descriptor = partial.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_WRONLY | O_NOFOLLOW) } ?? -1
        }
        guard descriptor >= 0 else {
            throw TransferFailure.local("Could not safely open \(partial.path): \(String(cString: strerror(errno)))")
        }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? output.close() }
        try output.seek(toOffset: offset)
        _ = try await transact(.downloadStart(path: remote, offset: offset), matching: { if case .downloadStarted = $0 { true } else { false } })
        var received = offset
        while true {
            try checkTransferCancellation()
            // Level 1 matches TightVNC Viewer and avoids spending CPU for level 6.
            let level: UInt8 = supportsFileTransferCompression ? 1 : 0
            let reply = try await transact(.downloadData(maximumBytes: 400_000, compressionLevel: level), matching: {
                switch $0 { case .downloadData, .downloadFinished: true; default: false }
            })
            switch reply {
            case .downloadData(let bytes):
                guard !bytes.isEmpty else {
                    throw TransferFailure.integrity("The server returned an empty data block before finishing the download; the partial copy was retained.")
                }
                guard received <= expectedSize, UInt64(bytes.count) <= expectedSize - received else {
                    throw TransferFailure.integrity("The server sent more data than the remote file size; the partial copy was retained.")
                }
                try output.write(contentsOf: bytes)
                received += UInt64(bytes.count)
                updateTransferProgress(currentBytes: received)
                transferStatus = "Downloading \(local.lastPathComponent) · \(Self.byteString(received)) / \(Self.byteString(expectedSize))"
                try checkTransferCancellation()
            case .downloadFinished(let serverFlags, let serverModified):
                try output.synchronize()
                try output.close()
                guard received == expectedSize else {
                    throw TransferFailure.integrity("The remote file size changed during transfer; the partial copy was retained.")
                }
                if supportsFileTransferMD5 {
                    transferStatus = "Verifying \(local.lastPathComponent) on this Mac…"
                    let localDigest = try await fileMD5(partial, byteCount: received)
                    try checkTransferSession(session)
                    transferStatus = "Verifying \(local.lastPathComponent) on the remote computer…"
                    let remoteDigest = try await remoteMD5(path: remote, offset: 0, length: received)
                    try checkTransferSession(session)
                    guard localDigest == remoteDigest else {
                        throw TransferFailure.integrity("The downloaded file did not match the remote file; the partial copy was retained.")
                    }
                }
                let timestamp = serverModified == 0 ? modified : serverModified
                let finalFlags = serverFlags == 0 ? UInt8(truncatingIfNeeded: flags) : serverFlags
                var attributes: [FileAttributeKey: Any] = [.posixPermissions: (finalFlags & 2) != 0 ? 0o755 : 0o644]
                if timestamp > 0 {
                    attributes[.modificationDate] = Date(timeIntervalSince1970: Double(timestamp) / 1000)
                }
                try rejectLocalSymbolicLink(partial)
                try FileManager.default.setAttributes(attributes, ofItemAtPath: partial.path)
                try rejectLocalSymbolicLink(local)
                try rejectLocalSymbolicLink(partial)
                if FileManager.default.fileExists(atPath: local.path) {
                    _ = try FileManager.default.replaceItemAt(local, withItemAt: partial, backupItemName: nil, options: [.usingNewMetadataOnly])
                } else {
                    try FileManager.default.moveItem(at: partial, to: local)
                }
                advanceTransferProgress(by: expectedSize)
                return
            default: break
            }
        }
    }

    private func rejectLocalSymbolicLink(_ url: URL) throws {
        var attributes = stat()
        let result = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.lstat($0, &attributes) } ?? -1
        }
        if result == 0 {
            guard attributes.st_mode & S_IFMT != S_IFLNK else {
                throw TransferFailure.local("Refusing to download through the symbolic link \(url.path).")
            }
        } else if errno != ENOENT {
            throw TransferFailure.local("Could not inspect \(url.path): \(String(cString: strerror(errno)))")
        }
    }

    private func remoteJoin(_ parent: String, _ name: String) -> String {
        let components = parent.split(separator: "/", omittingEmptySubsequences: true)
        let base = components.joined(separator: "/")
        return base.isEmpty ? "/\(name)" : "/\(base)/\(name)"
    }

    private func remoteItem(named name: String, in files: [RFBRemoteFile]) -> RFBRemoteFile? {
        files.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private static func normalizedRemotePath(_ input: String) -> String {
        let converted = input
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        let components = converted.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty else { return "/" }
        return "/" + components.joined(separator: "/")
    }

    private func askForText(title: String, prompt: String, initial: String = "") -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = prompt
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value.contains("/") ? nil : value
    }

    private func confirm(title: String, message: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func partialDecision(_ name: String, canVerify: Bool) -> PartialDecision {
        let alert = NSAlert()
        alert.messageText = "Resume Partial Transfer?"
        alert.informativeText = canVerify
            ? "A partial copy named \(name) is available. Its existing bytes will be checked against the server before resuming."
            : "A partial copy named \(name) is available, but this server does not support MD5 checks. Resuming verifies the final size only; the existing bytes cannot be checked for corruption."
        alert.addButton(withTitle: canVerify ? "Resume" : "Resume Unverified")
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .resume
        case .alertSecondButtonReturn: return .restart
        default: return .cancel
        }
    }

    private func showError(_ message: String) {
        alertMessage = message
        showingAlert = true
    }

    private func report(_ error: any Error) {
        if let failure = error as? TransferFailure, case .cancelled = failure {
            fileTransferIndicator = .idle
            transferStatus = "Transfer stopped; partial data is available to resume."
            return
        }
        fileTransferIndicator = .failed
        showError(error.localizedDescription)
    }

    private func updateTransferProgress(currentBytes: UInt64) {
        guard transferTotalBytes > 0 else {
            transferProgress = 0
            return
        }
        let completed = saturatedAdd(transferCompletedBytes, currentBytes)
        transferProgress = min(1, Double(completed) / Double(transferTotalBytes))
    }

    private func advanceTransferProgress(by bytes: UInt64) {
        transferCompletedBytes = saturatedAdd(transferCompletedBytes, bytes)
        updateTransferProgress(currentBytes: 0)
    }

    private static func byteString(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }
}

private func fileMD5(_ url: URL, byteCount: UInt64? = nil) async throws -> Data {
    try await Task.detached(priority: .utility) {
        try RFBFileTransferDigest.md5(fileAt: url, byteCount: byteCount)
    }.value
}

private func localTransferSize(_ url: URL) throws -> UInt64 {
    try Task.checkCancellation()
    let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
    let values = try url.resourceValues(forKeys: Set(keys))
    if values.isSymbolicLink == true { return 0 }
    if values.isDirectory != true { return UInt64(max(0, values.fileSize ?? 0)) }

    let root = url.standardizedFileURL
    var enumerationError: Error?
    guard let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: keys,
        options: [],
        errorHandler: { _, error in
            enumerationError = error
            return false
        }
    ) else {
        throw TransferFailure.local("Could not enumerate local folder \(root.path).")
    }

    var total: UInt64 = 0
    while let child = enumerator.nextObject() as? URL {
        try Task.checkCancellation()
        let childValues = try child.resourceValues(forKeys: Set(keys))
        if childValues.isSymbolicLink == true {
            enumerator.skipDescendants()
            continue
        }
        if childValues.isRegularFile == true {
            total = saturatedAdd(total, UInt64(max(0, childValues.fileSize ?? 0)))
        }
    }
    if let enumerationError {
        throw TransferFailure.local("Could not read all contents of \(root.path): \(enumerationError.localizedDescription)")
    }
    return total
}

private func saturatedAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
    let (sum, overflow) = lhs.addingReportingOverflow(rhs)
    return overflow ? .max : sum
}

private enum TransferFailure: LocalizedError {
    case timeout
    case cancelled
    case desynchronized
    case remote(String)
    case local(String)
    case integrity(String)

    var errorDescription: String? {
        switch self {
        case .timeout: "The TightVNC server did not reply before the transfer timed out. Reconnect before using file transfer again."
        case .cancelled: "The operation was cancelled."
        case .desynchronized: "A previous file-transfer request timed out. Reconnect before using file transfer again."
        case .remote(let reason): reason
        case .local(let reason): reason
        case .integrity(let reason): reason
        }
    }
}

private enum PartialDecision {
    case resume
    case restart
    case cancel
}

enum RemoteSortKey: String, CaseIterable, Identifiable {
    case name
    case size
    case modified

    var id: String { rawValue }
    var title: String {
        switch self {
        case .name: "Name"
        case .size: "Size"
        case .modified: "Modified"
        }
    }
}

enum DesktopScale: String, CaseIterable, Identifiable {
    case fit
    case half
    case actual
    case oneAndHalf
    case double

    var id: String { rawValue }
    var title: String {
        switch self {
        case .fit: "Fit"
        case .half: "50%"
        case .actual: "100%"
        case .oneAndHalf: "150%"
        case .double: "200%"
        }
    }

    var factor: CGFloat? {
        switch self {
        case .fit: nil
        case .half: 0.5
        case .actual: 1
        case .oneAndHalf: 1.5
        case .double: 2
        }
    }
}
