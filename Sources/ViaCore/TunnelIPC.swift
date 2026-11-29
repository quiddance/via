import Foundation
import Security

public enum TunnelIPC {
    public static let app = "com.quiddance.via"
    public static let service = app + ".tunnel"
    public static let exclusions = app + ".exclusions"
    public static let exclusionService = service + ".exclusions"

    public static func peerRequirement(identifier: String) -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: #"^[A-Z0-9]{10}$"#, options: .regularExpression) != nil
        else { return nil }
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }
}

@objc public protocol TunnelService {
    func observe()
    func start(_ request: Data, reply: @escaping (String?) -> Void)
    func stop(_ sessionID: String)
}

@objc public protocol TunnelEvents {
    func updateStatus(_ status: Data)
}

public enum TunnelEvent: Sendable {
    case connected, reconnecting
}

public struct TunnelStart: Codable, Sendable {
    public let sessionID: UUID
    public let profile: Profile
    public let request: TunnelRequest

    public init(sessionID: UUID, profile: Profile, request: TunnelRequest) {
        self.sessionID = sessionID
        self.profile = profile
        self.request = request
    }
}

public enum TunnelStatus: Codable, Equatable, Sendable {
    public enum End: String, Codable, Sendable {
        case stopped, failed, certificateRejected, timedOut, exclusionsUnavailable
    }

    case idle
    case active(TunnelSnapshot)
    case ended(UUID, End)
}

public struct TunnelSnapshot: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case connecting, connected, reconnecting, stopping
    }

    public let id: UUID
    public let profile: Profile
    public private(set) var phase: Phase = .connecting
    public private(set) var connectedAt: Date?

    public init(id: UUID, profile: Profile) {
        self.id = id
        self.profile = profile
    }

    @discardableResult
    public mutating func receive(_ event: TunnelEvent, at date: Date = Date()) -> Bool {
        switch (phase, event) {
        case (.connecting, .connected), (.reconnecting, .connected):
            phase = .connected
            if connectedAt == nil { connectedAt = date }
        case (.connected, .reconnecting):
            phase = .reconnecting
        default:
            return false
        }
        return true
    }

    @discardableResult
    public mutating func startStopping() -> Bool {
        guard phase != .stopping else { return false }
        phase = .stopping
        return true
    }
}
