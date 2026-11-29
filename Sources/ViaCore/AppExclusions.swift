import Foundation

public struct ExcludedApplication: Codable, Equatable, Identifiable, Sendable {
    public var id: String { path }
    public let path: String
    public let name: String

    public init(path: String, name: String) throws {
        self.path = path
        self.name = name
        try validate()
    }

    public func validate() throws {
        guard path.hasPrefix("/"), path.hasSuffix(".app"), path.utf8.count <= 4096,
              URL(fileURLWithPath: path).standardizedFileURL.path == path,
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !name.isEmpty, name.utf8.count <= 512
        else { throw ViaError.invalidApplication }
    }

    public func contains(executablePath: String) -> Bool {
        executablePath == path || executablePath.hasPrefix(path + "/")
    }
}

public struct ExclusionPolicy: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let owner: UInt32
    public let applications: [ExcludedApplication]
    public let blockedApplications: [ExcludedApplication]

    public init(sessionID: UUID, owner: UInt32, applications: [ExcludedApplication],
                blockedApplications: [ExcludedApplication] = []) throws {
        guard applications.count <= 128, blockedApplications.count <= 128 else { throw ViaError.invalidApplication }
        for app in applications + blockedApplications { try app.validate() }
        self.sessionID = sessionID
        self.owner = owner
        self.applications = applications
        self.blockedApplications = blockedApplications
    }

    public var requiredProviders: Set<String> {
        var result = Set<String>()
        if !applications.isEmpty { result.insert("proxy") }
        if !blockedApplications.isEmpty { result.insert("filter") }
        return result
    }

    public func blocks(executablePath: String, userID: UInt32) -> Bool {
        owner == userID && blockedApplications.contains { $0.contains(executablePath: executablePath) }
    }

    public func excludes(executablePath: String, userID: UInt32) -> Bool {
        owner == userID && !blocks(executablePath: executablePath, userID: userID)
            && applications.contains { $0.contains(executablePath: executablePath) }
    }
}

@objc public protocol ExclusionService {
    func observe(_ provider: String)
    func ready(_ sessionID: String)
}

@objc public protocol ExclusionEvents {
    // nil clears the policy after the tunnel has restored the system routes.
    func updatePolicy(_ policy: Data?)
}
