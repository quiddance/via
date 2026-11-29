import CViaOpenConnect
import Darwin
import Foundation
import Security
import ViaCore

public final class OpenConnectSession: @unchecked Sendable {
    public typealias Browser = @Sendable (URL) -> Bool

    private let lock = NSLock()
    private var commandFD: Int32 = -1
    private var cancelled = false

    public init() {}

    public static var version: String { String(cString: openconnect_get_version()) }

    public func cancel() {
        lock.withLock {
            cancelled = true
            if commandFD >= 0 { via_connect_cancel(commandFD) }
        }
    }

    public func authenticate(_ profile: Profile, password: String?, browser: Browser?) throws -> TunnelRequest {
        if let password { try GatewayCredentials.validatePassword(password) }
        let context = Context(profile: profile, password: password, browser: browser)
        return try withVPN(context, server: Profile.serverURL(profile.server), vpnProtocol: profile.vpnProtocol) { vpn in
            let code = openconnect_obtain_cookie(vpn)
            guard code == 0 else {
                if context.rejectedCertificate { throw ViaError.certificate }
                if [EHOSTUNREACH, ENETUNREACH, ECONNREFUSED, ETIMEDOUT, ENXIO].contains(-code) {
                    throw ViaError.gateway
                }
                throw ViaError.signIn
            }
            guard let server = openconnect_get_connect_url(vpn), let pin = openconnect_get_peer_cert_hash(vpn),
                  let cookie = openconnect_get_cookie(vpn) else { throw ViaError.incompleteAuthentication }
            let address = openconnect_get_hostname(vpn).flatMap { hostname -> String? in
                let value = String(cString: hostname)
                let dnsName = openconnect_get_dnsname(vpn).map { String(cString: $0) }
                if value == dnsName { return nil }
                return value.hasPrefix("[") && value.hasSuffix("]") ? String(value.dropFirst().dropLast()) : value
            }
            return try TunnelRequest(server: String(cString: server), fingerprint: String(cString: pin),
                                     address: address, cookie: String(cString: cookie), profile: profile)
        }
    }

    public func tunnel(_ request: TunnelRequest, routeScript: String,
                       event: @escaping @Sendable (TunnelEvent) -> Void) throws {
        let server = try request.validatedServer()
        let context = Context(request: request)
        try withVPN(context, server: server, vpnProtocol: request.vpnProtocol) { vpn in
            if request.disableUDP { _ = openconnect_disable_dtls(vpn) }
            guard openconnect_set_cookie(vpn, request.cookie) == 0,
                  openconnect_make_cstp_connection(vpn) == 0 else {
                throw context.rejectedCertificate ? ViaError.certificate : ViaError.tunnel
            }
            if !request.disableUDP { _ = openconnect_setup_dtls(vpn, 60) }
            guard openconnect_setup_tun_device(vpn, routeScript, nil) == 0 else { throw ViaError.tunnel }
            if via_check_interface(openconnect_get_ifname(vpn)) == 1 { event(.connected) }
            else { cancel() }
            _ = openconnect_mainloop(vpn, 300, RECONNECT_INTERVAL_MIN)
        }
    }

    private func withVPN<T>(_ context: Context, server: URL, vpnProtocol: VPNProtocol,
                            perform: (OpaquePointer) throws -> T) throws -> T {
        let user = Unmanaged.passUnretained(context).toOpaque()
        guard let vpn = via_connect_new(
            { data, _ in Context.from(data).verifyCertificate() },
            { data, form in Context.from(data).fill(form) },
            user
        ) else { throw ViaError.backendUnavailable }
        defer {
            lock.withLock { commandFD = -1 }
            openconnect_vpninfo_free(vpn)
            withExtendedLifetime(context) {}
        }
        context.vpn = vpn
        openconnect_set_system_trust(vpn, 0)
        guard openconnect_set_protocol(vpn, vpnProtocol.rawValue) == 0,
              openconnect_set_reported_os(vpn, "mac-intel") == 0,
              openconnect_setup_csd(vpn, getuid(), 1, "/usr/bin/false") == 0,
              openconnect_parse_url(vpn, server.absoluteString) == 0
        else { throw ViaError.backendUnavailable }

        if context.browser != nil {
            openconnect_set_external_browser_callback(vpn) { _, uri, data in
                guard let uri, let url = URL(string: String(cString: uri)), url.scheme == "https",
                      Context.from(data).browser?(url) == true else { return -EIO }
                return 0
            }
        }
        if let request = context.request {
            guard let hostname = openconnect_get_dnsname(vpn) else { throw ViaError.invalidServer }
            context.endpointHost = String(cString: hostname)
            context.endpointPort = openconnect_get_port(vpn)
            if request.address != nil {
                openconnect_override_getaddrinfo(vpn) { data, node, service, hints, result in
                    Context.from(data).resolve(node, service, hints, result)
                }
            }
        }

        let fd = openconnect_setup_cmd_pipe(vpn)
        guard fd >= 0 else { throw ViaError.backendUnavailable }
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            commandFD = fd
        }
        return try perform(vpn)
    }
}

private final class Context {
    let profile: Profile?
    let password: String?
    let browser: OpenConnectSession.Browser?
    let request: TunnelRequest?
    var vpn: OpaquePointer?
    var endpointHost: String?
    var endpointPort: Int32?
    var rejectedCertificate = false
    private var selectedGroup = false
    private var sentPassword = false

    init(profile: Profile, password: String?, browser: OpenConnectSession.Browser?) {
        self.profile = profile
        self.password = password
        self.browser = browser
        request = nil
    }

    init(request: TunnelRequest) {
        profile = nil
        password = nil
        browser = nil
        self.request = request
    }

    static func from(_ pointer: UnsafeMutableRawPointer?) -> Context {
        Unmanaged<Context>.fromOpaque(pointer!).takeUnretainedValue()
    }

    func verifyCertificate() -> Int32 {
        guard let vpn else { return -1 }
        let trusted: Bool
        if let request {
            let hostname = openconnect_get_dnsname(vpn).map { String(cString: $0) }
            trusted = hostname == endpointHost && openconnect_get_port(vpn) == endpointPort &&
                openconnect_check_peer_cert_hash(vpn, request.fingerprint) == 0
        } else {
            trusted = systemTrust(vpn)
        }
        rejectedCertificate = !trusted
        return trusted ? 0 : -1
    }

    private func systemTrust(_ vpn: OpaquePointer) -> Bool {
        guard let hostname = openconnect_get_dnsname(vpn) else { return false }
        let host = String(cString: hostname).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var chain: UnsafeMutablePointer<oc_cert>?
        let count = Int(openconnect_get_peer_cert_chain(vpn, &chain))
        guard let chain else { return false }
        defer { openconnect_free_peer_cert_chain(vpn, chain) }
        guard count > 0, count <= 32 else { return false }
        var certs = [SecCertificate]()
        for cert in UnsafeBufferPointer(start: chain, count: count) {
            guard cert.der_len > 0, let bytes = cert.der_data,
                  let certificate = SecCertificateCreateWithData(nil, Data(bytes: bytes, count: Int(cert.der_len)) as CFData)
            else { return false }
            certs.append(certificate)
        }
        var trust: SecTrust?
        let policy = SecPolicyCreateSSL(true, host as CFString)
        return SecTrustCreateWithCertificates(certs as CFArray, policy, &trust) == errSecSuccess &&
            trust.map { SecTrustEvaluateWithError($0, nil) } == true
    }

    func resolve(_ node: UnsafePointer<CChar>?, _ service: UnsafePointer<CChar>?,
                 _ hints: UnsafePointer<addrinfo>?, _ result: UnsafeMutablePointer<UnsafeMutablePointer<addrinfo>?>?) -> Int32 {
        guard let node, let address = request?.address, let hostname = endpointHost,
              String(cString: node).caseInsensitiveCompare(hostname) == .orderedSame
        else { return getaddrinfo(node, service, hints, result) }
        var numericHints = hints?.pointee ?? addrinfo()
        numericHints.ai_flags |= AI_NUMERICHOST
        return getaddrinfo(address, service, &numericHints, result)
    }

    func fill(_ form: UnsafeMutablePointer<oc_auth_form>?) -> Int32 {
        guard let form, let profile else { return OC_FORM_RESULT_ERR }
        let group = form.pointee.authgroup_opt
        if let group, !selectedGroup, !profile.group.isEmpty {
            guard let choice = choice(in: group, matching: profile.group),
                  setChoice(group, choice) else { return OC_FORM_RESULT_ERR }
            selectedGroup = true
            return OC_FORM_RESULT_NEWGROUP
        }
        var current = form.pointee.opts
        var filledUser = false
        while let field = current {
            current = field.pointee.next
            let option = field.pointee
            if option.flags & UInt32(OC_FORM_OPT_IGNORE) != 0 { continue }
            switch option.type {
            case OC_FORM_OPT_HIDDEN, OC_FORM_OPT_SSO_TOKEN, OC_FORM_OPT_SSO_USER:
                continue
            case OC_FORM_OPT_SELECT:
                let select = UnsafeMutableRawPointer(field).assumingMemoryBound(to: oc_form_opt_select.self)
                let index = select == group ? max(0, Int(form.pointee.authgroup_selection)) : 0
                guard index < select.pointee.nr_choices, let choice = select.pointee.choices?[index]?.pointee.name,
                      openconnect_set_option_value(field, choice) == 0 else { return OC_FORM_RESULT_ERR }
            case OC_FORM_OPT_TEXT:
                if option._value != nil { continue }
                guard !filledUser, !profile.username.isEmpty, !profile.username.utf8.contains(0),
                      openconnect_set_option_value(field, profile.username) == 0 else { return OC_FORM_RESULT_ERR }
                filledUser = true
            case OC_FORM_OPT_PASSWORD:
                guard !sentPassword, let password, openconnect_set_option_value(field, password) == 0
                else { return OC_FORM_RESULT_ERR }
                sentPassword = true
            case OC_FORM_OPT_TOKEN:
                // The library fills token fields when a token provider is configured.
                continue
            default:
                return OC_FORM_RESULT_ERR
            }
        }
        return OC_FORM_RESULT_OK
    }

    private func choice(in group: UnsafeMutablePointer<oc_form_opt_select>, matching name: String) -> UnsafePointer<CChar>? {
        guard group.pointee.nr_choices > 0, let choices = group.pointee.choices else { return nil }
        for index in 0..<Int(group.pointee.nr_choices) {
            guard let item = choices[index]?.pointee, let key = item.name else { continue }
            if String(cString: key) == name || item.label.map({ String(cString: $0) }) == name { return UnsafePointer(key) }
        }
        return nil
    }

    private func setChoice(_ group: UnsafeMutablePointer<oc_form_opt_select>, _ value: UnsafePointer<CChar>) -> Bool {
        openconnect_set_option_value(UnsafeMutableRawPointer(group).assumingMemoryBound(to: oc_form_opt.self), value) == 0
    }
}
