import Foundation
import Security

public enum TunnelIPC {
    public static let app = "com.quiddance.via"
    public static let service = app + ".tunnel"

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
    func start(_ request: Data, reply: @escaping (String?) -> Void)
    func stop()
}

@objc public protocol TunnelEvents {
    func update(_ event: String)
}

public enum TunnelEvent: String, Sendable {
    case connected, reconnecting, stopped, failed
}
