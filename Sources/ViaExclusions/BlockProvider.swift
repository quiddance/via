import Foundation
import NetworkExtension
import ViaCore

final class BlockProvider: NEFilterDataProvider, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.quiddance.via.blocked-apps")
    private var service: PolicyConnection?
    private var matcher: ApplicationMatcher?
    private var flows: [UUID: NEFilterSocketFlow] = [:]
    private var startCompletion: ((Error?) -> Void)?

    override func startFilter(completionHandler: @escaping (Error?) -> Void) {
        queue.async {
            self.startCompletion = completionHandler
            self.service = PolicyConnection(provider: "filter", queue: self.queue, received: { [weak self] policy in
                self?.apply(policy)
            }, lost: { [weak self] in
                guard let self else { return }
                self.startCompletion?(ViaError.exclusionsUnavailable)
                self.startCompletion = nil
                // Retain the last block list until the helper restores or clears its session.
                self.queue.asyncAfter(deadline: .now() + 1) { self.service?.start() }
            })
            self.service?.start()
            self.queue.asyncAfter(deadline: .now() + 10) {
                self.startCompletion?(ViaError.exclusionsUnavailable)
                self.startCompletion = nil
            }
        }
    }

    private func apply(_ policy: ExclusionPolicy?) {
        matcher = policy.map { ApplicationMatcher(owner: $0.owner, applications: $0.blockedApplications) }
        for flow in flows.values where matcher?.matches(flow.sourceAppAuditToken) == true {
            update(flow, using: .drop(), for: .any)
        }
        apply(NEFilterSettings(rules: [], defaultAction: .filterData)) { error in
            self.queue.async {
                self.startCompletion?(error)
                self.startCompletion = nil
                guard error == nil else { self.service?.stop(); return }
                if let policy { self.service?.ready(policy.sessionID) }
            }
        }
    }

    override func handleNewFlow(_ flow: NEFilterFlow) -> NEFilterNewFlowVerdict {
        queue.sync {
            if matcher?.matches(flow.sourceAppAuditToken) == true { return .drop() }
            if let socket = flow as? NEFilterSocketFlow { flows[flow.identifier] = socket }
            let verdict = NEFilterNewFlowVerdict.allow()
            verdict.shouldReport = true
            return verdict
        }
    }

    override func handle(_ report: NEFilterReport) {
        guard report.event == .flowClosed, let flow = report.flow else { return }
        queue.async { self.flows.removeValue(forKey: flow.identifier) }
    }

    override func stopFilter(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        queue.async {
            self.service?.stop()
            self.service = nil
            self.startCompletion?(ViaError.exclusionsUnavailable)
            self.startCompletion = nil
            self.matcher = nil
            self.flows.removeAll()
            completionHandler()
        }
    }
}
