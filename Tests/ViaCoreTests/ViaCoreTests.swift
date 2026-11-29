import Foundation
import Security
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

    func testExistingProfilesLoadWithoutExclusions() throws {
        let profile = Profile(name: "Office", server: "https://vpn.example.com", username: "nick")
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        fields.removeValue(forKey: "excludedApplications")
        fields.removeValue(forKey: "blockedApplications")
        let restored = try JSONDecoder().decode(Profile.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertEqual(restored, profile)
        XCTAssertTrue(restored.excludedApplications.isEmpty)
        XCTAssertTrue(restored.blockedApplications.isEmpty)
    }

    func testBlockListPersistsPerProfileAndSurvivesServiceHandoff() throws {
        let app = try ExcludedApplication(path: "/Applications/Chat.app", name: "Chat")
        let office = Profile(server: "vpn.example.com", blockedApplications: [app])
        let personal = Profile(server: "other.example.com")
        let stored = try JSONDecoder().decode([Profile].self, from: JSONEncoder().encode([office, personal]))
        XCTAssertEqual(stored[0].blockedApplications, [app])
        XCTAssertTrue(stored[0].hasAppRules)
        XCTAssertFalse(stored[1].hasAppRules)
        let request = try TunnelRequest(server: office.server, fingerprint: pin, address: nil, cookie: "session", profile: office)
        let start = TunnelStart(sessionID: UUID(), profile: office, request: request)
        let decoded = try JSONDecoder().decode(TunnelStart.self, from: JSONEncoder().encode(start))
        XCTAssertEqual(decoded.profile.blockedApplications, [app])
        var changed = office
        changed.blockedApplications = []
        XCTAssertEqual(changed.passwordScope, office.passwordScope)
    }

    func testBlockingWinsOverBypassAndNeedsFilterAcknowledgement() throws {
        let app = try ExcludedApplication(path: "/Applications/Chat.app", name: "Chat")
        let helper = app.path + "/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"
        let blockOnly = try ExclusionPolicy(sessionID: UUID(), owner: 501, applications: [], blockedApplications: [app])
        XCTAssertEqual(blockOnly.requiredProviders, ["filter"])
        XCTAssertTrue(blockOnly.blocks(executablePath: helper, userID: 501))
        XCTAssertFalse(blockOnly.blocks(executablePath: helper, userID: 502))
        XCTAssertFalse(blockOnly.blocks(executablePath: app.path + ".other/Helper", userID: 501))
        let both = try ExclusionPolicy(sessionID: UUID(), owner: 501, applications: [app], blockedApplications: [app])
        XCTAssertTrue(both.blocks(executablePath: helper, userID: 501))
        XCTAssertFalse(both.excludes(executablePath: helper, userID: 501))
        XCTAssertFalse(both.requiredProviders.isSubset(of: ["proxy"]))
        XCTAssertFalse(both.requiredProviders.isSubset(of: ["filter"]))
        XCTAssertTrue(both.requiredProviders.isSubset(of: ["proxy", "filter"]))
        XCTAssertEqual(try JSONDecoder().decode(ExclusionPolicy.self, from: JSONEncoder().encode(both)), both)
        XCTAssertThrowsError(try ExclusionPolicy(sessionID: UUID(), owner: 501, applications: [],
                                                blockedApplications: Array(repeating: app, count: 129)))
        let invalid = try JSONDecoder().decode(ExcludedApplication.self, from: Data(#"{"path":"/","name":"All"}"#.utf8))
        XCTAssertThrowsError(try ExclusionPolicy(sessionID: UUID(), owner: 501, applications: [], blockedApplications: [invalid]))
    }

    func testExclusionsStayWithTheirProfileAcrossStorageAndServiceHandoff() throws {
        let app = try ExcludedApplication(path: "/Applications/ChatGPT.app", name: "ChatGPT")
        let office = Profile(name: "Office", server: "vpn.example.com", excludedApplications: [app])
        let personal = Profile(name: "Personal", server: "other.example.com")
        let profiles = try JSONDecoder().decode([Profile].self, from: JSONEncoder().encode([office, personal]))
        XCTAssertEqual(profiles[0].excludedApplications, [app])
        XCTAssertTrue(profiles[1].excludedApplications.isEmpty)
        let request = try TunnelRequest(server: office.server, fingerprint: pin, address: nil, cookie: "session", profile: office)
        let start = TunnelStart(sessionID: UUID(), profile: office, request: request)
        let restored = try JSONDecoder().decode(TunnelStart.self, from: JSONEncoder().encode(start))
        XCTAssertEqual(restored.profile.excludedApplications, [app])
        var changed = office
        changed.excludedApplications = []
        XCTAssertEqual(changed.passwordScope, office.passwordScope)
    }

    func testExclusionsMatchAppAndBundledHelpersOnlyForTheTunnelOwner() throws {
        let app = try ExcludedApplication(path: "/Applications/Browser.app", name: "Browser")
        let policy = try ExclusionPolicy(sessionID: UUID(), owner: 501, applications: [app])
        XCTAssertTrue(policy.excludes(executablePath: "/Applications/Browser.app", userID: 501))
        XCTAssertTrue(policy.excludes(executablePath: "/Applications/Browser.app/Contents/MacOS/Browser", userID: 501))
        XCTAssertTrue(policy.excludes(executablePath: "/Applications/Browser.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper", userID: 501))
        XCTAssertFalse(policy.excludes(executablePath: "/Applications/Browser.app/Contents/MacOS/Browser", userID: 502))
        XCTAssertFalse(policy.excludes(executablePath: "/Applications/Browser.app.evil/Contents/MacOS/Browser", userID: 501))
        XCTAssertFalse(policy.excludes(executablePath: "/Applications/Other.app/Contents/MacOS/Other", userID: 501))
        let empty = try ExclusionPolicy(sessionID: UUID(), owner: 501, applications: [])
        XCTAssertFalse(empty.excludes(executablePath: "/Applications/Browser.app/Contents/MacOS/Browser", userID: 501))
    }

    func testMatchesTheBundlePathReturnedByMacOSCodeSigning() throws {
        let url = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path))
        var code: SecStaticCode?
        var path: CFURL?
        XCTAssertEqual(SecStaticCodeCreateWithPath(url as CFURL, [], &code), errSecSuccess)
        let staticCode = try XCTUnwrap(code)
        XCTAssertEqual(SecCodeCopyPath(staticCode, [], &path), errSecSuccess)
        let codePath = try XCTUnwrap(path) as URL
        let app = try ExcludedApplication(path: url.path, name: "Calculator")
        XCTAssertTrue(app.contains(executablePath: codePath.path))
    }

    func testMalformedExclusionsCannotReachThePrivilegedService() throws {
        for path in ["/", "/Applications", "Browser.app", "/Applications/../Browser.app", "/Applications/Browser.app/", "/Applications/Bad\n.app"] {
            XCTAssertThrowsError(try ExcludedApplication(path: path, name: "Bad"), path)
        }
        let invalid = Data(#"{"path":"/","name":"Everything"}"#.utf8)
        let app = try JSONDecoder().decode(ExcludedApplication.self, from: invalid)
        XCTAssertThrowsError(try ExclusionPolicy(sessionID: UUID(), owner: 501, applications: [app]))
        let valid = try ExcludedApplication(path: "/Applications/Browser.app", name: "Browser")
        XCTAssertThrowsError(try ExclusionPolicy(sessionID: UUID(), owner: 501, applications: Array(repeating: valid, count: 129)))
    }

    func testCredentialsRejectControlCharactersBeforeReachingTheCAPI() throws {
        try GatewayCredentials.validatePassword("p@$$ w0rd")
        for password in ["", "bad\ninput", "bad\rinput", "bad\0input", String(repeating: "x", count: 4096)] {
            XCTAssertThrowsError(try GatewayCredentials.validatePassword(password))
        }
    }

    func testPasswordScopeTracksLoginIdentity() {
        let profile = Profile(server: "https://vpn.example.com", username: "nick", group: "staff")
        var updated = profile
        updated.name = "Office"
        updated.disableUDP = true
        XCTAssertEqual(profile.passwordScope, updated.passwordScope)
        updated.server = "https://other.example.com"
        XCTAssertNotEqual(profile.passwordScope, updated.passwordScope)
        updated = profile
        updated.username = "other"
        XCTAssertNotEqual(profile.passwordScope, updated.passwordScope)
    }

    func testTunnelStatusRestoresProfileAndOriginalConnectionTime() throws {
        let profile = Profile(name: "Office", server: "https://vpn.example.com")
        let started = Date(timeIntervalSince1970: 100)
        var snapshot = TunnelSnapshot(id: UUID(), profile: profile)
        XCTAssertEqual(snapshot.phase, .connecting)
        XCTAssertNil(snapshot.connectedAt)
        XCTAssertTrue(snapshot.receive(.connected, at: started))
        XCTAssertTrue(snapshot.receive(.reconnecting))
        XCTAssertEqual(snapshot.phase, .reconnecting)
        XCTAssertTrue(snapshot.receive(.connected, at: started.addingTimeInterval(45)))
        XCTAssertEqual(snapshot.connectedAt, started)

        let data = try JSONEncoder().encode(TunnelStatus.active(snapshot))
        let restored = try JSONDecoder().decode(TunnelStatus.self, from: data)
        XCTAssertEqual(restored, .active(snapshot))
    }

    func testStoppingTunnelRejectsLateConnectionEvents() {
        var snapshot = TunnelSnapshot(id: UUID(), profile: Profile())
        XCTAssertTrue(snapshot.startStopping())
        XCTAssertFalse(snapshot.receive(.connected))
        XCTAssertFalse(snapshot.receive(.reconnecting))
        XCTAssertFalse(snapshot.startStopping())
        XCTAssertEqual(snapshot.phase, .stopping)
    }

    func testAuthHandoffPreservesGatewayPathAddressAndPin() throws {
        let profile = Profile(server: "vpn.example.com", vpnProtocol: .globalProtect, disableUDP: true)
        let request = try TunnelRequest(server: "https://edge.example.com:8443/work", fingerprint: pin,
                                        address: "192.0.2.18", cookie: "webvpn=secret=='", profile: profile)
        XCTAssertEqual(try request.validatedServer().absoluteString, "https://edge.example.com:8443/work")
        XCTAssertEqual(request.address, "192.0.2.18")
        XCTAssertEqual(request.fingerprint, pin)
        XCTAssertEqual(request.vpnProtocol, .globalProtect)
        XCTAssertTrue(request.disableUDP)
        XCTAssertEqual(try JSONDecoder().decode(TunnelRequest.self, from: JSONEncoder().encode(request)), request)
    }

    func testRejectsInvalidHandoffFields() throws {
        let profile = Profile(server: "vpn.example.com")
        for invalid in ["edge.example.com", "192.0.2.1\0junk", "--resolve=x"] {
            XCTAssertThrowsError(try TunnelRequest(server: profile.server, fingerprint: pin,
                                                   address: invalid, cookie: "session", profile: profile))
        }
        for invalid in ["", "pin-sha256:ABC", "sha1:ABC"] {
            XCTAssertThrowsError(try TunnelRequest(server: profile.server, fingerprint: invalid,
                                                   address: nil, cookie: "session", profile: profile))
        }
        XCTAssertNoThrow(try TunnelRequest(server: profile.server, fingerprint: pin,
                                           address: "2001:db8::1", cookie: "session", profile: profile))
    }

    func testValidatesDecodedRequestsAgainAtPrivilegeBoundary() throws {
        let profile = Profile(server: "vpn.example.com")
        let valid = try TunnelRequest(server: profile.server, fingerprint: pin, address: nil,
                                      cookie: "session", profile: profile)
        var contents = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
        contents["cookie"] = "first\nsecond"
        let decoded = try JSONDecoder().decode(TunnelRequest.self, from: JSONSerialization.data(withJSONObject: contents))
        XCTAssertThrowsError(try decoded.validatedServer()) { XCTAssertEqual($0 as? ViaError, .incompleteAuthentication) }
    }

    func testKeychainLifecycle() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIA_TEST_KEYCHAIN"] == "1",
                          "Run with VIA_TEST_KEYCHAIN=1 and an unlocked login Keychain.")
        let credentials = Credentials(service: "com.quiddance.via.tests.\(UUID().uuidString)")
        let profile = Profile(server: "https://vpn.example.com", username: "nick")
        defer { try? credentials.remove(for: profile.id) }
        XCTAssertNil(try credentials.password(for: profile))
        let legacyItem: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: credentials.service,
            kSecAttrAccount as String: profile.id.uuidString,
            kSecValueData as String: Data("legacy-test-secret".utf8)
        ]
        XCTAssertEqual(SecItemAdd(legacyItem as CFDictionary, nil), errSecSuccess)
        XCTAssertEqual(try credentials.password(for: profile), "legacy-test-secret")
        try credentials.save("first-test-secret", for: profile)
        XCTAssertEqual(try credentials.password(for: profile), "first-test-secret")
        try credentials.save("replacement-test-secret", for: profile)
        XCTAssertEqual(try credentials.password(for: profile), "replacement-test-secret")
        XCTAssertNil(try credentials.password(for: Profile()))
        var changed = profile
        changed.server = "https://other.example.com"
        XCTAssertNil(try credentials.password(for: changed))
        try credentials.remove(for: profile.id)
        try credentials.remove(for: profile.id)
        XCTAssertNil(try credentials.password(for: profile))
    }
}
