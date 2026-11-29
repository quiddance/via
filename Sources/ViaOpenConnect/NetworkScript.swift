import CViaOpenConnect
import Foundation
import ViaCore

public enum NetworkScript {
    public static func withEmbeddedScript<T>(event: @escaping @Sendable (TunnelEvent) -> Void,
                                             _ action: (String) throws -> T) throws -> T {
        var path = Array("/private/var/run/via.XXXXXX".utf8CString)
        guard let result = mkdtemp(&path) else { throw fileError() }
        let directory = URL(fileURLWithPath: String(cString: result), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let script = directory.appendingPathComponent("vpnc-script")
        var count = 0
        let bytes = via_network_script(&count)!
        try Data(bytes: bytes, count: count).write(to: script)

        let events = directory.appendingPathComponent("events").path
        guard mkfifo(events, 0o600) == 0 else { throw fileError() }
        let fd = open(events, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw fileError() }
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .utility))
        reader.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 32)
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { return }
            for signal in buffer.prefix(count) {
                if signal == UInt8(ascii: "r") { event(.reconnecting) }
                if signal == UInt8(ascii: "c") { event(.connected) }
            }
        }
        reader.setCancelHandler { close(fd) }
        reader.resume()
        defer { reader.cancel() }

        let wrapper = directory.appendingPathComponent("route")
        let command = """
        if [ "$reason" = attempt-reconnect ]; then
            printf r > '\(events)'
        fi
        /bin/sh '\(script.path)' || exit $?
        if [ "$reason" = reconnect ]; then
            printf c > '\(events)'
        fi
        """
        try command.write(to: wrapper, atomically: true, encoding: .utf8)
        return try action("/bin/sh " + wrapper.path)
    }

    private static func fileError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
