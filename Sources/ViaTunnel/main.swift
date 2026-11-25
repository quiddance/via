import Darwin
import Foundation
import SystemConfiguration
import ViaCore

private func consoleUID() -> uid_t? {
    var uid: uid_t = 0
    guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil, uid >= 501 else { return nil }
    return uid
}

private func rootOwnedPath(_ path: String) -> Bool {
    guard let resolved = realpath(path, nil) else { return false }
    defer { free(resolved) }
    let canonical = String(cString: resolved)
    guard canonical.hasPrefix("/opt/local/") else { return false }
    var file = stat()
    guard lstat(canonical, &file) == 0, (file.st_mode & S_IFMT) == S_IFREG else { return false }
    for candidate in [path, canonical] {
        var current = candidate
        while current != "/" {
            var info = stat()
            guard lstat(current, &info) == 0, info.st_uid == 0,
                  (info.st_mode & S_IFMT) == S_IFLNK || info.st_mode & 0o022 == 0
            else { return false }
            current = (current as NSString).deletingLastPathComponent
        }
    }
    return true
}

private final class TunnelHost: NSObject, NSXPCListenerDelegate {
    let queue = DispatchQueue(label: "com.quiddance.via.tunnel.session")
    var active: Session?
    var shuttingDown = false

    func shutdown() {
        queue.async {
            self.shuttingDown = true
            guard let active = self.active else { exit(0) }
            active.stop()
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == consoleUID() else { return false }
        let session = Session(host: self, connection: connection)
        connection.exportedInterface = NSXPCInterface(with: TunnelService.self)
        connection.exportedObject = session
        connection.remoteObjectInterface = NSXPCInterface(with: TunnelEvents.self)
        connection.invalidationHandler = { [weak session] in session?.stop() }
        connection.interruptionHandler = { [weak session] in session?.stop() }
        connection.resume()
        return true
    }
}

private final class Session: NSObject, TunnelService {
    unowned let host: TunnelHost
    weak var connection: NSXPCConnection?
    let uid: uid_t
    var process: Process?
    var cancelled = false
    var connected = false

    init(host: TunnelHost, connection: NSXPCConnection) {
        self.host = host
        self.connection = connection
        self.uid = connection.effectiveUserIdentifier
    }

    func start(_ data: Data, reply: @escaping (String?) -> Void) {
        host.queue.async {
            do {
                guard !self.host.shuttingDown, !self.cancelled, self.uid == consoleUID() else { throw ViaError.service }
                guard self.host.active == nil else { throw ViaError.busy }
                guard data.count <= 524_288 else { throw ViaError.incompleteAuthentication }
                let request = try JSONDecoder().decode(TunnelRequest.self, from: data)
                try self.launch(request)
                reply(nil)
            } catch let error as ViaError {
                reply(error.localizedDescription)
            } catch {
                reply(ViaError.tunnel.localizedDescription)
            }
        }
    }

    private func launch(_ request: TunnelRequest) throws {
        guard let executable = OpenConnect.installedExecutable, rootOwnedPath(executable),
              rootOwnedPath(OpenConnect.networkScript) else { throw ViaError.backendMissing }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = try request.arguments()
        child.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/var/root", "LC_ALL": "C"]
        child.currentDirectoryURL = URL(fileURLWithPath: "/")
        let input = Pipe()
        let logs = Pipe()
        child.standardInput = input
        child.standardOutput = logs
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak self] child in
            self?.host.queue.async { [weak self] in self?.finish(child) }
        }
        try child.run()
        process = child
        host.active = self

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let cookie = Data((request.cookie + "\n").utf8)
            do { try input.fileHandleForWriting.write(contentsOf: cookie) }
            catch { self?.host.queue.async { [weak self] in self?.process?.terminate() } }
            try? input.fileHandleForWriting.close()
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let reader = logs.fileHandleForReading
            defer { try? reader.close() }
            var line = Data()
            while let bytes = try? reader.read(upToCount: 4096), !bytes.isEmpty {
                for byte in bytes {
                    if byte == 10 {
                        let message = String(decoding: line, as: UTF8.self)
                        self?.host.queue.async { [weak self] in self?.handle(message, from: child) }
                        line.removeAll(keepingCapacity: true)
                    } else if line.count < 1024 {
                        line.append(byte)
                    }
                }
            }
        }
    }

    private func handle(_ message: String, from child: Process) {
        guard process === child, !cancelled else { return }
        if message == OpenConnect.readyMarker {
            connected = true
            send(.connected)
        } else if message == OpenConnect.networkFailureMarker {
            child.terminate()
        } else if connected && message == OpenConnect.reconnectingMarker {
            send(.reconnecting)
        }
    }

    func stop() {
        host.queue.async {
            self.cancelled = true
            if let process = self.process, process.isRunning { process.terminate() }
        }
    }

    private func finish(_ child: Process) {
        guard process === child else { return }
        process = nil
        host.active = nil
        if host.shuttingDown { exit(0) }
        send(cancelled ? .stopped : .failed)
    }

    private func send(_ event: TunnelEvent) {
        (connection?.remoteObjectProxy as? TunnelEvents)?.update(event.rawValue)
    }
}

signal(SIGPIPE, SIG_IGN)
private let host = TunnelHost()
let listener = NSXPCListener(machServiceName: TunnelIPC.service)
listener.delegate = host
guard let requirement = TunnelIPC.peerRequirement(identifier: TunnelIPC.app) else { exit(EX_CONFIG) }
listener.setConnectionCodeSigningRequirement(requirement)
listener.resume()
signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termination.setEventHandler { host.shutdown() }
termination.resume()
RunLoop.main.run()
