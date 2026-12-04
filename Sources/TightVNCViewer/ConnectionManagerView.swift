import Combine
import AppKit
import Network
import RFB
import SwiftUI

@MainActor
private final class ConnectionManagerState: ObservableObject {
    @Published var connectionDraftID = UUID()
}

@MainActor
private final class ConnectionFormState: ObservableObject {
    @Published var didOpenSessionWindow = false
    @Published var focusHostRequest = UUID()
}

@MainActor
private final class AddressSearchState: ObservableObject {
    @Published var query = ""
}

@MainActor
private final class ProfileAvailabilityStore: ObservableObject {
    enum Status: Equatable { case checking, reachable, unreachable }
    private struct Entry {
        let host: String
        let port: String
        let token: UUID
        var status: Status
    }
    @Published private var entries: [UUID: Entry] = [:]
    private var connections: [UUID: NWConnection] = [:]

    func status(for profile: SavedConnectionProfile) -> Status? {
        guard let entry = entries[profile.id], entry.host == profile.host, entry.port == profile.port else { return nil }
        return entry.status
    }

    func check(_ profile: SavedConnectionProfile) {
        let token = UUID()
        entries[profile.id] = Entry(host: profile.host, port: profile.port, token: token, status: .checking)
        connections.removeValue(forKey: profile.id)?.cancel()
        let host = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let portText = profile.port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, let portNumber = UInt16(portText), portNumber > 0,
              let port = NWEndpoint.Port(rawValue: portNumber) else {
            finish(profile.id, token: token, reachable: false)
            return
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        connections[profile.id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Task { @MainActor in self?.finish(profile.id, token: token, reachable: true) }
            case .failed:
                Task { @MainActor in self?.finish(profile.id, token: token, reachable: false) }
            default: break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.finish(profile.id, token: token, reachable: false)
        }
    }

    func retainProfiles(_ profiles: [SavedConnectionProfile]) {
        let valid = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
        for id in Array(entries.keys) {
            guard let entry = entries[id] else { continue }
            if let profile = valid[id], entry.host == profile.host, entry.port == profile.port { continue }
            entries.removeValue(forKey: id)
            connections.removeValue(forKey: id)?.cancel()
        }
    }

    private func finish(_ id: UUID, token: UUID, reachable: Bool) {
        guard var entry = entries[id], entry.token == token, entry.status == .checking else { return }
        connections.removeValue(forKey: id)?.cancel()
        entry.status = reachable ? .reachable : .unreachable
        entries[id] = entry
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard self?.entries[id]?.token == token else { return }
            self?.entries.removeValue(forKey: id)
        }
    }
}

struct ContentView: View {
    @Environment(\.openWindow) private var openWindow
    @StateObject private var registry = SessionRegistry.shared
    @StateObject private var managerState = ConnectionManagerState()
    @StateObject private var availability = ProfileAvailabilityStore()

    private var selectedSession: ManagedSession? {
        registry.sessions.first(where: { $0.id == registry.selectedSessionID })
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                if registry.sessions.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "display.2")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("No Sessions").font(.headline)
                        Text("Open a connection to see it here.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(selection: $registry.selectedSessionID) {
                        ForEach(registry.sessions) { session in
                            HStack(spacing: 9) {
                                Circle()
                                    .fill(statusColor(for: session))
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(session.title).fontWeight(.medium).lineLimit(1)
                                    Text([session.host, session.status].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                            .tag(Optional(session.id))
                            .onTapGesture(count: 2) { openWindow(value: session.id) }
                            .contextMenu {
                                Button("Open", systemImage: "macwindow") {
                                    openWindow(value: session.id)
                                }
                                .disabled(!session.connected)

                                Button("Disconnect", systemImage: "xmark.circle") {
                                    registry.disconnect(session.id)
                                }
                                .disabled(!session.connected)

                                Divider()

                                Button("Close", systemImage: "xmark.square", role: .destructive) {
                                    registry.close(session.id)
                                }
                            }
                        }
                    }
                    .listStyle(.sidebar)
                }

                Divider()
                HStack(spacing: 8) {
                    Button("Open", systemImage: "macwindow") {
                        if let id = registry.selectedSessionID { openWindow(value: id) }
                    }
                    .disabled(selectedSession?.connected != true)
                    Button("Disconnect", systemImage: "xmark.circle") {
                        if let id = registry.selectedSessionID { registry.disconnect(id) }
                    }
                    .disabled(selectedSession?.connected != true)
                    Button("Close", systemImage: "xmark.square", role: .destructive) {
                        if let id = registry.selectedSessionID { registry.close(id) }
                    }
                    .disabled(selectedSession == nil)
                }
                .buttonStyle(.borderless)
                .padding(10)
            }
            .navigationSplitViewColumnWidth(min: 250, ideal: 310, max: 360)
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(.white.opacity(0.12))
                    .frame(width: 1)
                    .frame(maxHeight: .infinity)
                    .ignoresSafeArea(.container, edges: .vertical)
                    .allowsHitTesting(false)
            }
        } detail: {
            ConnectionFormView(availability: availability, onNew: { managerState.connectionDraftID = UUID() }) { sessionID in
                registry.selectedSessionID = sessionID
                openWindow(value: sessionID)
                managerState.connectionDraftID = UUID()
            }
            .id(managerState.connectionDraftID)
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar(removing: .sidebarToggle)
        .frame(minWidth: 980, minHeight: 620)
        .onChange(of: registry.sessions.map(\.id)) { _, ids in
            if let selectedID = registry.selectedSessionID, !ids.contains(selectedID) {
                registry.selectedSessionID = nil
            }
        }
    }

    private func statusColor(for session: ManagedSession) -> Color {
        if session.status.hasPrefix("Connected") { return .green }
        if session.status.hasPrefix("Connecting") || session.status.hasPrefix("Starting") || session.status.hasPrefix("Negotiating")
            || session.status.hasPrefix("Reconnecting") {
            return .orange
        }
        return .secondary
    }
}

private struct ConnectionFormView: View {
    @ObservedObject var availability: ProfileAvailabilityStore
    let onNew: () -> Void
    let onConnected: (UUID) -> Void

    @StateObject private var model = ViewerModel()
    @StateObject private var formState = ConnectionFormState()
    @StateObject private var addressSearch = AddressSearchState()

    private var visibleProfiles: [SavedConnectionProfile] {
        let query = addressSearch.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 3 else { return model.connectionProfiles }
        return model.connectionProfiles.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.host.localizedCaseInsensitiveContains(query)
        }
    }

    private var isConnecting: Bool {
        model.status.hasPrefix("Starting") || model.status.hasPrefix("Connecting") || model.status.hasPrefix("Negotiating")
            || model.status.hasPrefix("Reconnecting")
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Button(action: onNew) {
                            Image(systemName: "plus")
                                .font(.system(size: 16, weight: .medium))
                                .frame(width: 38, height: 36)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassAction()
                        .help("Start a new VNC connection")
                        .accessibilityLabel("New connection")
                        GeometryReader { geometry in
                            let width = max(0, geometry.size.width - 20)
                            HStack(spacing: 10) {
                                HostAddressField(host: $model.host, password: $model.password,
                                                 enabled: !isConnecting, focusRequest: formState.focusHostRequest,
                                                 onSubmit: { model.connect() })
                                    .frame(height: 22)
                                    .connectionInputStyle()
                                    .frame(width: width * 0.5)
                                TextField("5900", text: Binding(
                                    get: { model.port == "5900" ? "" : model.port },
                                    set: { model.port = $0.isEmpty ? "5900" : $0 }
                                ))
                                    .textFieldStyle(.plain)
                                    .connectionInputStyle()
                                    .frame(width: width * 0.2)
                                    .accessibilityLabel("Port, default 5900")
                                    .disabled(isConnecting)
                                SecureField("VNC password", text: $model.password)
                                    .textFieldStyle(.plain)
                                    .connectionInputStyle()
                                    .frame(width: width * 0.3)
                                    .onSubmit { if !isConnecting { model.connect() } }
                                    .disabled(isConnecting)
                            }
                            .frame(height: 36)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        Button {
                            model.saveConnectionProfile()
                        } label: {
                            Image(systemName: "flag.fill")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(.cyan)
                                .frame(width: 38, height: 36)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassAction()
                        .disabled(isConnecting)
                        .help(model.selectedProfileID == nil ? "Save Profile" : "Update Profile")
                        .accessibilityLabel(model.selectedProfileID == nil ? "Save Profile" : "Update Profile")
                        if isConnecting {
                            Button { model.disconnect() } label: {
                                Label("Cancel", systemImage: "xmark.circle")
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(width: 112, height: 36)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .glassAction()
                        } else {
                            Button { model.connect() } label: {
                                Label("Connect", systemImage: "point.3.connected.trianglepath.dotted")
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(width: 112, height: 36)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.white)
                            .glassAction(tint: .accentColor)
                            .keyboardShortcut(.return, modifiers: .command)
                        }
                    }
                }
                .padding(14)
                .glassPanel()

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 14) {
                        Toggle("SSH tunnel", isOn: $model.useSSHTunnel)
                            .foregroundStyle(model.useSSHTunnel ? Color.primary : Color.secondary)
                            .help("Use the system ssh client. The SSH host key must already be trusted.")
                            .fixedSize()
                        Toggle("Require TLS", isOn: $model.requireTLS)
                            .foregroundStyle(model.requireTLS ? Color.primary : Color.secondary)
                            .help("Require VeNCrypt TLS with a certificate trusted by macOS.")
                            .fixedSize()
                        Spacer(minLength: 8)
                        QualityMenuButton(model: model)
                    }
                    .font(.callout)
                    if model.useSSHTunnel {
                        HStack(spacing: 10) {
                            TextField("SSH host or user@host", text: $model.sshEndpoint)
                                .textFieldStyle(.roundedBorder)
                            TextField("SSH port", text: $model.sshPort)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 86)
                            Text("Keys/ssh-agent only")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .glassPanel()
                .disabled(isConnecting)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            .disabled(model.isArchivingProfiles)

            addressBook
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
        }
        .padding(.top, 12)
        .ignoresSafeArea(.container, edges: .top)
        .background {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                LinearGradient(
                    colors: [.accentColor.opacity(0.10), .clear, .accentColor.opacity(0.04)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
            .ignoresSafeArea()
        }
        .alert("ClusterVNC", isPresented: $model.showingAlert) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.alertMessage) }
        .onChange(of: model.status) { _, status in
            guard status.hasPrefix("Connected ·"), !formState.didOpenSessionWindow else { return }
            formState.didOpenSessionWindow = true
            onConnected(model.windowID)
        }
        .onChange(of: model.connectionProfiles) { _, profiles in
            availability.retainProfiles(profiles)
        }
        .onDisappear {
            guard !formState.didOpenSessionWindow else { return }
            model.disconnect()
            SessionRegistry.shared.unregister(model.windowID)
        }
    }

    private var addressBook: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search", text: $addressSearch.query)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Search saved connections by name or IP")
                    if !addressSearch.query.isEmpty {
                        Button {
                            addressSearch.query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear search")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(height: 32)
                .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .frame(maxWidth: .infinity)
                HStack(spacing: 0) {
                    ArchiveActionButton(exporting: true) {
                        model.exportConnectionProfiles()
                    }
                    .help("Export address book to KeePass")
                    .accessibilityLabel("Export address book to KeePass")
                    Rectangle().fill(.white.opacity(0.22)).frame(width: 1, height: 20)
                        .accessibilityHidden(true)
                    ArchiveActionButton(exporting: false) {
                        model.importConnectionProfiles()
                    }
                    .help("Import address book from KeePass")
                    .accessibilityLabel("Import address book from KeePass")
                }
                .buttonStyle(.plain)
                .glassAction()
                .disabled(model.isArchivingProfiles)
                if model.isArchivingProfiles { ProgressView().controlSize(.small) }
            }
            .padding(14)
            Divider()
            if model.connectionProfiles.isEmpty {
                ContentUnavailableView(
                    "No Saved Connections",
                    systemImage: "book.closed",
                    description: Text("Enter the server details above, then use the flag button to save.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visibleProfiles.isEmpty {
                ContentUnavailableView.search(text: addressSearch.query.trimmingCharacters(in: .whitespacesAndNewlines))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $model.selectedProfileID) {
                    ForEach(visibleProfiles) { profile in
                        SavedProfileRow(profile: profile, model: model, availability: availability) {
                            model.selectedProfileID = profile.id
                            formState.focusHostRequest = UUID()
                        }
                        .tag(profile.id)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassPanel()
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .disabled(isConnecting || model.isArchivingProfiles)
    }
}

private struct ArchiveActionButton: View {
    let exporting: Bool
    let action: () -> Void
    @StateObject private var hover = ProfileRowHoverState()

    var body: some View {
        Button(action: action) {
            Canvas { context, _ in
                let style = StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
                let color = hover.isHovered ? Color.primary : Color.secondary
                var box = Path()
                box.move(to: CGPoint(x: 6.5, y: 7))
                box.addLine(to: CGPoint(x: 5.5, y: 7))
                box.addQuadCurve(to: CGPoint(x: 3.5, y: 9), control: CGPoint(x: 3.5, y: 7))
                box.addLine(to: CGPoint(x: 3.5, y: 16.5))
                box.addQuadCurve(to: CGPoint(x: 5.5, y: 18.5), control: CGPoint(x: 3.5, y: 18.5))
                box.addLine(to: CGPoint(x: 12.5, y: 18.5))
                box.addQuadCurve(to: CGPoint(x: 14.5, y: 16.5), control: CGPoint(x: 14.5, y: 18.5))
                box.addLine(to: CGPoint(x: 14.5, y: 9))
                box.addQuadCurve(to: CGPoint(x: 12.5, y: 7), control: CGPoint(x: 14.5, y: 7))
                box.addLine(to: CGPoint(x: 11.5, y: 7))
                context.stroke(box, with: .color(color), style: style)

                var arrow = Path()
                arrow.move(to: CGPoint(x: 9, y: 2))
                arrow.addLine(to: CGPoint(x: 9, y: 12))
                let tipY: CGFloat = exporting ? 2 : 12
                let wingY: CGFloat = exporting ? 5 : 9
                arrow.move(to: CGPoint(x: 6, y: wingY))
                arrow.addLine(to: CGPoint(x: 9, y: tipY))
                arrow.addLine(to: CGPoint(x: 12, y: wingY))
                context.stroke(arrow, with: .color(color), style: style)
            }
            .frame(width: 18, height: 20)
            .frame(width: 38, height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovered = $0 }
        .animation(.easeInOut(duration: 0.15), value: hover.isHovered)
    }
}

@MainActor
private final class ProfileRowHoverState: ObservableObject {
    @Published var isHovered = false
}

private struct SavedProfileRow: View {
    let profile: SavedConnectionProfile
    @ObservedObject var model: ViewerModel
    @ObservedObject var availability: ProfileAvailabilityStore
    let onEdit: () -> Void
    @StateObject private var hover = ProfileRowHoverState()

    private var showsActions: Bool { hover.isHovered || model.selectedProfileID == profile.id }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .foregroundStyle(.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.name).fontWeight(.medium).lineLimit(1)
                Text("\(profile.host):\(profile.port)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if profile.useSSHTunnel == true {
                Label("SSH", systemImage: "lock.shield")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 5) {
                Button {
                    availability.check(profile)
                } label: {
                    Group {
                        switch availability.status(for: profile) {
                        case .checking:
                            ProgressView().controlSize(.small).scaleEffect(0.7)
                        case .reachable:
                            Image(systemName: "circle.fill").foregroundStyle(.green)
                        case .unreachable:
                            Image(systemName: "circle.fill").foregroundStyle(.red)
                        case nil:
                            Image(systemName: "bolt.fill").foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Check direct TCP access to \(profile.host):\(profile.port)")
                .accessibilityLabel("Check TCP access to \(profile.name)")
                .accessibilityValue(availability.status(for: profile).map { status in
                    switch status {
                    case .checking: "Checking"
                    case .reachable: "Reachable"
                    case .unreachable: "Unreachable"
                    }
                } ?? "Not checked")
                .opacity(showsActions || availability.status(for: profile) != nil ? 1 : 0)
                .allowsHitTesting(showsActions || availability.status(for: profile) != nil)
                .accessibilityHidden(!showsActions && availability.status(for: profile) == nil)

                HStack(spacing: 5) {
                ProfileActionButton(symbol: "xmark") {
                    model.removeConnectionProfile(id: profile.id)
                }
                .help("Remove \(profile.name)")
                .accessibilityLabel("Remove \(profile.name)")

                ProfileActionButton(symbol: "pencil", action: onEdit)
                .help("Edit connection details above, then save with the flag")
                .accessibilityLabel("Edit \(profile.name)")

                ProfileActionButton(symbol: "arrow.right.circle.fill") {
                    model.selectedProfileID = profile.id
                    model.connect()
                }
                .help("Connect to \(profile.name)")
                .accessibilityLabel("Connect to \(profile.name)")
                }
                .opacity(showsActions ? 1 : 0)
                .allowsHitTesting(showsActions)
                .accessibilityHidden(!showsActions)
            }
            .font(.system(size: 12, weight: .medium))
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onHover { hover.isHovered = $0 }
    }
}

private struct ProfileActionButton: View {
    let symbol: String
    let action: () -> Void
    @StateObject private var hover = ProfileRowHoverState()

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .foregroundStyle(hover.isHovered ? Color.white : Color.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .onHover { hover.isHovered = $0 }
        .animation(.easeInOut(duration: 0.15), value: hover.isHovered)
    }
}

private struct HostAddressField: NSViewRepresentable {
    @Binding var host: String
    @Binding var password: String
    let enabled: Bool
    let focusRequest: UUID
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Host or IP address"
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.submit(_:))
        field.sendsWholeSearchString = true
        field.maximumRecents = 0
        field.setAccessibilityLabel("Host or IP address")
        if let cell = field.cell as? NSSearchFieldCell {
            cell.searchButtonCell = nil
            cell.cancelButtonCell?.target = context.coordinator
            cell.cancelButtonCell?.action = #selector(Coordinator.clear(_:))
        }
        context.coordinator.field = field
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != host { field.stringValue = host }
        field.isEnabled = enabled
        if context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            DispatchQueue.main.async { [weak field] in
                if let field, field.isEnabled { field.window?.makeFirstResponder(field) }
            }
        }
    }

    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: HostAddressField
        weak var field: NSSearchField?
        var lastFocusRequest: UUID

        init(parent: HostAddressField) { self.parent = parent; self.lastFocusRequest = parent.focusRequest }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.host = field.stringValue
        }

        @objc func clear(_ sender: Any?) {
            parent.host = ""
            parent.password = ""
            field?.stringValue = ""
            if let field { field.window?.makeFirstResponder(field) }
        }

        @objc func submit(_ sender: Any?) {
            if parent.enabled { parent.onSubmit() }
        }
    }
}

private extension View {
    func connectionInputStyle() -> some View {
        padding(.horizontal, 10)
            .frame(height: 32)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    func glassAction(tint: Color? = nil) -> some View {
        background {
            if #available(macOS 26.0, *) {
                if let tint {
                    Color.clear.glassEffect(.regular.tint(tint.opacity(0.55)).interactive(), in: Capsule())
                } else {
                    Color.clear.glassEffect(.regular.interactive(), in: Capsule())
                }
            } else {
                Capsule().fill(.thinMaterial)
                    .overlay { Capsule().fill((tint ?? .clear).opacity(0.38)) }
            }
        }
        .overlay {
            Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.8)
                .allowsHitTesting(false)
        }
    }

    func glassPanel() -> some View {
        background {
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.thinMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(.white.opacity(0.13), lineWidth: 0.7)
                    }
            }
        }
    }
}

private struct QualityMenuButton: View {
    let model: ViewerModel

    var body: some View {
        QualityMenuControl(model: model)
            .frame(width: 142, height: 36)
            .overlay {
                HStack(spacing: 8) {
                    JackalLineIcon().frame(width: 22, height: 22)
                    Text("Quality").font(.system(size: 13, weight: .semibold))
                    Rectangle().fill(.white.opacity(0.25)).frame(width: 1, height: 20)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(.white.opacity(0.94))
                .allowsHitTesting(false)
            }
            .glassAction()
            .help("Choose color depth and remote image encoding")
    }
}

private struct QualityMenuControl: NSViewRepresentable {
    let model: ViewerModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.openMenu(_:)))
        button.isBordered = false
        button.setAccessibilityLabel("Quality")
        button.toolTip = "Choose color depth and remote image encoding"
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {}

    @MainActor final class Coordinator: NSObject {
        private let model: ViewerModel
        init(model: ViewerModel) { self.model = model }

        @objc func openMenu(_ sender: NSButton) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            let depths = NSMenu(title: "Color depth")
            for depth in RFBColorDepth.allCases {
                let entry = item(depth.title, action: #selector(setDepth(_:)))
                entry.tag = depth.rawValue
                entry.state = model.colorDepth == depth ? .on : .off
                depths.addItem(entry)
            }
            addSubmenu(depths, to: menu)
            menu.addItem(.separator())
            let compression = NSMenu(title: "Compression")
            for type in RFBCompressionType.allCases {
                let entry = item(type.title, action: #selector(setCompression(_:)))
                entry.representedObject = type.rawValue
                entry.state = model.compressionType == type ? .on : .off
                compression.addItem(entry)
            }
            addSubmenu(compression, to: menu)
            if model.compressionType.supportsCompression {
                menu.addItem(.separator())
                let levels = NSMenu(title: "Compression level")
                for level in 0...9 {
                    let entry = item("Level \(level)", action: #selector(setLevel(_:)))
                    entry.tag = level
                    entry.state = model.compressionLevel == level ? .on : .off
                    levels.addItem(entry)
                }
                addSubmenu(levels, to: menu)
                if model.compressionType.supportsJPEG {
                    let jpeg = NSMenu(title: "JPEG quality")
                    for level in 0...9 {
                        let entry = item(level == 0 ? "Lossless" : "JPEG \(level)", action: #selector(setJPEG(_:)))
                        entry.tag = level
                        entry.state = model.jpegQuality == level ? .on : .off
                        jpeg.addItem(entry)
                    }
                    addSubmenu(jpeg, to: menu)
                }
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: sender)
        }

        private func item(_ title: String, action: Selector) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            return entry
        }

        private func addSubmenu(_ submenu: NSMenu, to menu: NSMenu) {
            submenu.autoenablesItems = false
            let entry = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            entry.submenu = submenu
            menu.addItem(entry)
        }

        @objc private func setDepth(_ sender: NSMenuItem) {
            if let depth = RFBColorDepth(rawValue: sender.tag) { model.colorDepth = depth }
        }
        @objc private func setCompression(_ sender: NSMenuItem) {
            if let raw = sender.representedObject as? String, let type = RFBCompressionType(rawValue: raw) {
                model.compressionType = type
            }
        }
        @objc private func setLevel(_ sender: NSMenuItem) { model.compressionLevel = sender.tag }
        @objc private func setJPEG(_ sender: NSMenuItem) { model.jpegQuality = sender.tag }
    }
}

private struct JackalLineIcon: View {
    var body: some View {
        Canvas { context, size in
            var drawingContext = context
            drawingContext.scaleBy(x: size.width / 32, y: size.height / 30)
            let style = StrokeStyle(lineWidth: 1.55, lineCap: .round, lineJoin: .round)
            let ink = Color.white.opacity(0.96)

            var silhouette = Path()
            silhouette.move(to: CGPoint(x: 7.5, y: 9))
            silhouette.addLine(to: CGPoint(x: 5.5, y: 1.8))
            silhouette.addLine(to: CGPoint(x: 13.2, y: 7.5))
            silhouette.move(to: CGPoint(x: 18.8, y: 7.5))
            silhouette.addLine(to: CGPoint(x: 26.5, y: 1.8))
            silhouette.addLine(to: CGPoint(x: 24.5, y: 9))
            silhouette.move(to: CGPoint(x: 7.5, y: 9))
            silhouette.addLine(to: CGPoint(x: 12, y: 7.7))
            silhouette.addLine(to: CGPoint(x: 16, y: 8.5))
            silhouette.addLine(to: CGPoint(x: 20, y: 7.7))
            silhouette.addLine(to: CGPoint(x: 24.5, y: 9))
            silhouette.addLine(to: CGPoint(x: 30, y: 12.2))
            silhouette.addLine(to: CGPoint(x: 25.2, y: 17.2))
            silhouette.addLine(to: CGPoint(x: 21.7, y: 18.8))
            silhouette.addLine(to: CGPoint(x: 20, y: 25.5))
            silhouette.addLine(to: CGPoint(x: 17, y: 22.2))
            silhouette.addLine(to: CGPoint(x: 15, y: 22.2))
            silhouette.addLine(to: CGPoint(x: 12, y: 25.5))
            silhouette.addLine(to: CGPoint(x: 10.3, y: 18.8))
            silhouette.addLine(to: CGPoint(x: 6.8, y: 17.2))
            silhouette.addLine(to: CGPoint(x: 2, y: 12.2))
            silhouette.closeSubpath()

            var details = Path()
            details.move(to: CGPoint(x: 7.6, y: 6.2))
            details.addLine(to: CGPoint(x: 9.5, y: 8.1))
            details.move(to: CGPoint(x: 24.4, y: 6.2))
            details.addLine(to: CGPoint(x: 22.5, y: 8.1))
            details.move(to: CGPoint(x: 9.3, y: 11.4))
            details.addLine(to: CGPoint(x: 12.1, y: 10.4))
            details.addLine(to: CGPoint(x: 14.3, y: 11.6))
            details.addLine(to: CGPoint(x: 12.1, y: 12.5))
            details.closeSubpath()
            details.move(to: CGPoint(x: 17.7, y: 11.6))
            details.addLine(to: CGPoint(x: 19.9, y: 10.4))
            details.addLine(to: CGPoint(x: 22.7, y: 11.4))
            details.addLine(to: CGPoint(x: 19.9, y: 12.5))
            details.closeSubpath()
            details.move(to: CGPoint(x: 14.2, y: 16.4))
            details.addLine(to: CGPoint(x: 16, y: 15.5))
            details.addLine(to: CGPoint(x: 17.8, y: 16.4))
            details.addLine(to: CGPoint(x: 16, y: 18.2))
            details.closeSubpath()
            details.move(to: CGPoint(x: 16, y: 18.2))
            details.addLine(to: CGPoint(x: 16, y: 20.3))
            details.move(to: CGPoint(x: 16, y: 20.3))
            details.addQuadCurve(to: CGPoint(x: 12.8, y: 19.3), control: CGPoint(x: 14.2, y: 21.2))
            details.move(to: CGPoint(x: 16, y: 20.3))
            details.addQuadCurve(to: CGPoint(x: 19.2, y: 19.3), control: CGPoint(x: 17.8, y: 21.2))

            drawingContext.stroke(silhouette, with: .color(ink), style: style)
            drawingContext.stroke(details, with: .color(ink), style: style)
        }
        .accessibilityHidden(true)
    }
}
