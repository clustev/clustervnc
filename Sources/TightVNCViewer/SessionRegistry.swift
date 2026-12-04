import AppKit
import Combine
import SwiftUI

struct ManagedSession: Identifiable, Equatable {
    let id: UUID
    var title: String
    var host: String
    var status: String
    var connected: Bool
}

@MainActor
final class SessionRegistry: ObservableObject {
    static let shared = SessionRegistry()

    @Published private(set) var sessions: [ManagedSession] = []
    @Published var selectedSessionID: UUID?

    var activeSessionCount: Int {
        sessions.filter { session in
            session.connected || session.status.localizedCaseInsensitiveContains("reconnecting")
                || session.status.hasPrefix("Reconnect attempt ")
        }.count
    }

    private final class WeakWindow {
        weak var value: NSWindow?
        init(_ value: NSWindow) { self.value = value }
    }

    private var windows: [UUID: WeakWindow] = [:]
    private var models: [UUID: ViewerModel] = [:]

    func register(_ model: ViewerModel) {
        models[model.windowID] = model
        refresh(model)
    }

    func refresh(_ model: ViewerModel) {
        guard models[model.windowID] != nil else { return }
        let host = model.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = model.remoteName.isEmpty ? (host.isEmpty ? "New Viewer" : host) : model.remoteName
        let item = ManagedSession(
            id: model.windowID,
            title: title,
            host: host,
            status: model.status,
            connected: model.status.hasPrefix("Connected ·")
        )
        if let index = sessions.firstIndex(where: { $0.id == item.id }) {
            sessions[index] = item
        } else {
            sessions.append(item)
        }
        windows[model.windowID]?.value?.title = "\(title) · \(model.status)"
        sessions.sort {
            let order = $0.title.localizedCaseInsensitiveCompare($1.title)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }

    func attachWindow(_ window: NSWindow, to id: UUID) {
        windows[id] = WeakWindow(window)
        if let model = models[id] { refresh(model) }
    }

    func model(for id: UUID) -> ViewerModel? {
        models[id]
    }

    func focus(_ id: UUID) {
        guard let window = windows[id]?.value else {
            windows[id] = nil
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func disconnect(_ id: UUID) {
        models[id]?.disconnect()
    }

    func close(_ id: UUID) {
        let window = windows[id]?.value
        window?.close()
        models[id]?.disconnect()
        unregister(id)
    }

    func unregister(_ id: UUID) {
        sessions.removeAll { $0.id == id }
        if selectedSessionID == id { selectedSessionID = nil }
        windows[id] = nil
        models[id] = nil
    }
}

@MainActor
struct WindowAccessor: NSViewRepresentable {
    let sessionID: UUID

    func makeNSView(context: Context) -> SessionWindowObserver {
        SessionWindowObserver(sessionID: sessionID)
    }

    func updateNSView(_ nsView: SessionWindowObserver, context: Context) {
        nsView.sessionID = sessionID
        nsView.attachCurrentWindow()
    }
}

@MainActor
final class SessionWindowObserver: NSView {
    var sessionID: UUID

    init(sessionID: UUID) {
        self.sessionID = sessionID
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attachCurrentWindow()
    }

    func attachCurrentWindow() {
        guard let window else { return }
        SessionRegistry.shared.attachWindow(window, to: sessionID)
    }
}
