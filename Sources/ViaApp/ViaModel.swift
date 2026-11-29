import AppKit
import ServiceManagement
import SwiftUI
import ViaCore
import ViaOpenConnect

@MainActor
final class ViaModel: ObservableObject {
    enum Phase: String {
        case checking = "Checking VPN status"
        case unavailable = "VPN status unavailable"
        case idle = "Disconnected"
        case preparing = "Preparing app rules"
        case signingIn = "Signing in"
        case connecting = "Connecting"
        case connected = "Connected"
        case reconnecting = "Reconnecting"
        case stopping = "Disconnecting"

        var transitioning: Bool { self != .idle && self != .connected && self != .unavailable }
        var canDisconnect: Bool { self == .preparing || self == .signingIn || self == .connecting || self == .connected || self == .reconnecting }
    }

    enum Setup: Equatable {
        case needsSigning, disabled, approval, ready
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
    @Published private(set) var setup: Setup = .needsSigning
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
    private var authentication: OpenConnectSession?
    private var connection: NSXPCConnection?
    private var observation: UUID?
    private var attempt: UUID?
    private var deadline: Task<Void, Never>?
    private var activeProfile: Profile?
    private let appExclusions = AppExclusions()
    private var preparation: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: "profiles").flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? []
        profiles = saved
        let last = defaults.string(forKey: "selectedProfile").flatMap(UUID.init(uuidString:))
        selectedID = saved.first { $0.id == last }?.id ?? saved.first?.id
        refreshSetup()
    }

    func refreshSetup() {
        if let requirement = TunnelIPC.peerRequirement(identifier: TunnelIPC.service) {
            switch service.status {
            case .enabled:
                setup = .ready
                if connection == nil { observeService(requirement: requirement) }
                return
            case .requiresApproval: setup = .approval
            default: setup = .disabled
            }
        } else {
            setup = .needsSigning
        }
        if connection != nil || phase == .unavailable {
            closeObservation()
            authentication?.cancel()
            resetTunnelState()
        }
    }

    func enableService() {
        do {
            try service.register()
            issue = nil
            refreshSetup()
            if setup == .approval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            refreshSetup()
            if setup == .approval { SMAppService.openSystemSettingsLoginItems() }
            else { report(error.localizedDescription) }
        }
    }

    func openApproval() { SMAppService.openSystemSettingsLoginItems() }

    func restartService() {
        guard canEdit else { return }
        closeObservation()
        phase = .checking
        Task {
            do {
                try await service.unregister()
                // launchd can finish removing the old job after unregister returns.
                for retry in 0..<4 {
                    do { try service.register(); break }
                    catch {
                        if retry == 3 { throw error }
                        try await Task.sleep(for: .milliseconds(250 * (retry + 1)))
                    }
                }
                issue = nil
                resetTunnelState()
                refreshSetup()
                if setup == .approval { SMAppService.openSystemSettingsLoginItems() }
            } catch {
                resetTunnelState()
                refreshSetup()
                report(error.localizedDescription)
            }
        }
    }

    func save(_ profile: Profile, password: String?) throws {
        guard canEdit else { throw ViaError.busy }
        var cleaned = profile
        cleaned.name = cleaned.name.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned.username = cleaned.username.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned.group = cleaned.group.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned.server = try Profile.serverURL(profile.server).absoluteString
        _ = try ExclusionPolicy(sessionID: UUID(), owner: getuid(), applications: cleaned.excludedApplications, blockedApplications: cleaned.blockedApplications)
        if cleaned.name.isEmpty { cleaned.name = cleaned.host }
        var updated = profiles
        let previous: Profile?
        if let index = updated.firstIndex(where: { $0.id == cleaned.id }) {
            previous = updated[index]
            updated[index] = cleaned
        } else {
            previous = nil
            updated.append(cleaned)
        }
        try persist(updated) {
            if cleaned.login == .password, let password {
                try credentials.save(password, for: cleaned)
            } else if let previous, previous.passwordScope != cleaned.passwordScope {
                try credentials.remove(for: cleaned.id)
            }
        }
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
        guard phase == .idle else { return }
        issue = nil
        if profile.login == .browser {
            begin(profile, password: nil, remember: false)
        } else if prompt {
            signingIn = profile
        } else {
            do {
                if let password = try credentials.password(for: profile) {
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
        issue = nil
        if !profile.hasAppRules {
            authenticate(profile, password: password, remember: remember, token: token)
        } else {
            phase = .preparing
            preparation = Task {
                do {
                    try await appExclusions.prepare(blocking: !profile.blockedApplications.isEmpty)
                    guard attempt == token else { return }
                    preparation = nil
                    authenticate(profile, password: password, remember: remember, token: token)
                } catch {
                    guard attempt == token else { return }
                    finish(issue: error.localizedDescription)
                }
            }
        }
    }

    private func authenticate(_ profile: Profile, password: String?, remember: Bool, token: UUID) {
        phase = .signingIn
        record("Signing in to \(profile.name)")
        deadline = Task {
            do { try await Task.sleep(for: .seconds(profile.login == .browser ? 300 : 45)) } catch { return }
            guard attempt == token, phase == .signingIn else { return }
            authentication?.cancel()
            finish(issue: ViaError.timeout.localizedDescription)
        }
        authentication = Authentication.run(profile: profile, password: password) { [weak self] result in
            guard let self, self.attempt == token else { return }
            self.authentication = nil
            switch result {
            case .failure(let error): self.finish(issue: error.localizedDescription)
            case .success(let request):
                if remember, let password {
                    do { try self.credentials.save(password, for: profile) }
                    catch { self.report(error.localizedDescription) }
                }
                self.deadline?.cancel()
                self.phase = .connecting
                self.record("Gateway sign-in complete")
                self.openTunnel(TunnelStart(sessionID: token, profile: profile, request: request))
            }
        }
    }

    func disconnect() {
        guard phase.canDisconnect else { return }
        if phase == .preparing || phase == .signingIn {
            authentication?.cancel()
            finish()
        } else if let attempt, let proxy = serviceProxy() {
            phase = .stopping
            proxy.stop(attempt.uuidString)
        }
    }

    private func observeService(requirement: String) {
        let id = UUID()
        let session = NSXPCConnection(machServiceName: TunnelIPC.service, options: .privileged)
        session.setCodeSigningRequirement(requirement)
        session.remoteObjectInterface = NSXPCInterface(with: TunnelService.self)
        session.exportedInterface = NSXPCInterface(with: TunnelEvents.self)
        session.exportedObject = Events { [weak self] status in
            guard let self, self.observation == id else { return }
            self.receive(status)
        }
        let lost: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async { self?.observationLost(id) }
        }
        session.invalidationHandler = lost
        session.interruptionHandler = lost
        observation = id
        connection = session
        phase = .checking
        deadline = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard phase == .checking else { return }
            observationLost(id)
        }
        session.resume()
        serviceProxy()?.observe()
    }

    private func serviceProxy() -> TunnelService? {
        guard let id = observation, let connection else { return nil }
        return connection.remoteObjectProxyWithErrorHandler { [weak self] _ in
            DispatchQueue.main.async { self?.observationLost(id) }
        } as? TunnelService
    }

    private func receive(_ status: TunnelStatus) {
        switch status {
        case .idle:
            guard phase == .checking else { return }
            if issue == ViaError.service.localizedDescription { issue = nil }
            resetTunnelState()
        case .active(let snapshot):
            if attempt == snapshot.id, phase == .stopping, snapshot.phase != .stopping { return }
            let restored = phase == .checking
            let previous = phase
            if attempt != snapshot.id {
                authentication?.cancel()
                authentication = nil
            }
            deadline?.cancel()
            if issue == ViaError.service.localizedDescription { issue = nil }
            attempt = snapshot.id
            activeProfile = snapshot.profile
            if selectedID != snapshot.profile.id, profiles.contains(where: { $0.id == snapshot.profile.id }) {
                selectedID = snapshot.profile.id
            }
            since = snapshot.connectedAt
            switch snapshot.phase {
            case .connecting: phase = .connecting
            case .connected:
                phase = .connected
                if previous != .connected {
                    if restored { record("Active VPN connection found") }
                    else { record(previous == .reconnecting ? "Tunnel restored" : "Tunnel connected") }
                }
            case .reconnecting:
                phase = .reconnecting
                if previous != .reconnecting { record("Reconnecting to gateway") }
            case .stopping: phase = .stopping
            }
        case .ended(let id, let reason):
            guard attempt == id else { return }
            switch reason {
            case .stopped: finish(issue: issue)
            case .failed: finish(issue: ViaError.tunnel.localizedDescription)
            case .certificateRejected: finish(issue: ViaError.certificate.localizedDescription)
            case .timedOut: finish(issue: ViaError.timeout.localizedDescription)
            case .exclusionsUnavailable: finish(issue: ViaError.exclusionsUnavailable.localizedDescription)
            }
        }
    }

    private func openTunnel(_ request: TunnelStart) {
        do {
            guard let proxy = serviceProxy() else { throw ViaError.service }
            let data = try JSONEncoder().encode(request)
            proxy.start(data) { [weak self] error in
                guard let error else { return }
                DispatchQueue.main.async {
                    guard let self, self.attempt == request.sessionID else { return }
                    self.finish(issue: self.phase == .stopping ? self.issue : error)
                }
            }
        } catch { finish(issue: error.localizedDescription) }
    }

    private func observationLost(_ id: UUID) {
        guard observation == id else { return }
        closeObservation()
        authentication?.cancel()
        resetTunnelState()
        phase = .unavailable
        report(ViaError.service.localizedDescription)
    }

    private func closeObservation() {
        observation = nil
        connection?.invalidate()
        connection = nil
    }

    private func resetTunnelState() {
        attempt = nil
        preparation?.cancel()
        preparation = nil
        deadline?.cancel()
        deadline = nil
        authentication = nil
        phase = .idle
        since = nil
        activeProfile = nil
    }

    private func finish(issue: String? = nil) {
        resetTunnelState()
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

    private func persist(_ updated: [Profile], updateCredentials: () throws -> Void = {}) throws {
        let encoded = try JSONEncoder().encode(updated)
        try updateCredentials()
        defaults.set(encoded, forKey: "profiles")
        profiles = updated
    }
}

private final class Events: NSObject, TunnelEvents {
    let handler: @MainActor (TunnelStatus) -> Void

    init(handler: @escaping @MainActor (TunnelStatus) -> Void) { self.handler = handler }

    func updateStatus(_ data: Data) {
        guard let status = try? JSONDecoder().decode(TunnelStatus.self, from: data) else { return }
        DispatchQueue.main.async { self.handler(status) }
    }
}
