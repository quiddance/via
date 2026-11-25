import Foundation

public enum OpenConnect {
    public static let executable = "/opt/local/sbin/openconnect"
    public static let alternateExecutable = "/opt/local/bin/openconnect"
    public static let networkScript = "/opt/local/etc/vpnc-scripts/vpnc-script"

    public static var installedExecutable: String? {
        [executable, alternateExecutable].first(where: FileManager.default.isExecutableFile(atPath:))
    }

    public static var isInstalled: Bool {
        installedExecutable != nil && FileManager.default.isExecutableFile(atPath: networkScript)
    }

    public static func authArguments(for profile: Profile) throws -> [String] {
        var args = ["--authenticate", "--non-inter", "--protocol=\(profile.vpnProtocol.rawValue)",
                    "--csd-wrapper=/usr/bin/false", "--os=mac-intel"]
        if !profile.username.isEmpty { args.append("--user=\(profile.username)") }
        if !profile.group.isEmpty { args.append("--authgroup=\(profile.group)") }
        switch profile.login {
        case .password: args += ["--passwd-on-stdin", "--no-external-auth"]
        case .browser: args.append("--external-browser=/usr/bin/open")
        }
        return args + ["--", try Profile.serverURL(profile.server).absoluteString]
    }

    public static func passwordInput(_ password: String) throws -> Data {
        guard !password.isEmpty, password.utf8.count < 4096,
              !password.unicodeScalars.contains(where: CharacterSet.newlines.union(.controlCharacters).contains)
        else { throw ViaError.invalidCredential }
        return Data((password + "\n").utf8)
    }

    public static func authenticationError(_ output: String) -> ViaError {
        let message = output.lowercased()
        if message.contains("certificate") && (message.contains("verif") || message.contains("trust")) {
            return .certificate
        }
        if ["failed to connect", "failed to resolve", "getaddrinfo", "connection refused", "timed out"]
            .contains(where: message.contains) { return .gateway }
        return .signIn
    }

    public static let reconnectingMarker = "VIA_TUNNEL_RECONNECTING"
    public static let readyMarker = "VIA_TUNNEL_READY"
    public static let networkFailureMarker = "VIA_NETWORK_SETUP_FAILED"

    // OpenConnect passes this fixed command to the shell with its vpnc-script environment.
    public static let routeCommand = """
    if [ "$reason" = attempt-reconnect ]; then
      /bin/echo VIA_TUNNEL_RECONNECTING
    fi
    if /opt/local/etc/vpnc-scripts/vpnc-script; then
      if [ "$reason" = connect ] || [ "$reason" = reconnect ]; then
        if [ -n "$TUNDEV" ] && /sbin/ifconfig "$TUNDEV" | /usr/bin/grep -Eq '^[[:space:]]+inet6? '; then
          /bin/echo VIA_TUNNEL_READY
        else
          /bin/echo VIA_NETWORK_SETUP_FAILED
          exit 1
        fi
      fi
    else
      /bin/echo VIA_NETWORK_SETUP_FAILED
      exit 1
    fi
    """
}

public struct TunnelRequest: Codable, Equatable, Sendable {
    public let server: String
    public let fingerprint: String
    public let resolve: String?
    public let cookie: String
    public let vpnProtocol: VPNProtocol
    public let disableUDP: Bool

    public init(output: String, profile: Profile) throws {
        var fields: [String: String] = [:]
        for line in output.split(separator: "\n") {
            guard let equal = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<equal])
            guard ["COOKIE", "HOST", "CONNECT_URL", "FINGERPRINT", "RESOLVE"].contains(key) else { continue }
            guard fields[key] == nil else { throw ViaError.incompleteAuthentication }
            let value = String(line[line.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
            fields[key] = try Self.shellValue(value)
        }
        guard let server = fields["CONNECT_URL"] ?? fields["HOST"], let fingerprint = fields["FINGERPRINT"],
              let cookie = fields["COOKIE"] else { throw ViaError.incompleteAuthentication }
        self.server = server
        self.fingerprint = fingerprint
        self.resolve = fields["RESOLVE"].flatMap { $0.isEmpty ? nil : $0 }
        self.cookie = cookie
        self.vpnProtocol = profile.vpnProtocol
        self.disableUDP = profile.disableUDP
        _ = try arguments()
    }

    public func arguments() throws -> [String] {
        let address = try Profile.serverURL(server).absoluteString
        guard !cookie.isEmpty, cookie.utf8.count <= 65_536,
              !cookie.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              fingerprint.range(of: #"^(pin-sha256:[A-Za-z0-9+/]{43}=|sha256:[0-9A-Fa-f]{64}|[0-9A-Fa-f]{40})$"#,
                                options: .regularExpression) != nil
        else { throw ViaError.incompleteAuthentication }
        var args = ["--protocol=\(vpnProtocol.rawValue)", "--servercert=\(fingerprint)", "--no-system-trust",
                    "--cookie-on-stdin", "--non-inter", "--no-external-auth", "--csd-wrapper=/usr/bin/false",
                    "--no-proxy", "--os=mac-intel", "--script=\(OpenConnect.routeCommand)"]
        if let resolve {
            let host = try Profile.serverURL(server).host ?? ""
            let prefix = "\(host):"
            guard resolve.hasPrefix(prefix) else { throw ViaError.incompleteAuthentication }
            let ip = String(resolve.dropFirst(prefix.count))
            let unwrapped = ip.hasPrefix("[") && ip.hasSuffix("]") ? String(ip.dropFirst().dropLast()) : ip
            var address4 = in_addr()
            var address6 = in6_addr()
            guard inet_pton(AF_INET, unwrapped, &address4) == 1 || inet_pton(AF_INET6, unwrapped, &address6) == 1
            else { throw ViaError.incompleteAuthentication }
            args.append("--resolve=\(resolve)")
        }
        if disableUDP { args.append("--no-dtls") }
        return args + ["--", address]
    }

    private static func shellValue(_ value: String) throws -> String {
        if !value.hasPrefix("'") {
            guard !value.contains("'") else { throw ViaError.incompleteAuthentication }
            return value
        }
        guard value.count > 1, value.hasSuffix("'") else { throw ViaError.incompleteAuthentication }
        let pieces = value.dropFirst().dropLast().components(separatedBy: "'\\''")
        guard pieces.allSatisfy({ !$0.contains("'") }) else { throw ViaError.incompleteAuthentication }
        return pieces.joined(separator: "'")
    }
}
