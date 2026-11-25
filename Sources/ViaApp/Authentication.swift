import Foundation
import ViaCore

enum Authentication {
    static func run(profile: Profile, password: String?,
                    completion: @escaping (Result<TunnelRequest, Error>) -> Void) throws -> Process {
        guard let path = OpenConnect.installedExecutable else { throw ViaError.backendMissing }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = try OpenConnect.authArguments(for: profile)
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        process.environment = environment

        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        let passwordData = try password.map(OpenConnect.passwordInput)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try process.run()

        let group = DispatchGroup()
        let stdout = Drain(output.fileHandleForReading, group: group)
        let stderr = Drain(errors.fileHandleForReading, group: group)
        DispatchQueue.global(qos: .userInitiated).async {
            if let passwordData { try? input.fileHandleForWriting.write(contentsOf: passwordData) }
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
            group.wait()
            let result = Result {
                guard process.terminationStatus == 0 else {
                    throw OpenConnect.authenticationError(stderr.text)
                }
                return try TunnelRequest(output: stdout.text, profile: profile)
            }
            DispatchQueue.main.async { completion(result) }
        }
        return process
    }

    private final class Drain: @unchecked Sendable {
        private var data = Data()
        private var overflow = false
        var text: String { overflow ? "" : String(decoding: data, as: UTF8.self) }

        init(_ handle: FileHandle, group: DispatchGroup) {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                while let chunk = try? handle.read(upToCount: 4096), !chunk.isEmpty {
                    if self.data.count + chunk.count <= 131_072 { self.data.append(chunk) }
                    else { self.overflow = true }
                }
                try? handle.close()
            }
        }
    }
}
