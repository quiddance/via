import Foundation

public enum GatewayCredentials {
    public static func validatePassword(_ password: String) throws {
        guard !password.isEmpty, password.utf8.count < 4096,
              !password.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw ViaError.invalidCredential }
    }
}

public struct TunnelRequest: Codable, Equatable, Sendable {
    public let server: String
    public let fingerprint: String
    public let address: String?
    public let cookie: String
    public let vpnProtocol: VPNProtocol
    public let disableUDP: Bool

    public init(server: String, fingerprint: String, address: String?, cookie: String, profile: Profile) throws {
        self.server = server
        self.fingerprint = fingerprint
        self.address = address
        self.cookie = cookie
        self.vpnProtocol = profile.vpnProtocol
        self.disableUDP = profile.disableUDP
        _ = try validatedServer()
    }

    public func validatedServer() throws -> URL {
        guard !cookie.isEmpty, cookie.utf8.count <= 65_536,
              !cookie.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              fingerprint.range(of: #"^pin-sha256:[A-Za-z0-9+/]{43}=$"#, options: .regularExpression) != nil,
              address.map(Self.isIPAddress) ?? true
        else { throw ViaError.incompleteAuthentication }
        return try Profile.serverURL(server)
    }

    private static func isIPAddress(_ value: String) -> Bool {
        guard !value.utf8.contains(0) else { return false }
        var ip4 = in_addr()
        var ip6 = in6_addr()
        return inet_pton(AF_INET, value, &ip4) == 1 || inet_pton(AF_INET6, value, &ip6) == 1
    }
}
