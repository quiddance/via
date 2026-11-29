import Foundation
import Network
import NetworkExtension
import Security
import ViaCore

final class ProxyProvider: NETransparentProxyProvider, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.quiddance.via.exclusions.flows")
    private var service: PolicyConnection?
    private var policy: ExclusionPolicy?
    private var matcher: ApplicationMatcher?
    private var blockedMatcher: ApplicationMatcher?
    private var startCompletion: ((Error?) -> Void)?
    private var monitors: [NWPathMonitor] = []
    private let interfaceTypes: [NWInterface.InterfaceType] = [.wiredEthernet, .wifi, .cellular]
    private var interface: NWInterface?
    private var relays: [UUID: FlowRelay] = [:]

    override func startProxy(options: [String: Any]?, completionHandler: @escaping (Error?) -> Void) {
        let settings = NETransparentProxyNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.includedNetworkRules = [NENetworkRule(remoteNetwork: nil, remotePrefix: 0,
            localNetwork: nil, localPrefix: 0, protocol: .any, direction: .outbound)]
        settings.excludedNetworkRules = [
            NENetworkRule(destinationNetwork: NWHostEndpoint(hostname: "127.0.0.1", port: "0"), prefix: 8, protocol: .any),
            NENetworkRule(destinationNetwork: NWHostEndpoint(hostname: "::1", port: "0"), prefix: 128, protocol: .any)
        ]
        setTunnelNetworkSettings(settings) { error in
            self.queue.async {
                if let error { completionHandler(error); return }
                self.startCompletion = completionHandler
                self.watchInterfaces()
                self.observeService()
                self.queue.asyncAfter(deadline: .now() + 10) { [weak self] in
                    guard let self, self.startCompletion != nil else { return }
                    self.serviceLost()
                }
            }
        }
    }

    override func stopProxy(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        queue.async {
            self.startCompletion?(ViaError.exclusionsUnavailable)
            self.startCompletion = nil
            self.policy = nil
            self.closeRelays()
            self.monitors.forEach { $0.cancel() }
            self.monitors = []
            self.service?.stop()
            self.service = nil
            completionHandler()
        }
    }

    private func observeService() {
        service = PolicyConnection(provider: "proxy", queue: queue, received: { [weak self] next in
            guard let self else { return }
            if self.policy != next { self.closeRelays() }
            self.policy = next
            self.matcher = next.map { ApplicationMatcher(owner: $0.owner, applications: $0.applications) }
            self.blockedMatcher = next.map { ApplicationMatcher(owner: $0.owner, applications: $0.blockedApplications) }
            self.startCompletion?(nil)
            self.startCompletion = nil
            if let next { self.service?.ready(next.sessionID) }
        }, lost: { [weak self] in self?.serviceLost() })
        service?.start()
    }

    private func serviceLost() {
        closeRelays()
        if let completion = startCompletion {
            startCompletion = nil
            completion(ViaError.exclusionsUnavailable)
        }
        // Keep the last policy until stopped; never send excluded apps through an uncertain tunnel.
        cancelProxyWithError(ViaError.exclusionsUnavailable)
    }

    private func watchInterfaces() {
        monitors = interfaceTypes.map { type in
            let monitor = NWPathMonitor(requiredInterfaceType: type)
            monitor.pathUpdateHandler = { [weak self] _ in
                guard let self else { return }
                let next = zip(self.monitors, self.interfaceTypes).compactMap { monitor, type -> NWInterface? in
                    guard monitor.currentPath.status == .satisfied else { return nil }
                    return monitor.currentPath.availableInterfaces.first { $0.type == type }
                }.first
                if self.interface?.index != next?.index { self.closeRelays() }
                self.interface = next
            }
            monitor.start(queue: queue)
            return monitor
        }
    }

    override func handleNewFlow(_ flow: NEAppProxyFlow) -> Bool {
        if let tcp = flow as? NEAppProxyTCPFlow,
           (tcp.remoteEndpoint as? NWHostEndpoint)?.port == "53" { return false }
        return queue.sync { accept(flow) }
    }

    override func handleNewUDPFlow(_ flow: NEAppProxyUDPFlow,
                                   initialRemoteEndpoint remoteEndpoint: ProxyEndpoint) -> Bool {
        // System DNS can carry the requesting app's identity; its resolver may only be reachable through the VPN.
        guard (remoteEndpoint as? NWHostEndpoint)?.port != "53" else { return false }
        return queue.sync { accept(flow) }
    }

    private func accept(_ flow: NEAppProxyFlow) -> Bool {
        guard matcher?.matches(flow.metaData.sourceAppAuditToken) == true,
              blockedMatcher?.matches(flow.metaData.sourceAppAuditToken) != true else { return false }
        guard let interface, relays.count < 4096 else {
            flow.closeReadWithError(POSIXError(.ENETUNREACH))
            flow.closeWriteWithError(POSIXError(.ENETUNREACH))
            return true
        }
        let id = UUID()
        let finished: () -> Void = { [weak self] in self?.relays.removeValue(forKey: id) }
        let relay: FlowRelay
        if let tcp = flow as? NEAppProxyTCPFlow {
            relay = TCPRelay(flow: tcp, interface: interface, queue: queue, finished: finished)
        } else if let udp = flow as? NEAppProxyUDPFlow {
            relay = UDPRelay(flow: udp, interface: interface, queue: queue, finished: finished)
        } else {
            flow.closeReadWithError(POSIXError(.EPROTONOSUPPORT))
            flow.closeWriteWithError(POSIXError(.EPROTONOSUPPORT))
            return true
        }
        relays[id] = relay
        relay.start()
        return true
    }

    private func closeRelays() {
        let current = Array(relays.values)
        current.forEach { $0.stop(POSIXError(.ECANCELED)) }
    }
}
