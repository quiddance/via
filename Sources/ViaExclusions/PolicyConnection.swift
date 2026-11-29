import Foundation
import ViaCore

final class PolicyConnection: NSObject, ExclusionEvents, @unchecked Sendable {
    private let provider: String
    private let queue: DispatchQueue
    private let received: (ExclusionPolicy?) -> Void
    private let lost: () -> Void
    private var connection: NSXPCConnection?

    init(provider: String, queue: DispatchQueue, received: @escaping (ExclusionPolicy?) -> Void,
         lost: @escaping () -> Void) {
        self.provider = provider
        self.queue = queue
        self.received = received
        self.lost = lost
    }

    func start() {
        guard let requirement = TunnelIPC.peerRequirement(identifier: TunnelIPC.service) else { lost(); return }
        let connection = NSXPCConnection(machServiceName: TunnelIPC.exclusionService, options: .privileged)
        connection.setCodeSigningRequirement(requirement)
        connection.remoteObjectInterface = NSXPCInterface(with: ExclusionService.self)
        connection.exportedInterface = NSXPCInterface(with: ExclusionEvents.self)
        connection.exportedObject = self
        let failed: @Sendable () -> Void = { [weak self] in self?.queue.async { self?.failed() } }
        connection.invalidationHandler = failed
        connection.interruptionHandler = failed
        self.connection = connection
        connection.resume()
        (connection.remoteObjectProxyWithErrorHandler { _ in failed() } as? ExclusionService)?.observe(provider)
    }

    func updatePolicy(_ data: Data?) {
        queue.async {
            do {
                let decoded = try data.map { try JSONDecoder().decode(ExclusionPolicy.self, from: $0) }
                let policy = try decoded.map {
                    try ExclusionPolicy(sessionID: $0.sessionID, owner: $0.owner, applications: $0.applications,
                                        blockedApplications: $0.blockedApplications)
                }
                self.received(policy)
            } catch { self.failed() }
        }
    }

    func ready(_ sessionID: UUID) {
        (connection?.remoteObjectProxyWithErrorHandler { [weak self] _ in
            self?.queue.async { self?.failed() }
        } as? ExclusionService)?.ready(sessionID.uuidString)
    }

    func stop() {
        connection?.invalidationHandler = nil
        connection?.interruptionHandler = nil
        connection?.invalidate()
        connection = nil
    }

    private func failed() {
        guard connection != nil else { return }
        stop()
        lost()
    }
}
