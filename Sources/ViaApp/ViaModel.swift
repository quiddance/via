import AppKit
import ServiceManagement
import SwiftUI
import ViaCore

@MainActor
final class ViaModel: ObservableObject {
    enum Phase: String {
        case idle = "Disconnected"
        case signingIn = "Signing in"
        case connecting = "Connecting"
        case connected = "Connected"
        case reconnecting = "Reconnecting"
        case stopping = "Disconnecting"

        var transitioning: Bool { self != .idle && self != .connected }
    }

    enum Setup: Equatable {
        case missingEngine, needsSigning, disabled, approval, ready
    }

    struct Activity: Identifiable {
        let id = UUID()
        let time = Date()
        let title: String
        let issue: Bool
    }

    @Published private(set) var profiles: [Profile]
    @Published var selectedID: UUID? {
        didSet { defaults.set(selectedID?.uuidString, forKey: "selectedProfile") }
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var setup: Setup = .missingEngine
    @Published private(set) var since: Date?
    @Published private(set) var activity: [Activity] = []
    @Published var issue: String?
    @Published var editing: Profile?
    @Published var signingIn: Profile?
    @Published var showActivity = false
    @Published var showSetup = false

    var selected: Profile? { profiles.first { $0.id == selectedID } }
    var active: Profile? { activeProfile }
    var canEdit: Bool { phase == .idle }

    private let defaults: UserDefaults
    private let credentials = Credentials()
    private let service = SMAppService.daemon(plistName: TunnelIPC.service + ".plist")
    private var authProcess: Process?
    private var connection: NSXPCConnection?
    private var attempt: UUID?
    private var deadline: Task<Void, Never>?
    private var activeProfile: Profile?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: "profiles").flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? []
        profiles = saved
        let last = defaults.string(forKey: "selectedProfile").flatMap(UUID.init(uuidString:))
        selectedID = saved.first { $0.id == last }?.id ?? saved.first?.id
        refreshSetup()
    }

    func refreshSetup() {
        guard OpenConnect.isInstalled else { setup = .missingEngine; return }
        guard TunnelIPC.peerRequirement(identifier: TunnelIPC.service) != nil else { setup = .needsSigning; return }
        switch service.status {
        case .enabled: setup = .ready
        case .requiresApproval: setup = .approval
        default: setup = .disabled
        }
    }

    func enableService() {
        do {
            try service.register()
            refreshSetup()
            if setup == .approval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            refreshSetup()
            if setup == .approval { SMAppService.openSystemSettingsLoginItems() }
            else { report(error.localizedDescription) }
        }
    }

    func openApproval() { SMAppService.openSystemSettingsLoginItems() }

    func save(_ profile: Profile) throws {
        guard canEdit else { throw ViaError.busy }
        var cleaned = profile
        cleaned.name = cleaned.name.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned.username = cleaned.username.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned.group = cleaned.group.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned.server = try Profile.serverURL(profile.server).absoluteString
        if cleaned.name.isEmpty { cleaned.name = cleaned.host }
        var updated = profiles
        if let index = updated.firstIndex(where: { $0.id == cleaned.id }) {
            let previous = updated[index]
            if previous.server != cleaned.server || previous.username != cleaned.username ||
                previous.login != cleaned.login || previous.vpnProtocol != cleaned.vpnProtocol || previous.group != cleaned.group {
                try credentials.remove(for: cleaned.id)
            }
            updated[index] = cleaned
        } else {
            updated.append(cleaned)
        }
        try persist(updated)
        selectedID = cleaned.id
        issue = nil
    }

    func delete(_ profile: Profile) {
        do {
            guard canEdit else { throw ViaError.busy }
            try credentials.remove(for: profile.id)
            try persist(profiles.filter { $0.id != profile.id })
            if selectedID == profile.id { selectedID = profiles.first?.id }
        } catch { report(error.localizedDescription) }
    }

    func forget(_ profile: Profile) {
        do {
            try credentials.remove(for: profile.id)
            record("Removed saved password", issue: false)
        } catch { report(error.localizedDescription) }
    }

    func connect(_ profile: Profile, prompt: Bool = false) {
        guard phase == .idle else { return }
        refreshSetup()
        guard setup == .ready else { showSetup = true; return }
        issue = nil
        if profile.login == .browser {
            begin(profile, password: nil, remember: false)
        } else if prompt {
            signingIn = profile
        } else {
            do {
                if let password = try credentials.password(for: profile.id) {
                    begin(profile, password: password, remember: false)
                } else {
                    signingIn = profile
                }
            } catch {
                report(error.localizedDescription)
                signingIn = profile
            }
        }
    }

    func begin(_ profile: Profile, password: String?, remember: Bool) {
        guard phase == .idle else { return }
        let token = UUID()
        attempt = token
        activeProfile = profile
        phase = .signingIn
        issue = nil
        record("Signing in to \(profile.name)")
        setDeadline(for: token, seconds: profile.login == .browser ? 300 : 45)
        do {
            authProcess = try Authentication.run(profile: profile, password: password) { [weak self] result in
                guard let self, self.attempt == token else { return }
                self.authProcess = nil
                switch result {
                case .failure(let error): self.finish(issue: error.localizedDescription)
                case .success(let request):
                    if remember, let password {
                        do { try self.credentials.save(password, for: profile.id) }
                        catch { self.report(error.localizedDescription) }
                    }
                    self.phase = .connecting
                    self.record("Gateway sign-in complete")
                    self.setDeadline(for: token, seconds: 45)
                    self.openTunnel(request, token: token)
                }
            }
        } catch { finish(issue: error.localizedDescription) }
    }

    func disconnect() {
        guard phase != .idle, phase != .stopping else { return }
        if phase == .signingIn {
            authProcess?.terminate()
            finish()
        } else {
            phase = .stopping
            sendStop()
        }
    }

    private func openTunnel(_ request: TunnelRequest, token: UUID) {
        do {
            let data = try JSONEncoder().encode(request)
            let session = NSXPCConnection(machServiceName: TunnelIPC.service, options: .privileged)
            guard let requirement = TunnelIPC.peerRequirement(identifier: TunnelIPC.service) else {
                throw ViaError.service
            }
            session.setCodeSigningRequirement(requirement)
            session.remoteObjectInterface = NSXPCInterface(with: TunnelService.self)
            session.exportedInterface = NSXPCInterface(with: TunnelEvents.self)
            session.exportedObject = Events { [weak self] event in
                guard let self, self.attempt == token else { return }
                switch event {
                case .connected:
                    guard self.phase != .stopping else { return }
                    self.deadline?.cancel()
                    if self.phase != .connected {
                        self.record(self.since == nil ? "Tunnel connected" : "Tunnel restored")
                    }
                    self.phase = .connected
                    if self.since == nil { self.since = Date() }
                case .reconnecting:
                    guard self.phase == .connected else { return }
                    self.phase = .reconnecting
                    self.record("Reconnecting to gateway")
                case .stopped: self.finish(issue: self.issue)
                case .failed: self.finish(issue: ViaError.tunnel.localizedDescription)
                }
            }
            let lost: @Sendable () -> Void = { [weak self] in
                Task { @MainActor in
                    guard let self, self.attempt == token else { return }
                    self.finish(issue: ViaError.service.localizedDescription)
                }
            }
            session.invalidationHandler = lost
            session.interruptionHandler = lost
            connection = session
            session.resume()
            guard let proxy = session.remoteObjectProxyWithErrorHandler({ _ in lost() }) as? TunnelService else {
                throw ViaError.service
            }
            proxy.start(data) { [weak self] error in
                if let error {
                    Task { @MainActor in
                        guard let self, self.attempt == token else { return }
                        self.finish(issue: self.phase == .stopping ? self.issue : error)
                    }
                }
            }
        } catch { finish(issue: error.localizedDescription) }
    }

    private func sendStop() {
        let token = attempt
        guard let proxy = connection?.remoteObjectProxyWithErrorHandler({ [weak self] _ in
            Task { @MainActor in
                guard let self, self.attempt == token else { return }
                self.finish(issue: ViaError.service.localizedDescription)
            }
        }) as? TunnelService else {
            finish(issue: ViaError.service.localizedDescription)
            return
        }
        proxy.stop()
    }

    private func setDeadline(for token: UUID, seconds: Int) {
        deadline?.cancel()
        deadline = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard attempt == token, phase != .idle, phase != .connected else { return }
            if phase == .signingIn {
                authProcess?.terminate()
                finish(issue: ViaError.timeout.localizedDescription)
            } else if phase != .stopping {
                issue = ViaError.timeout.localizedDescription
                disconnect()
            }
        }
    }

    private func finish(issue: String? = nil) {
        attempt = nil
        deadline?.cancel()
        deadline = nil
        authProcess = nil
        connection?.invalidate()
        connection = nil
        phase = .idle
        since = nil
        activeProfile = nil
        if let issue, issue != self.issue { report(issue) }
        else if let issue { record(issue, issue: true) }
        else { record("Disconnected") }
    }

    private func report(_ message: String) {
        issue = message
        record(message, issue: true)
    }

    private func record(_ message: String, issue: Bool = false) {
        activity.insert(Activity(title: message, issue: issue), at: 0)
        if activity.count > 80 { activity.removeLast() }
    }

    private func persist(_ updated: [Profile]) throws {
        defaults.set(try JSONEncoder().encode(updated), forKey: "profiles")
        profiles = updated
    }
}

private final class Events: NSObject, TunnelEvents {
    let handler: @MainActor (TunnelEvent) -> Void

    init(handler: @escaping @MainActor (TunnelEvent) -> Void) { self.handler = handler }

    func update(_ raw: String) {
        guard let event = TunnelEvent(rawValue: raw) else { return }
        Task { @MainActor in handler(event) }
    }
}
