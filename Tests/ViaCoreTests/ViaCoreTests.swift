import Foundation
import XCTest
@testable import ViaCore

final class ViaCoreTests: XCTestCase {
    private let pin = "pin-sha256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

    func testNormalizesGatewayWithoutDroppingPortOrGroupPath() throws {
        let url = try Profile.serverURL("  vpn.example.com:443/engineering/team  ")
        XCTAssertEqual(url.absoluteString, "https://vpn.example.com:443/engineering/team")
        XCTAssertEqual(try Profile.serverURL("[2001:db8::1]:444/work").port, 444)
    }

    func testRejectsUnsafeOrAmbiguousGatewayAddresses() {
        for input in ["", "--config=/tmp/evil", "https://", "http://vpn.example.com",
                      "alice:secret@vpn.example.com", "vpn.example.com#x", "vpn.example.com?x=y",
                      "vpn.example.com:99999", "vpn.example.com\\evil", "vpn.example.com\nother", "vpn%0A.example.com"] {
            XCTAssertThrowsError(try Profile.serverURL(input), input)
        }
    }

    func testProfilesEncodeOnlySettings() throws {
        let profile = Profile(name: "Office", server: "https://vpn.example.com", username: "nick",
                              group: "staff", vpnProtocol: .globalProtect, disableUDP: true)
        let data = try JSONEncoder().encode(profile)
        XCTAssertEqual(try JSONDecoder().decode(Profile.self, from: data), profile)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(fields["password"])
        XCTAssertNil(fields["cookie"])
    }

    func testAuthOptionsAreBoundedAndPassPasswordOnlyOnStdin() throws {
        let profile = Profile(server: "vpn.example.com/work", username: "--config=/tmp/evil", group: "Team A")
        let args = try OpenConnect.authArguments(for: profile)
        XCTAssertTrue(args.contains("--user=--config=/tmp/evil"))
        XCTAssertTrue(args.contains("--authgroup=Team A"))
        XCTAssertTrue(args.contains("--passwd-on-stdin"))
        XCTAssertTrue(args.contains("--no-external-auth"))
        XCTAssertEqual(Array(args.suffix(2)), ["--", "https://vpn.example.com/work"])
        XCTAssertEqual(try OpenConnect.passwordInput("p@$$ w0rd"), Data("p@$$ w0rd\n".utf8))
        for password in ["", "bad\ninput", "bad\rinput", "bad\0input", String(repeating: "x", count: 4096)] {
            XCTAssertThrowsError(try OpenConnect.passwordInput(password))
        }
    }

    func testBrowserSignInUsesSystemBrowserWithoutFeedingAPassword() throws {
        let args = try OpenConnect.authArguments(for: Profile(server: "vpn.example.com", login: .browser))
        XCTAssertTrue(args.contains("--external-browser=/usr/bin/open"))
        XCTAssertFalse(args.contains("--passwd-on-stdin"))
        XCTAssertFalse(args.contains("--no-external-auth"))
    }

    func testAuthHandoffPreservesRedirectSNIPathAndPinWithoutLeakingCookie() throws {
        let output = """
        COOKIE='webvpn=secret=='
        HOST='192.0.2.18'
        CONNECT_URL='https://edge.example.com:8443/work'
        FINGERPRINT='\(pin)'
        RESOLVE='edge.example.com:192.0.2.18'
        """
        let profile = Profile(server: "vpn.example.com", vpnProtocol: .globalProtect, disableUDP: true)
        let request = try TunnelRequest(output: output, profile: profile)
        let args = try request.arguments()
        XCTAssertEqual(request.cookie, "webvpn=secret==")
        XCTAssertEqual(args.last, "https://edge.example.com:8443/work")
        XCTAssertTrue(args.contains("--resolve=edge.example.com:192.0.2.18"))
        XCTAssertTrue(args.contains("--servercert=\(pin)"))
        XCTAssertTrue(args.contains("--no-system-trust"))
        XCTAssertTrue(args.contains("--cookie-on-stdin"))
        XCTAssertTrue(args.contains("--no-dtls"))
        XCTAssertFalse(args.joined().contains(request.cookie))
        XCTAssertEqual(try JSONDecoder().decode(TunnelRequest.self, from: JSONEncoder().encode(request)), request)
    }

    func testRejectsMissingDuplicateOrMalformedAuthOutput() {
        let profile = Profile(server: "vpn.example.com")
        let valid = "COOKIE='secret'\nHOST='vpn.example.com'\nFINGERPRINT='\(pin)'\n"
        for output in ["COOKIE=only", valid + "COOKIE='other'", valid + "RESOLVE='other.example.com:192.0.2.1'",
                       valid + "RESOLVE='vpn.example.com:not-an-ip'",
                       valid.replacingOccurrences(of: pin, with: "pin-sha256:AAA"),
                       valid.replacingOccurrences(of: "vpn.example.com", with: "--config=evil"),
                       valid.replacingOccurrences(of: "'secret'", with: "'bad'quote'")] {
            XCTAssertThrowsError(try TunnelRequest(output: output, profile: profile), output)
        }
    }

    func testValidatesDecodedRequestsAgainAtPrivilegeBoundary() throws {
        let profile = Profile(server: "vpn.example.com")
        let valid = try TunnelRequest(output: "COOKIE=secret\nHOST=vpn.example.com\nFINGERPRINT=\(pin)", profile: profile)
        var contents = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
        contents["cookie"] = "first\nsecond"
        let decoded = try JSONDecoder().decode(TunnelRequest.self, from: JSONSerialization.data(withJSONObject: contents))
        XCTAssertThrowsError(try decoded.arguments()) { XCTAssertEqual($0 as? ViaError, .incompleteAuthentication) }
    }

    func testAuthenticationDiagnosticsUseFixedMessages() {
        XCTAssertEqual(OpenConnect.authenticationError("Server certificate verify failed: private.example"), .certificate)
        XCTAssertEqual(OpenConnect.authenticationError("getaddrinfo failed: private.example"), .gateway)
        XCTAssertEqual(OpenConnect.authenticationError("password=secret"), .signIn)
    }

    func testNetworkWrapperHasValidShellSyntax() throws {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-n", "-c", OpenConnect.routeCommand]
        try shell.run()
        shell.waitUntilExit()
        XCTAssertEqual(shell.terminationStatus, 0)
    }

    func testKeychainLifecycle() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIA_TEST_KEYCHAIN"] == "1",
                          "Run with VIA_TEST_KEYCHAIN=1 and an unlocked login Keychain.")
        let credentials = Credentials(service: "com.quiddance.via.tests.\(UUID().uuidString)")
        let profile = UUID()
        defer { try? credentials.remove(for: profile) }
        XCTAssertNil(try credentials.password(for: profile))
        try credentials.save("first-test-secret", for: profile)
        XCTAssertEqual(try credentials.password(for: profile), "first-test-secret")
        try credentials.save("replacement-test-secret", for: profile)
        XCTAssertEqual(try credentials.password(for: profile), "replacement-test-secret")
        XCTAssertNil(try credentials.password(for: UUID()))
        try credentials.remove(for: profile)
        try credentials.remove(for: profile)
        XCTAssertNil(try credentials.password(for: profile))
    }
}
