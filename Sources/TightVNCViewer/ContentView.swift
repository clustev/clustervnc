import AppKit
import RFB
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class FileDropState: ObservableObject {
    @Published var isTargeted = false
    @Published var isLoading = false
    private var remaining = 0
    private var items: [Int: URL] = [:]
    private var failure: String?

    func begin(_ providers: [NSItemProvider], destination: String, model: ViewerModel) {
        isLoading = true
        remaining = providers.count
        items = [:]
        failure = nil
        for (index, provider) in providers.enumerated() {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                let url: URL?
                if let value = item as? URL { url = value }
                else if let value = item as? Data { url = URL(dataRepresentation: value, relativeTo: nil) }
                else { url = nil }
                let message = error?.localizedDescription
                Task { @MainActor in
                    if let url, url.isFileURL { self.items[index] = url }
                    else { self.failure = message ?? "The dropped item is not a local file or folder." }
                    self.remaining -= 1
                    guard self.remaining == 0 else { return }
                    self.isLoading = false
                    if let failure = self.failure {
                        model.showFileDropError("Could not read the dropped items: \(failure)")
                    } else if model.remotePath != destination || !model.status.hasPrefix("Connected ·")
                                || model.selectedPane != "files" || !model.supportsFileTransfer
                                || model.fileTransferNeedsReconnect || model.fileTransferError != nil || model.isTransferring {
                        model.showFileDropError("The remote folder changed or file transfer is unavailable. Drop the items again.")
                    } else {
                        model.uploadLocalItems(self.items.keys.sorted().compactMap { self.items[$0] })
                    }
                    self.items = [:]
                }
            }
        }
    }
}

struct ViewerSessionView: View {
    @ObservedObject var model: ViewerModel
    @StateObject private var localFiles = LocalFilesModel()
    @StateObject private var fileDrop = FileDropState()

    private var isConnected: Bool { model.status.hasPrefix("Connected ·") }
    private var isConnecting: Bool {
        model.status.hasPrefix("Starting") || model.status.hasPrefix("Connecting") || model.status.hasPrefix("Negotiating")
            || model.status.hasPrefix("Reconnecting")
    }

    var body: some View {
        VStack(spacing: 0) {
            if isConnected {
                if model.selectedPane == ViewerPane.desktop.rawValue { desktopPane }
                else { fileTransferPane }
            } else {
                disconnectedSessionPane
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .alert("ClusterVNC", isPresented: $model.showingAlert) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.alertMessage) }
        .toolbar { sessionToolbar }
        .background(WindowAccessor(sessionID: model.windowID).frame(width: 0, height: 0))
        .onDisappear {
            model.disconnect()
            SessionRegistry.shared.unregister(model.windowID)
        }
    }

    @ToolbarContentBuilder
    private var sessionToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            HStack(spacing: 10) {
                Picker("View", selection: $model.selectedPane) {
                    ForEach(ViewerPane.allCases) { pane in Text(pane.title).tag(pane.rawValue) }
                }
                .pickerStyle(.segmented)
                .frame(width: 230)
                .disabled(!isConnected)
                .overlay(alignment: .trailing) {
                    FileTransferIndicator(state: model.fileTransferIndicator)
                        .padding(.trailing, 8)
                        .allowsHitTesting(false)
                }

                displaySelector
            }
        }

        ToolbarItem(placement: .automatic) {
            if isConnected {
                HStack(spacing: 9) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(Self.byteString(model.trafficSentBytes))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Upload \(Self.byteString(model.trafficSentBytes))")

                    Capsule()
                        .fill(.white.opacity(0.16))
                        .frame(width: 1, height: 13)
                        .accessibilityHidden(true)

                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(Self.byteString(model.trafficReceivedBytes))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Download \(Self.byteString(model.trafficReceivedBytes))")
                }
                .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                .fixedSize()
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay {
                    Capsule().stroke(.white.opacity(0.14), lineWidth: 0.8)
                }
                .padding(.trailing, 10)
                .help("Upload: \(Self.byteString(model.trafficSentBytes)) · Download: \(Self.byteString(model.trafficReceivedBytes))")
                .accessibilityElement(children: .combine)
            }
        }

        ToolbarItem(placement: .automatic) {
            ScaleMenuControl(model: model, enabled: isConnected && model.selectedPane == ViewerPane.desktop.rawValue)
            .frame(width: 82)
            .frame(height: 30)
            .overlay {
                HStack {
                    Text(model.desktopScale.title)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .allowsHitTesting(false)
            }
            .background(.ultraThinMaterial, in: Capsule())
            .overlay {
                Capsule().stroke(.white.opacity(0.14), lineWidth: 0.8)
                    .allowsHitTesting(false)
            }
            .opacity(isConnected && model.selectedPane == ViewerPane.desktop.rawValue ? 1 : 0.45)
            .padding(.trailing, 10)
        }

        ToolbarItemGroup(placement: .automatic) {
            Button {
                model.sendControlAltDelete()
            } label: {
                Label("Ctrl–Alt–Del", systemImage: "keyboard")
            }
            .help("Send Ctrl–Alt–Delete to the remote computer")
            .disabled(!isConnected || model.viewOnly)

            Button {
                model.clipboardSharing.toggle()
            } label: {
                Label(model.clipboardSharing ? "Clipboard On" : "Clipboard Off", systemImage: "doc.on.clipboard")
            }
            .help(model.clipboardSharing ? "Stop clipboard sharing" : "Share clipboard with the remote computer")
            .disabled(!isConnected)

            Button {
                model.viewOnly.toggle()
            } label: {
                Label("Block Input", systemImage: model.viewOnly ? "hand.raised.fill" : "hand.raised")
            }
            .tint(model.viewOnly ? .accentColor : .secondary)
            .help(model.viewOnly ? "Enable input from this client" : "Block input from this client")
            .accessibilityValue(model.viewOnly ? "Input blocked" : "Input enabled")
            .disabled(!isConnected)

            SessionActionsMenu(model: model, enabled: isConnected)
                .frame(width: 44, height: 28)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if isConnected {
                Button("Disconnect", systemImage: "xmark.circle.fill", role: .destructive) {
                    model.disconnect()
                }
                .keyboardShortcut(.escape, modifiers: [])
                .tint(.red)
            } else if isConnecting {
                Button("Cancel", systemImage: "xmark.circle") { model.disconnect() }
            } else {
                Button("Reconnect", systemImage: "arrow.clockwise") { model.connect() }
                    .disabled(model.host.isEmpty)
            }
        }
    }

    private var displaySelector: some View {
        HStack(spacing: 2) {
            displayButton(.first, title: "Display 1") {
                MonitorGlyph(number: "1", highlighted: model.selectedDisplay == .first)
            }
            displayButton(.second, title: "Display 2", enabled: model.hasSecondDisplay) {
                MonitorGlyph(number: "2", highlighted: model.selectedDisplay == .second)
            }
            displayButton(.all, title: "All displays", enabled: model.hasSecondDisplay) {
                HStack(spacing: -7) {
                    MonitorGlyph(number: "1", highlighted: model.selectedDisplay == .all)
                    MonitorGlyph(number: "2", highlighted: model.selectedDisplay == .all)
                }
            }
        }
        .padding(3)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(.white.opacity(0.13), lineWidth: 1)
        }
    }

    private func displayButton<Label: View>(
        _ selection: RemoteDisplaySelection,
        title: String,
        enabled: Bool = true,
        @ViewBuilder label: () -> Label
    ) -> some View {
        let isSelected = model.selectedDisplay == selection
        let helpText = model.displayLayoutIsEstimated
            ? "\(title) · estimated from the combined desktop image"
            : title
        return Button {
            model.selectedDisplay = selection
        } label: {
            label()
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .frame(minWidth: 27, minHeight: 25)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.accentColor.opacity(0.18))
                    }
                }
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color.accentColor.opacity(0.45), lineWidth: 1)
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(!enabled || !isConnected || model.selectedPane != ViewerPane.desktop.rawValue)
        .opacity(enabled ? 1 : 0.38)
        .help(helpText)
        .accessibilityLabel(helpText)
    }

    private var disconnectedSessionPane: some View {
        VStack(spacing: 14) {
            ContentUnavailableView(
                isConnecting ? "Connecting to Server" : "Session Disconnected",
                systemImage: isConnecting ? "point.3.connected.trianglepath.dotted" : "display.slash",
                description: Text(model.status)
            )
            if isConnecting { ProgressView() }
            Button(isConnecting ? "Cancel" : "Reconnect", systemImage: isConnecting ? "xmark.circle" : "arrow.clockwise") {
                if isConnecting { model.disconnect() } else { model.connect() }
            }
                .controlSize(.large)
                .disabled(!isConnecting && model.host.isEmpty)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var desktopPane: some View {
        ZStack {
            if model.desktopScale == .fit {
                RemoteCanvas(framebuffer: model.framebuffer, snapshot: model.framebufferSnapshot, revision: model.framebufferRevision, viewport: model.selectedDisplayViewport, client: model.connectedClient, cursor: model.remoteCursor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let framebuffer = model.framebuffer, let viewport = model.selectedDisplayViewport, let factor = model.desktopScale.factor {
                ScrollView([.horizontal, .vertical]) {
                    RemoteCanvas(framebuffer: framebuffer, snapshot: model.framebufferSnapshot, revision: model.framebufferRevision, viewport: viewport, client: model.connectedClient, cursor: model.remoteCursor)
                        .frame(width: CGFloat(viewport.width) * factor, height: CGFloat(viewport.height) * factor)
                }
                .background(.black)
            } else {
                Color.black
            }
        }
        .background(.black)
        .overlay(alignment: .topLeading) {
            if model.framebuffer == nil {
                Label("Waiting for desktop image…", systemImage: "arrow.triangle.2.circlepath")
                    .padding(12)
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .accessibilityLabel("Remote desktop. Click to send mouse and keyboard input.")
    }

    private var fileTransferPane: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                fileTransferPanel
                    .frame(width: geometry.size.width / 2, height: geometry.size.height)
                localFileTransferPanel
                    .frame(width: geometry.size.width / 2, height: geometry.size.height)
            }
        }
        .background {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                LinearGradient(colors: [.accentColor.opacity(0.08), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .overlay {
            if fileDrop.isTargeted && canAcceptFileDrop {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.accentColor.opacity(0.10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.8), style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                    }
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $fileDrop.isTargeted) { providers in
            guard canAcceptFileDrop, !providers.isEmpty else { return false }
            fileDrop.begin(providers, destination: model.remotePath, model: model)
            return true
        }
    }

    private var canAcceptFileDrop: Bool {
        isConnected && model.supportsFileTransfer && !model.fileTransferNeedsReconnect
            && model.fileTransferError == nil && !model.isTransferring && !fileDrop.isLoading
    }

    private var fileTransferPanel: some View {
        VStack(spacing: 0) {
            if model.fileTransferNeedsReconnect {
                ContentUnavailableView(
                    "Reconnect to Continue",
                    systemImage: "arrow.clockwise.circle",
                    description: Text("A file-transfer request timed out. Reconnect before using file transfer again.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !model.supportsFileTransfer {
                ContentUnavailableView(
                    "File Transfer Not Offered",
                    systemImage: "folder.badge.questionmark",
                    description: Text("This server did not advertise the TightVNC File Transfer extension.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                fileToolbar
                if let error = model.fileTransferError {
                    ContentUnavailableView {
                        Label("Cannot Open Remote Folder", systemImage: "folder.badge.questionmark")
                    } description: {
                        Text("ClusterVNC couldn't read \(displayRemotePath(model.requestedRemotePath)): \(error)")
                    } actions: {
                        Button("Back", systemImage: "arrow.left") {
                            model.goBackFromRemoteError()
                        }
                        .disabled(!model.canGoBackFromRemoteError || model.isTransferring)
                        if model.requestedRemotePath == "/" {
                            Button("Try Windows C: Drive") { model.openRemotePath("/C:") }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.isLoadingRemoteFolder {
                    ProgressView("Opening \(displayRemotePath(model.requestedRemotePath))…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                RemoteFilesTable(model: model, local: nil, destination: localFiles, files: model.sortedRemoteFiles,
                                     path: model.remotePath, selected: model.selectedRemoteNames,
                                     isTransferring: model.isTransferring)
                    .id(model.remotePath)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay {
                        if model.remoteFiles.isEmpty {
                            ContentUnavailableView("Folder is Empty", systemImage: "folder", description: Text("The remote folder contains no visible files."))
                                .allowsHitTesting(false)
                        }
                    }
                }
                transferFooter
            }
        }
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.8)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(10)
    }

    private var fileToolbar: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("REMOTE", systemImage: "network")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            HStack(spacing: 7) {
                TextField("Computer / drives", text: Binding(
                    get: { displayRemotePath(model.remotePathEntry) },
                    set: { model.remotePathEntry = $0 }
                ))
                    .textFieldStyle(.plain)
                    .font(.system(.callout, design: .monospaced))
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(.primary.opacity(0.06), in: Capsule())
                    .overlay { Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.8) }
                    .accessibilityLabel("Remote path")
                    .onSubmit { model.openRemotePath(model.remotePathEntry) }
                Button { model.openRemotePath(model.remotePathEntry) } label: {
                    Image(systemName: "arrow.right").fileActionIcon()
                }
                .buttonStyle(.plain)
                .fileActionGroup()
                .help("Open remote path")
                .accessibilityLabel("Open remote path")
            }
            HStack(spacing: 6) {
                HStack(spacing: 0) {
                    Button { model.uploadLocalItems(localFiles.selectedURLs) } label: { Image(systemName: "arrow.up.doc").fileActionIcon() }
                        .disabled(localFiles.selectedURLs.isEmpty || localFiles.error != nil || model.fileTransferError != nil)
                        .help("Upload selected items from This Mac").accessibilityLabel("Upload selected local items")
                    fileActionSeparator
                    Button { model.downloadSelected(to: localFiles.directory) } label: { Image(systemName: "arrow.down.doc").fileActionIcon() }
                        .disabled(model.selectedRemoteNames.isEmpty || model.isTransferring || localFiles.error != nil)
                        .help("Download").accessibilityLabel("Download")
                }
                .buttonStyle(.plain)
                .fileActionGroup()

                HStack(spacing: 0) {
                    Button { model.createRemoteFolder() } label: { Image(systemName: "folder.badge.plus").fileActionIcon() }
                        .disabled(model.fileTransferError != nil)
                        .help("New Folder").accessibilityLabel("New Folder")
                    fileActionSeparator
                    Button { model.renameSelectedRemoteItem() } label: { Image(systemName: "pencil").fileActionIcon() }
                        .disabled(model.selectedRemoteNames.count != 1 || model.isTransferring)
                        .help("Rename").accessibilityLabel("Rename")
                    fileActionSeparator
                    Button { model.deleteSelectedRemoteItem() } label: { Image(systemName: "trash").fileActionIcon() }
                        .disabled(model.selectedRemoteNames.isEmpty || model.isTransferring)
                        .help("Delete").accessibilityLabel("Delete")
                }
                .buttonStyle(.plain)
                .fileActionGroup()

                HStack(spacing: 0) {
                    Button { model.refreshRemote() } label: { Image(systemName: "arrow.clockwise").fileActionIcon() }
                        .help("Refresh").accessibilityLabel("Refresh")
                    fileActionSeparator
                    Button { model.copyRemoteListDiagnostics() } label: { Image(systemName: "doc.on.doc").fileActionIcon() }
                        .help("Copy diagnostics").accessibilityLabel("Copy Diagnostics")
                }
                .buttonStyle(.plain)
                .fileActionGroup()

                HStack(spacing: 0) {
                    Menu {
                        ForEach(RemoteSortKey.allCases) { key in
                            Button {
                                model.remoteSort = key
                            } label: {
                                if model.remoteSort == key {
                                    Label(key.title, systemImage: "checkmark")
                                } else {
                                    Text(key.title)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down").fileActionIcon()
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Sort by \(model.remoteSort.title)")
                    .accessibilityLabel("Sort by \(model.remoteSort.title)")
                    fileActionSeparator
                    Button {
                        model.remoteSortAscending.toggle()
                    } label: {
                        Image(systemName: model.remoteSortAscending ? "arrow.up" : "arrow.down").fileActionIcon()
                    }
                    .help("Reverse sort order")
                    .accessibilityLabel("Reverse sort order")
                }
                .buttonStyle(.plain)
                .fileActionGroup()

                Button { model.chooseUpload() } label: {
                    Image(systemName: "folder")
                        .fileActionIcon()
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 9, weight: .bold))
                                .padding(.trailing, 4).padding(.bottom, 4)
                                .allowsHitTesting(false)
                        }
                }
                .buttonStyle(.plain)
                .fileActionGroup()
                .disabled(model.fileTransferError != nil)
                .help("Browse for files or folders to upload")
                .accessibilityLabel("Browse for files or folders to upload")
                Spacer(minLength: 0)
            }
        }
        .controlSize(.small)
        .padding(12)
        .background(.ultraThinMaterial)
        .disabled(model.isTransferring)
    }

    private var fileActionSeparator: some View {
        Rectangle().fill(.white.opacity(0.22)).frame(width: 1, height: 19)
            .accessibilityHidden(true)
    }

    private var localFileTransferPanel: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                Label("THIS MAC", systemImage: "laptopcomputer")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                HStack(spacing: 7) {
                    TextField("Local path", text: $localFiles.pathEntry)
                        .textFieldStyle(.plain)
                        .font(.system(.callout, design: .monospaced))
                        .padding(.horizontal, 12).frame(height: 32)
                        .background(.primary.opacity(0.06), in: Capsule())
                        .overlay { Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.8) }
                        .accessibilityLabel("Local path")
                        .onSubmit { localFiles.openPath() }
                    Button { localFiles.openPath() } label: { Image(systemName: "arrow.right").fileActionIcon() }
                        .buttonStyle(.plain).fileActionGroup().help("Open local path")
                        .accessibilityLabel("Open local path")
                }
                HStack(spacing: 8) {
                    HStack(spacing: 0) {
                        Button { model.uploadLocalItems(localFiles.selectedURLs) } label: { Image(systemName: "arrow.up.doc").fileActionIcon() }
                            .disabled(localFiles.selectedURLs.isEmpty || !model.supportsFileTransfer || model.fileTransferNeedsReconnect || model.fileTransferError != nil)
                            .help("Upload selected items to the remote folder").accessibilityLabel("Upload selected local items")
                        fileActionSeparator
                        Button { model.downloadSelected(to: localFiles.directory) } label: { Image(systemName: "arrow.down.doc").fileActionIcon() }
                            .disabled(model.selectedRemoteFiles.isEmpty || localFiles.error != nil || !model.supportsFileTransfer || model.fileTransferNeedsReconnect || model.fileTransferError != nil)
                            .help("Download selected remote items here").accessibilityLabel("Download selected remote items")
                    }.buttonStyle(.plain).fileActionGroup()
                    HStack(spacing: 0) {
                        Button { localFiles.createFolder() } label: { Image(systemName: "folder.badge.plus").fileActionIcon() }
                            .disabled(localFiles.error != nil).help("New Folder").accessibilityLabel("New Folder")
                        fileActionSeparator
                        Button { localFiles.renameSelected() } label: { Image(systemName: "pencil").fileActionIcon() }
                            .disabled(localFiles.selected.count != 1).help("Rename").accessibilityLabel("Rename")
                        fileActionSeparator
                        Button { localFiles.deleteSelected() } label: { Image(systemName: "trash").fileActionIcon() }
                            .disabled(localFiles.selected.isEmpty).help("Move to Trash").accessibilityLabel("Move to Trash")
                    }.buttonStyle(.plain).fileActionGroup()
                    Button { localFiles.refresh() } label: { Image(systemName: "arrow.clockwise").fileActionIcon() }
                        .buttonStyle(.plain).fileActionGroup().help("Refresh").accessibilityLabel("Refresh")
                    HStack(spacing: 0) {
                        Menu {
                            ForEach(RemoteSortKey.allCases) { key in
                                Button { localFiles.sort = key; localFiles.sortEntries() } label: {
                                    if localFiles.sort == key { Label(key.title, systemImage: "checkmark") } else { Text(key.title) }
                                }
                            }
                        } label: { Image(systemName: "arrow.up.arrow.down").fileActionIcon() }
                        .menuStyle(.borderlessButton).fixedSize()
                        .help("Sort by \(localFiles.sort.title)").accessibilityLabel("Sort local files")
                        fileActionSeparator
                        Button { localFiles.ascending.toggle(); localFiles.sortEntries() } label: {
                            Image(systemName: localFiles.ascending ? "arrow.up" : "arrow.down").fileActionIcon()
                        }.help("Reverse sort order").accessibilityLabel("Reverse sort order")
                    }.buttonStyle(.plain).fileActionGroup()
                    Spacer(minLength: 0)
                }
            }
            .controlSize(.small).padding(12).background(.ultraThinMaterial)
            .disabled(model.isTransferring)

            if let error = localFiles.error {
                ContentUnavailableView {
                    Label("Cannot Open Local Folder", systemImage: "folder.badge.questionmark")
                } description: { Text(error) } actions: {
                    Button("Back", systemImage: "arrow.left") { localFiles.goBack() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                RemoteFilesTable(model: model, local: localFiles, destination: nil, files: localFiles.entries,
                                 path: localFiles.directory.path, selected: localFiles.selected,
                                 isTransferring: model.isTransferring)
                    .id(localFiles.directory.path)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay {
                        if localFiles.entries.isEmpty {
                            ContentUnavailableView("Folder is Empty", systemImage: "folder")
                                .allowsHitTesting(false)
                        }
                    }
            }
            HStack {
                Text("\(localFiles.entries.count) items")
                Spacer()
            }.font(.caption).padding(10).background(.ultraThinMaterial)
        }
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.8).allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(10)
        .onChange(of: model.isTransferring) { _, active in
            if !active { localFiles.refresh() }
        }
    }

    private func displayRemotePath(_ path: String) -> String {
        path.hasPrefix("/") ? String(path.dropFirst()) : path
    }

    private var transferFooter: some View {
        VStack(spacing: 6) {
            if model.isTransferring {
                if model.isPreparingTransfer || model.isTransferProgressIndeterminate { ProgressView() }
                else { ProgressView(value: model.transferProgress) }
            }
            HStack {
                Text(model.transferStatus.isEmpty ? "\(model.remoteFiles.count) items" : model.transferStatus)
                    .lineLimit(1)
                Spacer()
                if model.canCancelTransfer {
                    Button("Cancel") { model.cancelTransfer() }
                        .disabled(model.transferStatus.hasPrefix("Stopping"))
                }
            }
            .font(.caption)
        }
        .padding(10)
        .background(.ultraThinMaterial)
    }

    private static func byteString(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    private static func dateString(_ milliseconds: UInt64) -> String {
        guard milliseconds > 0 else { return "—" }
        return Date(timeIntervalSince1970: Double(milliseconds) / 1000).formatted(date: .numeric, time: .shortened)
    }
}

@MainActor
private final class LocalFilesModel: ObservableObject {
    @Published var directory = FileManager.default.homeDirectoryForCurrentUser
    @Published var pathEntry = FileManager.default.homeDirectoryForCurrentUser.path
    @Published var entries: [RFBRemoteFile] = []
    @Published var selected: Set<String> = []
    @Published var error: String?
    @Published var sort: RemoteSortKey = .name
    @Published var ascending = true

    init() { refresh() }

    var selectedURLs: [URL] {
        entries.filter { selected.contains($0.name) }.map { directory.appendingPathComponent($0.name) }
    }

    func openPath() {
        let expanded = (pathEntry as NSString).expandingTildeInPath
        open(URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL)
    }

    func open(_ target: URL) {
        do {
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
            let urls = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
            let loaded = try urls.map { url in
                let values = try url.resourceValues(forKeys: Set(keys))
                let seconds = max(0, values.contentModificationDate?.timeIntervalSince1970 ?? 0)
                return RFBRemoteFile(name: url.lastPathComponent, size: UInt64(max(0, values.fileSize ?? 0)),
                                     modificationTimeMilliseconds: UInt64(seconds * 1000),
                                     flags: values.isDirectory == true ? 1 : 0)
            }
            directory = target
            pathEntry = target.path
            entries = loaded
            selected = []
            error = nil
            sortEntries()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func refresh() {
        let previousSelection = selected
        open(directory)
        if error == nil { selected = previousSelection.intersection(Set(entries.map(\.name))) }
    }
    func goBack() { refresh() }
    func goToParent() { if directory.path != "/" { open(directory.deletingLastPathComponent()) } }
    func openFolder(_ file: RFBRemoteFile) { if file.isDirectory { open(directory.appendingPathComponent(file.name, isDirectory: true)) } }

    func sortEntries() {
        entries.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            let result: ComparisonResult
            switch sort {
            case .name: result = lhs.name.localizedStandardCompare(rhs.name)
            case .size: result = lhs.size == rhs.size ? lhs.name.localizedStandardCompare(rhs.name) : (lhs.size < rhs.size ? .orderedAscending : .orderedDescending)
            case .modified: result = lhs.modificationTimeMilliseconds == rhs.modificationTimeMilliseconds ? lhs.name.localizedStandardCompare(rhs.name) : (lhs.modificationTimeMilliseconds < rhs.modificationTimeMilliseconds ? .orderedAscending : .orderedDescending)
            }
            return ascending ? result == .orderedAscending : result == .orderedDescending
        }
    }

    func createFolder() {
        guard let name = askName("New Folder", initial: "") else { return }
        do { try FileManager.default.createDirectory(at: directory.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: false); refresh() }
        catch { showError(error) }
    }

    func renameSelected() {
        guard selectedURLs.count == 1, let source = selectedURLs.first,
              let name = askName("Rename", initial: source.lastPathComponent), name != source.lastPathComponent else { return }
        do { try FileManager.default.moveItem(at: source, to: directory.appendingPathComponent(name)); refresh() }
        catch { showError(error) }
    }

    func deleteSelected() {
        let urls = selectedURLs
        guard !urls.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Move to Trash?"
        alert.informativeText = urls.count == 1 ? "Move \(urls[0].lastPathComponent) to the Trash?" : "Move \(urls.count) selected items to the Trash?"
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { for url in urls { try FileManager.default.trashItem(at: url, resultingItemURL: nil) }; refresh() }
        catch { refresh(); showError(error) }
    }

    private func askName(_ title: String, initial: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
        return name
    }

    private func showError(_ error: Error) {
        let alert = NSAlert(error: error)
        alert.runModal()
    }
}

private struct PanelDragItem: Codable {
    let session: UUID
    let fromLocal: Bool
    let directory: String
    let name: String
}

@MainActor
private enum PanelTransfer {
    static let pasteboardType = NSPasteboard.PasteboardType("org.tightvnc.viewer.panel-file")

    static func canAccept(_ items: [PanelDragItem], toLocal: Bool, model: ViewerModel, local: LocalFilesModel) -> Bool {
        guard !items.isEmpty, model.status.hasPrefix("Connected ·"), model.supportsFileTransfer,
              !model.fileTransferNeedsReconnect, model.fileTransferError == nil, !model.isTransferring,
              local.error == nil else { return false }
        let sourcePath = toLocal ? model.remotePath : local.directory.path
        let existing = Set((toLocal ? model.remoteFiles : local.entries).map(\.name))
        let names = Set(items.map(\.name))
        return names.count == items.count && names.isSubset(of: existing)
            && items.allSatisfy { $0.session == model.windowID && $0.fromLocal != toLocal && $0.directory == sourcePath }
    }

    static func start(_ items: [PanelDragItem], toLocal: Bool, model: ViewerModel, local: LocalFilesModel) {
        guard canAccept(items, toLocal: toLocal, model: model, local: local) else { return }
        let names = Set(items.map(\.name))
        if toLocal {
            model.downloadRemoteItems(named: names, to: local.directory)
        } else {
            let urls = local.entries.filter { names.contains($0.name) }.map { local.directory.appendingPathComponent($0.name) }
            model.uploadLocalItems(urls)
        }
    }
}

private struct RemoteFilesTable: NSViewRepresentable {
    let model: ViewerModel
    let local: LocalFilesModel?
    let destination: LocalFilesModel?
    let files: [RFBRemoteFile]
    let path: String
    let selected: Set<String>
    let isTransferring: Bool

    func makeCoordinator() -> Coordinator { Coordinator(model: model, local: local, destination: destination) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = RemoteScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.coordinator = context.coordinator
        scroll.registerForDraggedTypes([PanelTransfer.pasteboardType])
        let table = RemoteTableView()
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 30
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.registerForDraggedTypes([PanelTransfer.pasteboardType])
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.selectionHighlightStyle = .regular
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file")))
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.openRow(_:))
        table.coordinator = context.coordinator
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? RemoteTableView else { return }
        let coordinator = context.coordinator
        let hasParent = path != "/"
        let needsReload = coordinator.files != files || coordinator.hasParent != hasParent
        coordinator.isSyncing = true
        coordinator.files = files
        coordinator.hasParent = hasParent
        coordinator.isTransferring = isTransferring
        if needsReload { table.reloadData() }
        var indexes = IndexSet()
        for (index, file) in files.enumerated() where selected.contains(file.name) {
            indexes.insert(index + (hasParent ? 1 : 0))
        }
        if table.selectedRowIndexes != indexes {
            table.selectRowIndexes(indexes, byExtendingSelection: false)
        }
        coordinator.isSyncing = false
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let model: ViewerModel
        let local: LocalFilesModel?
        let destination: LocalFilesModel?
        var files: [RFBRemoteFile] = []
        var hasParent = false
        var isSyncing = false
        var isTransferring = false

        init(model: ViewerModel, local: LocalFilesModel?, destination: LocalFilesModel?) {
            self.model = model
            self.local = local
            self.destination = destination
        }
        func numberOfRows(in tableView: NSTableView) -> Int { files.count + (hasParent ? 1 : 0) }

        func file(at row: Int) -> RFBRemoteFile? {
            let index = row - (hasParent ? 1 : 0)
            return files.indices.contains(index) ? files[index] : nil
        }

        func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection indexes: IndexSet) -> IndexSet {
            guard !isTransferring else { return tableView.selectedRowIndexes }
            var result = indexes
            if hasParent { result.remove(0) }
            return result
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncing, let table = notification.object as? NSTableView else { return }
            let names = Set(table.selectedRowIndexes.compactMap { file(at: $0)?.name })
            if let local {
                if names != local.selected { local.selected = names }
            } else if names != model.selectedRemoteNames { model.selectedRemoteNames = names }
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard !isTransferring, let file = file(at: row) else { return nil }
            let data = PanelDragItem(session: model.windowID, fromLocal: local != nil,
                                     directory: local?.directory.path ?? model.remotePath, name: file.name)
            guard let encoded = try? JSONEncoder().encode(data) else { return nil }
            let item = NSPasteboardItem()
            item.setData(encoded, forType: PanelTransfer.pasteboardType)
            return item
        }

        func dragItems(_ info: NSDraggingInfo) -> [PanelDragItem]? {
            guard let source = info.draggingSource as? RemoteTableView,
                  let sourceCoordinator = source.coordinator,
                  sourceCoordinator.model === model, sourceCoordinator !== self,
                  let pasteboardItems = info.draggingPasteboard.pasteboardItems, !pasteboardItems.isEmpty else { return nil }
            let items = pasteboardItems.compactMap { item in
                item.data(forType: PanelTransfer.pasteboardType).flatMap { try? JSONDecoder().decode(PanelDragItem.self, from: $0) }
            }
            return items.count == pasteboardItems.count ? items : nil
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            guard let items = dragItems(info), let localPanel = local ?? destination,
                  PanelTransfer.canAccept(items, toLocal: local != nil, model: model, local: localPanel) else { return [] }
            tableView.setDropRow(-1, dropOperation: .above)
            return .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard let items = dragItems(info), let localPanel = local ?? destination,
                  PanelTransfer.canAccept(items, toLocal: local != nil, model: model, local: localPanel) else { return false }
            PanelTransfer.start(items, toLocal: local != nil, model: model, local: localPanel)
            return true
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let parent = hasParent && row == 0
            guard parent || file(at: row) != nil else { return nil }
            let file = file(at: row)
            let cell = NSTableCellView()
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: parent || file?.isDirectory == true ? "folder.fill" : "doc", accessibilityDescription: nil)
            icon.contentTintColor = parent || file?.isDirectory == true ? .systemOrange : .secondaryLabelColor
            icon.imageScaling = .scaleProportionallyDown
            let name = NSTextField(labelWithString: parent ? ".." : (file?.name ?? ""))
            name.lineBreakMode = .byTruncatingTail
            let size = NSTextField(labelWithString: file.map { $0.isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: Int64(clamping: $0.size), countStyle: .file) } ?? "")
            size.textColor = .secondaryLabelColor
            size.alignment = .left
            size.lineBreakMode = .byTruncatingTail
            let date = NSTextField(labelWithString: file.map { $0.modificationTimeMilliseconds > 0 ? Date(timeIntervalSince1970: Double($0.modificationTimeMilliseconds) / 1000).formatted(date: .numeric, time: .shortened) : "—" } ?? "")
            date.textColor = .secondaryLabelColor
            date.alignment = .left
            date.lineBreakMode = .byTruncatingTail
            let separator = NSBox()
            separator.boxType = .custom
            separator.borderWidth = 0
            separator.fillColor = NSColor.white.withAlphaComponent(0.13)
            for view in [icon, name, size, date, separator] as [NSView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(view)
            }
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 20),
                icon.heightAnchor.constraint(equalToConstant: 20),
                name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
                name.trailingAnchor.constraint(equalTo: size.leadingAnchor, constant: -10),
                name.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                size.leadingAnchor.constraint(equalTo: cell.centerXAnchor),
                size.widthAnchor.constraint(equalToConstant: 68),
                size.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                date.leadingAnchor.constraint(equalTo: size.trailingAnchor, constant: 10),
                date.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
                date.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                separator.leadingAnchor.constraint(equalTo: name.leadingAnchor),
                separator.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
                separator.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
                separator.heightAnchor.constraint(equalToConstant: 0.5)
            ])
            return cell
        }

        @objc func openRow(_ sender: NSTableView) {
            guard !isTransferring else { return }
            if hasParent && sender.clickedRow == 0 { openParent(); return }
            if let file = file(at: sender.clickedRow), file.isDirectory {
                if let local { local.openFolder(file) } else { model.openRemoteFolder(file) }
            }
        }

        func openParent() { if let local { local.goToParent() } else { model.goToParentFolder() } }

        func contextMenu(for table: NSTableView, row: Int) -> NSMenu? {
            guard !isTransferring, let file = file(at: row) else { return nil }
            if !table.selectedRowIndexes.contains(row) {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            let menu = NSMenu()
            menu.autoenablesItems = false
            if file.isDirectory && table.selectedRowIndexes.count == 1 {
                let open = NSMenuItem(title: "Open Folder", action: #selector(openSelected), keyEquivalent: "")
                open.target = self
                menu.addItem(open)
            }
            let download = NSMenuItem(title: local == nil ? "Download to This Mac" : "Upload to Remote", action: #selector(downloadSelected), keyEquivalent: "")
            download.target = self
            if local != nil { download.isEnabled = model.supportsFileTransfer && !model.fileTransferNeedsReconnect && model.fileTransferError == nil }
            if local == nil { download.isEnabled = destination?.error == nil }
            menu.addItem(download)
            let rename = NSMenuItem(title: "Rename…", action: #selector(renameSelected), keyEquivalent: "")
            rename.target = self
            rename.isEnabled = table.selectedRowIndexes.count == 1
            menu.addItem(rename)
            let delete = NSMenuItem(title: local == nil ? "Delete…" : "Move to Trash…", action: #selector(deleteSelected), keyEquivalent: "")
            delete.target = self
            menu.addItem(delete)
            return menu
        }
        @objc private func openSelected() {
            if let local, let selected = local.entries.first(where: { local.selected.contains($0.name) }) { local.openFolder(selected) }
            else if local == nil { model.openSelectedFolder() }
        }
        @objc private func downloadSelected() {
            if let local { model.uploadLocalItems(local.selectedURLs) }
            else if let destination { model.downloadSelected(to: destination.directory) }
        }
        @objc private func renameSelected() { if let local { local.renameSelected() } else { model.renameSelectedRemoteItem() } }
        @objc private func deleteSelected() { if let local { local.deleteSelected() } else { model.deleteSelectedRemoteItem() } }
    }

    @MainActor final class RemoteScrollView: NSScrollView {
        weak var coordinator: Coordinator?

        private func acceptedItems(_ sender: NSDraggingInfo) -> (Coordinator, LocalFilesModel, [PanelDragItem])? {
            guard let coordinator, let localPanel = coordinator.local ?? coordinator.destination,
                  let items = coordinator.dragItems(sender),
                  PanelTransfer.canAccept(items, toLocal: coordinator.local != nil, model: coordinator.model, local: localPanel) else { return nil }
            return (coordinator, localPanel, items)
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            acceptedItems(sender) == nil ? [] : .copy
        }
        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            acceptedItems(sender) == nil ? [] : .copy
        }
        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            guard let (coordinator, localPanel, items) = acceptedItems(sender) else { return false }
            PanelTransfer.start(items, toLocal: coordinator.local != nil, model: coordinator.model, local: localPanel)
            return true
        }
    }

    @MainActor final class RemoteTableView: NSTableView {
        weak var coordinator: Coordinator?
        override func mouseDown(with event: NSEvent) {
            let row = self.row(at: convert(event.locationInWindow, from: nil))
            if row == 0, let coordinator, coordinator.hasParent, !coordinator.isTransferring {
                if event.clickCount == 2 { coordinator.openParent() }
                return
            }
            super.mouseDown(with: event)
        }
        override func menu(for event: NSEvent) -> NSMenu? {
            let row = self.row(at: convert(event.locationInWindow, from: nil))
            return coordinator?.contextMenu(for: self, row: row)
        }
    }
}

private extension Image {
    func fileActionIcon() -> some View {
        self
            .font(.system(size: 16, weight: .medium))
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
    }
}

private extension View {
    func fileActionGroup() -> some View {
        background {
            if #available(macOS 26.0, *) {
                Color.clear.glassEffect(.regular, in: Capsule())
            } else {
                Capsule().fill(.thinMaterial)
            }
        }
        .overlay {
            Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.8)
                .allowsHitTesting(false)
        }
    }
}

private struct FileTransferIndicator: View {
    let state: FileTransferIndicatorState

    private var color: Color {
        switch state {
        case .idle, .transferring: .white
        case .completed: .green
        case .failed: .red
        }
    }

    private var description: String {
        switch state {
        case .idle: "No file transfer"
        case .transferring: "File transfer in progress"
        case .completed: "File transfer completed"
        case .failed: "File transfer failed"
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: state != .transferring)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate * .pi * 2 / 1.2
            Circle()
                .fill(color)
                .opacity(state == .transferring ? 0.25 + 0.75 * (0.5 + 0.5 * cos(phase)) : 1)
        }
        .frame(width: 8, height: 8)
        .accessibilityLabel(description)
        .help(description)
    }
}

private struct ScaleMenuControl: NSViewRepresentable {
    let model: ViewerModel
    let enabled: Bool

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.openMenu(_:)))
        button.isBordered = false
        button.setAccessibilityLabel("Scale")
        button.toolTip = "Change desktop scale"
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        button.isEnabled = enabled
        button.setAccessibilityValue(model.desktopScale.title)
    }

    @MainActor final class Coordinator: NSObject {
        private let model: ViewerModel
        init(model: ViewerModel) { self.model = model }

        @objc func openMenu(_ sender: NSButton) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            for scale in DesktopScale.allCases {
                let item = NSMenuItem(title: scale.title, action: #selector(selectScale(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = scale.rawValue
                item.state = model.desktopScale == scale ? .on : .off
                menu.addItem(item)
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: sender)
        }

        @objc private func selectScale(_ sender: NSMenuItem) {
            guard let raw = sender.representedObject as? String, let scale = DesktopScale(rawValue: raw) else { return }
            model.desktopScale = scale
        }
    }
}

private struct SessionActionsMenu: NSViewRepresentable {
    let model: ViewerModel
    let enabled: Bool

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.openMenu(_:)))
        button.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "More")
        button.bezelStyle = .texturedRounded
        button.toolTip = "More"
        button.setAccessibilityLabel("More")
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        if button.isEnabled != enabled { button.isEnabled = enabled }
    }

    @MainActor final class Coordinator: NSObject {
        let model: ViewerModel
        init(model: ViewerModel) { self.model = model }

        @objc func openMenu(_ sender: NSButton) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            let pause = item("Pause Screen Updates", action: #selector(togglePause))
            pause.state = model.updatesPaused ? .on : .off
            menu.addItem(pause)
            menu.addItem(.separator())

            let jpeg = NSMenu(title: "JPEG Quality")
            jpeg.autoenablesItems = false
            for level in 0...9 {
                let entry = item(level == 0 ? "Lossless" : "JPEG \(level)", action: #selector(setJPEG(_:)))
                entry.tag = level
                entry.state = model.jpegQuality == level ? .on : .off
                jpeg.addItem(entry)
            }
            addSubmenu(jpeg, to: menu, enabled: model.compressionType.supportsJPEG)

            let compression = NSMenu(title: "Compression")
            compression.autoenablesItems = false
            for type in RFBCompressionType.allCases {
                let entry = item(type.title, action: #selector(setCompression(_:)))
                entry.representedObject = type.rawValue
                entry.state = model.compressionType == type ? .on : .off
                compression.addItem(entry)
            }
            addSubmenu(compression, to: menu, enabled: true)

            let levels = NSMenu(title: "Compression Level")
            levels.autoenablesItems = false
            for level in 0...9 {
                let entry = item("Level \(level)", action: #selector(setLevel(_:)))
                entry.tag = level
                entry.state = model.compressionLevel == level ? .on : .off
                levels.addItem(entry)
            }
            addSubmenu(levels, to: menu, enabled: model.compressionType.supportsCompression)
            menu.addItem(.separator())

            let keys: [(String, [UInt32])] = [
                ("Ctrl–Shift–Escape", [0xFFE3, 0xFFE1, 0xFF1B]),
                ("Ctrl–Escape", [0xFFE3, 0xFF1B]),
                ("Alt–Tab", [0xFFE9, 0xFF09]),
                ("Alt–F4", [0xFFE9, 0xFFC1]),
                ("Shift–F10", [0xFFE1, 0xFFC7]),
                ("Print Screen", [0xFF61]),
                ("Pause / Break", [0xFF13])
            ]
            for (title, sequence) in keys {
                let entry = item(title, action: #selector(sendKeys(_:)))
                entry.representedObject = sequence
                entry.isEnabled = !model.viewOnly
                menu.addItem(entry)
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: sender)
        }

        private func item(_ title: String, action: Selector) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            return entry
        }

        private func addSubmenu(_ submenu: NSMenu, to menu: NSMenu, enabled: Bool) {
            let entry = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            entry.submenu = submenu
            entry.isEnabled = enabled
            menu.addItem(entry)
        }

        @objc private func togglePause() { model.updatesPaused.toggle() }
        @objc private func setJPEG(_ sender: NSMenuItem) { model.jpegQuality = sender.tag }
        @objc private func setLevel(_ sender: NSMenuItem) { model.compressionLevel = sender.tag }
        @objc private func setCompression(_ sender: NSMenuItem) {
            guard let rawValue = sender.representedObject as? String,
                  let type = RFBCompressionType(rawValue: rawValue) else { return }
            model.compressionType = type
        }
        @objc private func sendKeys(_ sender: NSMenuItem) {
            guard let sequence = sender.representedObject as? [UInt32] else { return }
            model.sendKeySequence(sequence)
        }
    }
}

private struct MonitorGlyph: View {
    let number: String
    let highlighted: Bool

    var body: some View {
        VStack(spacing: 1) {
            ZStack {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .stroke(highlighted ? Color.accentColor : Color.secondary, lineWidth: 1.4)
                    .frame(width: 17, height: 12)
                Text(number)
                    .font(.system(size: 7, weight: .semibold, design: .rounded))
            }
            RoundedRectangle(cornerRadius: 1).frame(width: 1.5, height: 2)
            Capsule().frame(width: 7, height: 1.2)
        }
        .frame(width: 21, height: 20)
        .accessibilityHidden(true)
    }
}

struct SessionWindowRoute: View {
    let sessionID: UUID
    @StateObject private var registry = SessionRegistry.shared

    var body: some View {
        if let model = registry.model(for: sessionID) {
            ViewerSessionView(model: model)
        } else {
            ContentUnavailableView(
                "Session Closed",
                systemImage: "xmark.circle",
                description: Text("This VNC session is no longer available.")
            )
            .frame(minWidth: 700, minHeight: 450)
        }
    }
}

private enum ViewerPane: String, CaseIterable, Identifiable {
    case desktop
    case files
    var id: String { rawValue }
    var title: String { self == .desktop ? "Desktop" : "File Transfer" }
}
