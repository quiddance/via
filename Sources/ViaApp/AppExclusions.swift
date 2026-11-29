import Foundation
import NetworkExtension
import SystemExtensions
import ViaCore

@MainActor
final class AppExclusions: NSObject, @preconcurrency OSSystemExtensionRequestDelegate {
    private var activation: CheckedContinuation<Void, Error>?
    private var request: OSSystemExtensionRequest?
    private var activated = false
    private var manager: NETransparentProxyManager?

    func prepare(blocking: Bool) async throws {
        let filter = NEFilterManager.shared()
        try await filter.loadFromPreferences()
        let enableFilter = blocking || filter.isEnabled
        let saved = try await NETransparentProxyManager.loadAllFromPreferences()
        let manager = saved.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == TunnelIPC.exclusions
        } ?? NETransparentProxyManager()
        self.manager = manager
        if !activated {
            guard request == nil else { throw SetupError.approval }
            // Release the previous provider process before activating an updated extension.
            if manager.connection.status != .disconnected && manager.connection.status != .invalid {
                manager.connection.stopVPNTunnel()
                for _ in 0..<150 {
                    if manager.connection.status == .disconnected || manager.connection.status == .invalid { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard manager.connection.status == .disconnected || manager.connection.status == .invalid else {
                    throw ViaError.exclusionsUnavailable
                }
            }
            if filter.isEnabled {
                filter.isEnabled = false
                try await filter.saveToPreferences()
            }
            try await withCheckedThrowingContinuation { continuation in
                activation = continuation
                let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: TunnelIPC.exclusions, queue: .main)
                self.request = request
                request.delegate = self
                OSSystemExtensionManager.shared.submitRequest(request)
            }
        }
        try Task.checkCancellation()
        if enableFilter && !filter.isEnabled {
            let configuration = NEFilterProviderConfiguration()
            configuration.filterSockets = true
            configuration.filterPackets = false
            configuration.filterDataProviderBundleIdentifier = TunnelIPC.exclusions
            filter.providerConfiguration = configuration
            filter.localizedDescription = "Via Blocked Apps"
            filter.isEnabled = true
            try await filter.saveToPreferences()
        }
        if manager.protocolConfiguration == nil || !manager.isEnabled {
            let configuration = NETunnelProviderProtocol()
            configuration.providerBundleIdentifier = TunnelIPC.exclusions
            configuration.serverAddress = "Via app exclusions"
            configuration.disconnectOnSleep = false
            manager.protocolConfiguration = configuration
            manager.localizedDescription = "Via App Exclusions"
            manager.isEnabled = true
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }
        try Task.checkCancellation()
        if manager.connection.status == .connected { return }
        try manager.connection.startVPNTunnel()
        for _ in 0..<150 {
            try await Task.sleep(for: .milliseconds(100))
            switch manager.connection.status {
            case .connected: return
            case .invalid, .disconnected: throw ViaError.exclusionsUnavailable
            default: break
            }
        }
        throw ViaError.exclusionsUnavailable
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        activation?.resume(throwing: SetupError.approval)
        activation = nil
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        activated = result == .completed
        if activated { activation?.resume() }
        else { activation?.resume(throwing: SetupError.restart) }
        activation = nil
        self.request = nil
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        activation?.resume(throwing: error)
        activation = nil
        self.request = nil
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }

    private enum SetupError: LocalizedError {
        case approval, restart
        var errorDescription: String? {
            switch self {
            case .approval: "Allow Via’s network extension in System Settings → General → Login Items & Extensions, then connect again."
            case .restart: "Restart your Mac to finish updating Via’s network extension, then connect again."
            }
        }
    }
}
