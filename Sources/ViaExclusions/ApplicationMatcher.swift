import Foundation
import Security
import ViaCore

// Each provider confines its matcher to its own serial queue.
final class ApplicationMatcher {
    private let owner: UInt32
    private let applications: [ExcludedApplication]
    private let requirements: [SecRequirement]
    private var identities: [Data: Bool] = [:]

    init(owner: UInt32, applications: [ExcludedApplication]) {
        self.owner = owner
        self.applications = applications
        requirements = applications.compactMap { app in
            var code: SecStaticCode?
            var requirement: SecRequirement?
            guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: app.path) as CFURL, [], &code) == errSecSuccess,
                  let code, SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess else { return nil }
            return requirement
        }
    }

    func matches(_ token: Data?) -> Bool {
        guard !applications.isEmpty, let token, token.count == MemoryLayout<audit_token_t>.size,
              token.withUnsafeBytes({ $0.loadUnaligned(as: audit_token_t.self).val.1 }) == owner else { return false }
        if let cached = identities[token] { return cached }
        let result = matchesApplication(token)
        if identities.count >= 4096 { identities.removeAll() }
        identities[token] = result
        return result
    }

    private func matchesApplication(_ token: Data) -> Bool {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var path: CFURL?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit as String: token] as CFDictionary, [], &code) == errSecSuccess,
              let code, SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyPath(staticCode, [], &path) == errSecSuccess, let path else { return false }
        var url = (path as URL).resolvingSymlinksInPath()
        if applications.contains(where: { $0.contains(executablePath: url.path) }) { return true }
        // macOS can keep an updated app running from a code-sign clone, including its bundled helpers.
        while url.path != "/" {
            if url.pathExtension == "app" || url.lastPathComponent.hasSuffix(".app.bundle") {
                var bundleCode: SecStaticCode?
                if SecStaticCodeCreateWithPath(url as CFURL, [], &bundleCode) == errSecSuccess, let bundleCode,
                   requirements.contains(where: {
                       SecStaticCodeCheckValidity(bundleCode, SecCSFlags(rawValue: kSecCSDoNotValidateResources), $0) == errSecSuccess
                   }) { return true }
            }
            url.deleteLastPathComponent()
        }
        return false
    }

}
