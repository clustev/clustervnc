import AppKit
import SwiftUI

@MainActor
private final class ClusterVNCAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let count = SessionRegistry.shared.activeSessionCount
        guard count > 0 else { return .terminateNow }

        let alert = NSAlert()
        alert.messageText = "Quit ClusterVNC?"
        alert.informativeText = count == 1
            ? "An active session will be disconnected. Are you sure you want to quit?"
            : "\(count) active sessions will be disconnected. Are you sure you want to quit?"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
}

@main
struct ClusterVNCApp: App {
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(ClusterVNCAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("ClusterVNC", id: "viewer") {
            ContentView()
        }
        .defaultSize(width: 1220, height: 820)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Connection Window") {
                    openWindow(id: "viewer")
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            CommandGroup(after: .newItem) {
                Button("Connections") {
                    openWindow(id: "viewer")
                }
                .keyboardShortcut("0", modifiers: .command)
            }
        }

        WindowGroup("ClusterVNC Session", for: UUID.self) { $sessionID in
            if let sessionID {
                SessionWindowRoute(sessionID: sessionID)
            } else {
                ContentUnavailableView("No Session Selected", systemImage: "display.2")
            }
        }
        .defaultSize(width: 1280, height: 820)
    }
}
