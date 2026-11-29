import Foundation
import Network
import NetworkExtension

protocol FlowRelay: AnyObject {
    func start()
    func stop(_ error: Error?)
}

private func endpoint(_ host: NWHostEndpoint) -> Network.NWEndpoint? {
    guard let port = Network.NWEndpoint.Port(host.port) else { return nil }
    return .hostPort(host: .init(host.hostname), port: port)
}

// Every callback rejoins queue; reads wait for writes to keep buffering bounded.
final class TCPRelay: FlowRelay {
    private let flow: NEAppProxyTCPFlow
    private let interface: NWInterface
    private let queue: DispatchQueue
    private let finished: () -> Void
    private var connection: NWConnection?
    private var stopped = false
    private var opened = false
    private var readEnded = false
    private var writeEnded = false

    init(flow: NEAppProxyTCPFlow, interface: NWInterface, queue: DispatchQueue, finished: @escaping () -> Void) {
        self.flow = flow
        self.interface = interface
        self.queue = queue
        self.finished = finished
    }

    func start() {
        guard let host = flow.remoteEndpoint as? NWHostEndpoint, let remote = endpoint(host) else {
            stop(POSIXError(.EINVAL)); return
        }
        let parameters = NWParameters.tcp
        parameters.requiredInterface = interface
        parameters.prohibitExpensivePaths = false
        let connection = NWConnection(to: remote, using: parameters)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped else { return }
            switch state {
            case .ready:
                guard !self.opened else { return }
                self.opened = true
                self.flow.open(withLocalEndpoint: nil) { error in
                    self.queue.async {
                        guard !self.stopped else { return }
                        if let error { self.stop(error); return }
                        self.readApp()
                        self.readNetwork()
                    }
                }
            case .failed(let error), .waiting(let error): self.stop(error)
            case .cancelled: self.stop(POSIXError(.ECANCELED))
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, !self.opened else { return }
            self.stop(POSIXError(.ETIMEDOUT))
        }
    }

    private func readApp() {
        flow.readData { data, error in
            self.queue.async {
                guard !self.stopped else { return }
                if let error { self.stop(error); return }
                guard let data else { self.stop(POSIXError(.EIO)); return }
                if data.isEmpty {
                    self.connection?.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                          completion: .contentProcessed { error in
                        if let error { self.stop(error); return }
                        self.flow.closeReadWithError(nil)
                        self.readEnded = true
                        if self.writeEnded { self.stop(nil) }
                    })
                } else {
                    self.connection?.send(content: data, completion: .contentProcessed { error in
                        guard !self.stopped else { return }
                        if let error { self.stop(error) } else { self.readApp() }
                    })
                }
            }
        }
    }

    private func readNetwork() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, complete, error in
            guard !self.stopped else { return }
            let resume: () -> Void = {
                if let error { self.stop(error) }
                else if complete {
                    self.flow.closeWriteWithError(nil)
                    self.writeEnded = true
                    if self.readEnded { self.stop(nil) }
                } else { self.readNetwork() }
            }
            if let data, !data.isEmpty {
                self.flow.write(data) { error in
                    self.queue.async {
                        guard !self.stopped else { return }
                        if let error { self.stop(error) } else { resume() }
                    }
                }
            } else { resume() }
        }
    }

    func stop(_ error: Error?) {
        guard !stopped else { return }
        stopped = true
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        flow.closeReadWithError(error)
        flow.closeWriteWithError(error)
        finished()
    }
}

final class UDPRelay: FlowRelay {
    private let flow: NEAppProxyUDPFlow
    private let interface: NWInterface
    private let queue: DispatchQueue
    private let finished: () -> Void
    private var connections: [Network.NWEndpoint: NWConnection] = [:]
    private var stopped = false
    private var lastActivity = Date()
    private var expiry: DispatchSourceTimer?

    init(flow: NEAppProxyUDPFlow, interface: NWInterface, queue: DispatchQueue, finished: @escaping () -> Void) {
        self.flow = flow
        self.interface = interface
        self.queue = queue
        self.finished = finished
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 60, repeating: 60)
        timer.setEventHandler { [weak self] in
            guard let self, Date().timeIntervalSince(self.lastActivity) >= 120 else { return }
            self.stop(nil)
        }
        expiry = timer
        timer.resume()
        flow.open(withLocalEndpoint: nil) { error in
            self.queue.async {
                guard !self.stopped else { return }
                if let error { self.stop(error) } else { self.readApp() }
            }
        }
    }

    private func readApp() {
        flow.readDatagrams { data, endpoints, error in
            self.queue.async {
                guard !self.stopped else { return }
                if let error { self.stop(error); return }
                guard let data, let endpoints else { self.stop(POSIXError(.EIO)); return }
                let hosts = endpoints.compactMap { $0 as? NWHostEndpoint }
                guard data.count == hosts.count else { self.stop(POSIXError(.EINVAL)); return }
                if data.isEmpty { self.stop(nil); return }
                self.send(data, endpoints: hosts, index: 0)
            }
        }
    }

    private func send(_ data: [Data], endpoints: [NWHostEndpoint], index: Int) {
        guard !stopped else { return }
        guard index < data.count else { readApp(); return }
        guard let remote = endpoint(endpoints[index]) else { stop(POSIXError(.EINVAL)); return }
        let connection: NWConnection
        if let existing = connections[remote] { connection = existing }
        else {
            guard connections.count < 256 else { stop(POSIXError(.ENOBUFS)); return }
            let parameters = NWParameters.udp
            parameters.requiredInterface = interface
            connection = NWConnection(to: remote, using: parameters)
            connections[remote] = connection
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection, !self.stopped else { return }
                switch state {
                case .ready: self.readNetwork(connection, from: endpoints[index])
                case .waiting(let error), .failed(let error): self.stop(error)
                default: break
                }
            }
            connection.start(queue: queue)
        }
        lastActivity = Date()
        connection.send(content: data[index], completion: .contentProcessed { error in
            guard !self.stopped else { return }
            if let error { self.stop(error) }
            else { self.send(data, endpoints: endpoints, index: index + 1) }
        })
    }

    private func readNetwork(_ connection: NWConnection, from remote: NWHostEndpoint) {
        connection.receiveMessage { data, _, _, error in
            guard !self.stopped else { return }
            if let error { self.stop(error); return }
            guard let data else { self.stop(POSIXError(.EIO)); return }
            self.lastActivity = Date()
            self.flow.writeDatagrams([data], sentBy: [remote]) { error in
                self.queue.async {
                    guard !self.stopped else { return }
                    if let error { self.stop(error) } else { self.readNetwork(connection, from: remote) }
                }
            }
        }
    }

    func stop(_ error: Error?) {
        guard !stopped else { return }
        stopped = true
        expiry?.cancel()
        expiry = nil
        for connection in connections.values {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        connections.removeAll()
        flow.closeReadWithError(error)
        flow.closeWriteWithError(error)
        finished()
    }
}
