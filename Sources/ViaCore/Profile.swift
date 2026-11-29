import Foundation

public enum VPNProtocol: String, Codable, CaseIterable, Identifiable, Sendable {
    case ssl = "anyconnect"
    case globalProtect = "gp"
    case networkConnect = "nc"
    case pulse, f5, fortinet, array

    public var id: Self { self }
    public var title: String {
        switch self {
        case .ssl: "SSL VPN (OpenConnect)"
        case .globalProtect: "GlobalProtect"
        case .networkConnect: "Juniper Network Connect"
        case .pulse: "Pulse Connect Secure"
        case .f5: "F5 BIG-IP"
        case .fortinet: "Fortinet"
        case .array: "Array Networks"
        }
    }
}

public enum LoginMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    case password, browser
    public var id: Self { self }
    public var title: String { self == .password ? "Username and password" : "Browser sign-in" }
}

public enum ViaError: LocalizedError, Equatable {
    case invalidServer, incompleteAuthentication, invalidCredential, backendUnavailable
    case certificate, gateway, signIn, tunnel, service, busy, timeout
    case invalidApplication, exclusionsUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidServer: "Enter a valid HTTPS VPN server address."
        case .incompleteAuthentication: "The gateway did not return a valid VPN session."
        case .invalidCredential: "Enter a password without line breaks."
        case .backendUnavailable: "Via couldn’t initialize its bundled VPN engine."
        case .certificate: "The gateway’s certificate could not be verified. Check the address or ask your VPN administrator."
        case .gateway: "Couldn’t reach the VPN gateway. Check the address and your internet connection."
        case .signIn: "The gateway couldn’t complete sign-in. Check your credentials, login group, and sign-in method."
        case .tunnel: "OpenConnect couldn’t establish or maintain the tunnel. Check the VPN gateway and try again."
        case .service: "Via’s tunnel service is unavailable. Check its approval in System Settings."
        case .busy: "A VPN tunnel in Via is already active or shutting down."
        case .timeout: "The connection timed out. Check the VPN gateway and try again."
        case .invalidApplication: "Choose a valid application bundle for this profile."
        case .exclusionsUnavailable: "App rules are unavailable. Enable Via’s network extension and reconnect."
        }
    }
}

public struct Profile: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var server: String
    public var username: String
    public var group: String
    public var vpnProtocol: VPNProtocol
    public var login: LoginMethod
    public var disableUDP: Bool
    public var excludedApplications: [ExcludedApplication]
    public var blockedApplications: [ExcludedApplication]
    public var hasAppRules: Bool { !excludedApplications.isEmpty || !blockedApplications.isEmpty }

    public init(id: UUID = UUID(), name: String = "", server: String = "", username: String = "",
                group: String = "", vpnProtocol: VPNProtocol = .ssl, login: LoginMethod = .password,
                disableUDP: Bool = false, excludedApplications: [ExcludedApplication] = [],
                blockedApplications: [ExcludedApplication] = []) {
        self.id = id
        self.name = name
        self.server = server
        self.username = username
        self.group = group
        self.vpnProtocol = vpnProtocol
        self.login = login
        self.disableUDP = disableUDP
        self.excludedApplications = excludedApplications
        self.blockedApplications = blockedApplications
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, server, username, group, vpnProtocol, login, disableUDP, excludedApplications, blockedApplications
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        server = try values.decode(String.self, forKey: .server)
        username = try values.decode(String.self, forKey: .username)
        group = try values.decode(String.self, forKey: .group)
        vpnProtocol = try values.decode(VPNProtocol.self, forKey: .vpnProtocol)
        login = try values.decode(LoginMethod.self, forKey: .login)
        disableUDP = try values.decode(Bool.self, forKey: .disableUDP)
        excludedApplications = try values.decodeIfPresent([ExcludedApplication].self, forKey: .excludedApplications) ?? []
        blockedApplications = try values.decodeIfPresent([ExcludedApplication].self, forKey: .blockedApplications) ?? []
    }

    public var host: String { (try? Self.serverURL(server).host) ?? server }

    public var passwordScope: [String] {
        [server, username, group, vpnProtocol.rawValue, login.rawValue]
    }

    public static func serverURL(_ value: String) throws -> URL {
        let address = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = address.contains("://") ? address : "https://\(address)"
        guard address.utf8.count <= 2048,
              !address.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains),
              !address.contains("\\"),
              let parts = URLComponents(string: candidate),
              parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, !host.hasPrefix("-"),
              !host.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains),
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.query == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              let url = parts.url
        else { throw ViaError.invalidServer }
        return url
    }
}
