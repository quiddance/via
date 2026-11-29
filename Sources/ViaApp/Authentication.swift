import AppKit
import ViaCore
import ViaOpenConnect

enum Authentication {
    static func run(profile: Profile, password: String?,
                    completion: @escaping (Result<TunnelRequest, Error>) -> Void) -> OpenConnectSession {
        let session = OpenConnectSession()
        let browser: OpenConnectSession.Browser? = profile.login == .browser ? openInBrowser : nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try session.authenticate(profile, password: password, browser: browser) }
            DispatchQueue.main.async { completion(result) }
        }
        return session
    }

    private static let openInBrowser: OpenConnectSession.Browser = { url in
        DispatchQueue.main.sync { NSWorkspace.shared.open(url) }
    }
}
