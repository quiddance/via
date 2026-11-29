import Darwin
import Foundation
import SystemConfiguration
import ViaCore
import ViaOpenConnect

private func consoleUID() -> uid_t? {
    var uid: uid_t = 0
    guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil, uid >= 501 else { return nil }
    return uid
}

// TunnelHost.queue owns snapshot and requestedEnd. The engine handles its own cancellation lock.
private final class ActiveTunnel: @unchecked Sendable {
    let owner: uid_t
    let request: TunnelRequest
    let policy: ExclusionPolicy
    let engine = OpenConnectSession()
    var engineStarted = false
    var readyProviders = Set<String>()
    var snapshot: TunnelSnapshot
    var requestedEnd: TunnelStatus.End?

    init(owner: uid_t, start: TunnelStart) throws {
        self.owner = owner
        request = start.request
        policy = try ExclusionPolicy(sessionID: start.sessionID, owner: owner,
                                     applications: start.profile.excludedApplications,
                                     blockedApplications: start.profile.blockedApplications)
        snapshot = TunnelSnapshot(id: start.sessionID, profile: start.profile)
    }
}

// The listener forwards client work to queue, which serializes tunnel ownership and observers.
private final class TunnelHost: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.quiddance.via.tunnel.session")
    private var active: ActiveTunnel?
    private var observers: [ObjectIdentifier: Client] = [:]
    private var shuttingDown = false
    private var exclusionClients: [String: ExclusionClient] = [:]

    func observeExclusions(_ client: ExclusionClient) {
        guard let provider = client.provider else { return }
        if exclusionClients[provider] !== client { exclusionClients[provider]?.connection.invalidate() }
        exclusionClients[provider] = client
        client.send(active?.policy)
    }

    func exclusionsReady(_ sessionID: UUID, client: ExclusionClient) {
        guard let provider = client.provider, exclusionClients[provider] === client,
              let active, active.snapshot.id == sessionID,
              active.snapshot.phase == .connecting, !active.engineStarted else { return }
        active.readyProviders.insert(provider)
        if active.policy.requiredProviders.isSubset(of: active.readyProviders) { launch(active) }
    }

    func exclusionsLost(_ client: ExclusionClient) {
        guard let provider = client.provider, exclusionClients[provider] === client else { return }
        exclusionClients.removeValue(forKey: provider)
        if let active, active.policy.requiredProviders.contains(provider) { stop(active, reason: .exclusionsUnavailable) }
    }

    private func sendPolicy(_ policy: ExclusionPolicy?) {
        for client in exclusionClients.values { client.send(policy) }
    }

    func shutdown() {
        queue.async {
            self.shuttingDown = true
            guard let active = self.active else { exit(0) }
            self.stop(active, reason: .stopped)
        }
    }

    func consoleUserChanged() {
        let current = consoleUID()
        for client in observers.values where client.uid != current {
            client.connection?.invalidate()
        }
        guard let active, active.owner != current else { return }
        stop(active, reason: .stopped)
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == consoleUID() else { return false }
        let client = Client(host: self, connection: connection)
        connection.exportedInterface = NSXPCInterface(with: TunnelService.self)
        connection.exportedObject = client
        connection.remoteObjectInterface = NSXPCInterface(with: TunnelEvents.self)
        connection.invalidationHandler = { [weak client] in client?.detach() }
        connection.interruptionHandler = { [weak client] in client?.detach() }
        connection.resume()
        return true
    }

    func observe(_ client: Client) {
        observers[ObjectIdentifier(client)] = client
        if let active, active.owner == client.uid {
            client.send(.active(active.snapshot))
        } else {
            client.send(.idle)
        }
    }

    func detach(_ client: Client) {
        observers.removeValue(forKey: ObjectIdentifier(client))
    }

    func start(_ request: TunnelStart, owner: uid_t) throws {
        guard !shuttingDown else { throw ViaError.service }
        guard active == nil else { throw ViaError.busy }
        _ = try request.request.validatedServer()

        let tunnel = try ActiveTunnel(owner: owner, start: request)
        active = tunnel
        publish(.active(tunnel.snapshot), owner: owner)
        sendPolicy(tunnel.policy)

        queue.asyncAfter(deadline: .now() + 45) { [weak self, weak tunnel] in
            guard let self, let tunnel, self.active === tunnel, tunnel.snapshot.phase == .connecting else { return }
            self.stop(tunnel, reason: .timedOut)
        }

        if tunnel.policy.requiredProviders.isEmpty { launch(tunnel) }
    }

    private func launch(_ tunnel: ActiveTunnel) {
        guard !tunnel.engineStarted else { return }
        tunnel.engineStarted = true
        let owner = tunnel.owner
        DispatchQueue.global(qos: .userInitiated).async {
            let result: TunnelStatus.End
            do {
                let event: @Sendable (TunnelEvent) -> Void = { [weak self, weak tunnel] event in
                    guard let self, let tunnel else { return }
                    self.queue.async {
                        guard self.active === tunnel, tunnel.snapshot.receive(event) else { return }
                        self.publish(.active(tunnel.snapshot), owner: owner)
                    }
                }
                try NetworkScript.withEmbeddedScript(event: event) { script in
                    try tunnel.engine.tunnel(tunnel.request, routeScript: script, event: event)
                }
                result = .failed
            } catch {
                result = (error as? ViaError) == .certificate ? .certificateRejected : .failed
            }
            self.queue.async {
                guard self.active === tunnel else { return }
                self.active = nil
                self.sendPolicy(nil)
                if self.shuttingDown { exit(0) }
                self.publish(.ended(tunnel.snapshot.id, tunnel.requestedEnd ?? result), owner: owner)
            }
        }
    }

    func stop(_ sessionID: UUID, owner: uid_t) {
        guard let active, active.owner == owner, active.snapshot.id == sessionID else { return }
        stop(active, reason: .stopped)
    }

    private func stop(_ tunnel: ActiveTunnel, reason: TunnelStatus.End) {
        guard tunnel.snapshot.startStopping() else { return }
        tunnel.requestedEnd = reason
        publish(.active(tunnel.snapshot), owner: tunnel.owner)
        if !tunnel.engineStarted {
            active = nil
            sendPolicy(nil)
            if shuttingDown { exit(0) }
            publish(.ended(tunnel.snapshot.id, reason), owner: tunnel.owner)
            return
        }
        tunnel.engine.cancel()
    }

    private func publish(_ status: TunnelStatus, owner: uid_t) {
        guard owner == consoleUID() else { return }
        for client in observers.values where client.uid == owner {
            client.send(status)
        }
    }
}

private final class ExclusionListener: NSObject, NSXPCListenerDelegate {
    let host: TunnelHost
    init(host: TunnelHost) { self.host = host }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let client = ExclusionClient(host: host, connection: connection)
        connection.exportedInterface = NSXPCInterface(with: ExclusionService.self)
        connection.exportedObject = client
        connection.remoteObjectInterface = NSXPCInterface(with: ExclusionEvents.self)
        connection.invalidationHandler = { [weak client] in client?.detach() }
        connection.interruptionHandler = { [weak client] in client?.detach() }
        connection.resume()
        return true
    }
}

private final class ExclusionClient: NSObject, ExclusionService, @unchecked Sendable {
    unowned let host: TunnelHost
    let connection: NSXPCConnection
    private var detached = false
    private(set) var provider: String?

    init(host: TunnelHost, connection: NSXPCConnection) {
        self.host = host
        self.connection = connection
    }

    func observe(_ provider: String) {
        host.queue.async {
            guard !self.detached, ["proxy", "filter"].contains(provider),
                  self.provider == nil || self.provider == provider else { return }
            self.provider = provider
            self.host.observeExclusions(self)
        }
    }

    func ready(_ sessionID: String) {
        host.queue.async {
            guard !self.detached, let id = UUID(uuidString: sessionID) else { return }
            self.host.exclusionsReady(id, client: self)
        }
    }

    func detach() {
        host.queue.async {
            self.detached = true
            self.host.exclusionsLost(self)
            self.connection.invalidate()
        }
    }

    func send(_ policy: ExclusionPolicy?) {
        let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] _ in self?.detach() } as? ExclusionEvents
        do { proxy?.updatePolicy(try policy.map { try JSONEncoder().encode($0) }) }
        catch { detach() }
    }
}

private final class Client: NSObject, TunnelService {
    unowned let host: TunnelHost
    weak var connection: NSXPCConnection?
    let uid: uid_t
    private var detached = false

    init(host: TunnelHost, connection: NSXPCConnection) {
        self.host = host
        self.connection = connection
        uid = connection.effectiveUserIdentifier
    }

    private var authorized: Bool { !detached && uid == consoleUID() }

    func observe() {
        host.queue.async {
            guard self.authorized else { return }
            self.host.observe(self)
        }
    }

    func start(_ data: Data, reply: @escaping (String?) -> Void) {
        host.queue.async {
            do {
                guard self.authorized else { throw ViaError.service }
                guard data.count <= 524_288 else { throw ViaError.incompleteAuthentication }
                let start = try JSONDecoder().decode(TunnelStart.self, from: data)
                try self.host.start(start, owner: self.uid)
                reply(nil)
            } catch let error as ViaError {
                reply(error.localizedDescription)
            } catch {
                reply(ViaError.tunnel.localizedDescription)
            }
        }
    }

    func stop(_ sessionID: String) {
        host.queue.async {
            guard self.authorized, let id = UUID(uuidString: sessionID) else { return }
            self.host.stop(id, owner: self.uid)
        }
    }

    func detach() {
        host.queue.async {
            self.detached = true
            self.host.detach(self)
        }
    }

    func send(_ status: TunnelStatus) {
        guard let data = try? JSONEncoder().encode(status) else { return }
        (connection?.remoteObjectProxy as? TunnelEvents)?.updateStatus(data)
    }
}

signal(SIGPIPE, SIG_IGN)
setenv("PATH", "/usr/bin:/bin:/usr/sbin:/sbin", 1)
setenv("HOME", "/var/root", 1)
setenv("LC_ALL", "C", 1)
chdir("/")
private let host = TunnelHost()
private let consoleKey = SCDynamicStoreKeyCreateConsoleUser(nil)
guard let consoleStore = SCDynamicStoreCreate(nil, TunnelIPC.service as CFString, { _, _, _ in
    host.consoleUserChanged()
}, nil),
    SCDynamicStoreSetNotificationKeys(consoleStore, [consoleKey] as CFArray, nil),
    SCDynamicStoreSetDispatchQueue(consoleStore, host.queue)
else { exit(EX_OSERR) }

let listener = NSXPCListener(machServiceName: TunnelIPC.service)
listener.delegate = host
guard let requirement = TunnelIPC.peerRequirement(identifier: TunnelIPC.app) else { exit(EX_CONFIG) }
listener.setConnectionCodeSigningRequirement(requirement)
listener.resume()
private let exclusionDelegate = ExclusionListener(host: host)
private let exclusionListener = NSXPCListener(machServiceName: TunnelIPC.exclusionService)
exclusionListener.delegate = exclusionDelegate
guard let exclusionRequirement = TunnelIPC.peerRequirement(identifier: TunnelIPC.exclusions) else { exit(EX_CONFIG) }
exclusionListener.setConnectionCodeSigningRequirement(exclusionRequirement)
exclusionListener.resume()
signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termination.setEventHandler { host.shutdown() }
termination.resume()
RunLoop.main.run()
