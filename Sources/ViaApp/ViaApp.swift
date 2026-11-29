import AppKit
import Darwin
import SwiftUI
import ViaCore

@main
struct ViaApp: App {
    @StateObject private var model = ViaModel()
    @Environment(\.openWindow) private var openWindow

    init() { signal(SIGPIPE, SIG_IGN) }

    var body: some Scene {
        Window("Via", id: "main") {
            Dashboard(model: model)
                .frame(minWidth: 820, minHeight: 590)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    model.refreshSetup()
                }
        }
        .defaultSize(width: 930, height: 650)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Profile") { model.editing = Profile() }
                    .keyboardShortcut("n")
                    .disabled(!model.canEdit)
            }
            CommandMenu("VPN") {
                Button(vpnActionTitle) {
                    if model.phase.canDisconnect { model.disconnect() }
                    else if model.phase == .unavailable { model.refreshSetup() }
                    else if model.phase == .idle, let profile = model.selected { model.connect(profile) }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(model.phase == .checking || model.phase == .stopping || (model.phase == .idle && model.selected == nil))
                Button("Connection Activity") { model.showActivity = true }
                    .keyboardShortcut("l", modifiers: .command)
            }
        }

        MenuBarExtra("Via", systemImage: model.phase == .connected ? "lock.shield.fill" : "lock.shield") {
            Text(model.active.map { "\(model.phase.rawValue) · \($0.name)" } ?? model.phase.rawValue)
            Divider()
            if model.phase == .unavailable {
                Button("Check VPN Status") { model.refreshSetup() }
            } else if model.phase.canDisconnect || model.phase == .stopping {
                Button(model.phase == .stopping ? "Disconnecting…" : "Disconnect") { model.disconnect() }
                    .disabled(model.phase == .stopping)
            } else if model.phase == .idle {
                ForEach(model.profiles) { profile in
                    Button("Connect to \(profile.name)") {
                        openDashboard()
                        model.selectedID = profile.id
                        model.connect(profile)
                    }
                }
            }
            Button("Open Via") { openDashboard() }
            Divider()
            Button("Quit Via") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
    }

    private var vpnActionTitle: String {
        switch model.phase {
        case .checking, .unavailable: "Check VPN Status"
        case .idle: "Connect"
        default: "Disconnect"
        }
    }

    private func openDashboard() {
        openWindow(id: "main")
        NSApp.activate()
    }
}
