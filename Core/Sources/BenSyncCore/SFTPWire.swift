import Foundation
import Darwin

public struct SSHSessionOptions {
    public var askpassExecutable: URL?
    public var allowInteraction: Bool
    public var controlDirectory: URL?
    public var isCancelled: (() -> Bool)?
    /// Longest wait without a single byte moving. It is not a limit on total
    /// duration: a slow transfer that keeps progressing is never cut off.
    /// OpenSSH's own keepalive (30 seconds) normally reports a dead peer first.
    var inactivityTimeout: TimeInterval = 40
    public init(askpassExecutable: URL? = nil, allowInteraction: Bool = false, controlDirectory: URL? = nil) {
        self.askpassExecutable = askpassExecutable; self.allowInteraction = allowInteraction; self.controlDirectory = controlDirectory
    }
}

struct Packet {
    var data = Data()
    var offset = 0
    init(_ data: Data = Data()) { self.data = data }
    mutating func byte(_ value: UInt8) { data.append(value) }
    mutating func uint32(_ value: UInt32) { var n = value.bigEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) } }
    mutating func uint64(_ value: UInt64) { var n = value.bigEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) } }
    mutating func bytes(_ value: Data) { uint32(UInt32(value.count)); data.append(value) }
    mutating func string(_ value: String) { bytes(Data(value.utf8)) }
    mutating func readByte() throws -> UInt8 {
        guard offset < data.count else { throw malformed() }
        defer { offset += 1 }; return data[offset]
    }
    mutating func read32() throws -> UInt32 {
        guard offset + 4 <= data.count else { throw malformed() }
        defer { offset += 4 }; return data[offset..<offset+4].reduce(0) { ($0 << 8) | UInt32($1) }
    }
    mutating func read64() throws -> UInt64 {
        guard offset + 8 <= data.count else { throw malformed() }
        defer { offset += 8 }; return data[offset..<offset+8].reduce(0) { ($0 << 8) | UInt64($1) }
    }
    mutating func readBytes() throws -> Data {
        let count = Int(try read32())
        guard count <= data.count - offset else { throw malformed() }
        defer { offset += count }; return data.subdata(in: offset..<offset+count)
    }
    mutating func readString() throws -> String {
        guard let result = String(data: try readBytes(), encoding: .utf8) else { throw malformed() }
        return result
    }
    func malformed() -> BackendError { BackendError(.invalid, "The SFTP server returned a malformed packet.") }
}

/// A session uses one OpenSSH process for all requests. It inherits the user's
/// config, agent, jump hosts and identity selection without copying private keys.
/// Only the unsandboxed, private XPC broker instantiates this transport.
final class SFTPWire {
    let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private var nextID: UInt32 = 0
    private var pending: [UInt32: (UInt8, Packet)] = [:]
    private let errorLock = NSLock()
    private var errorTail = Data()
    private let inactivityTimeout: TimeInterval
    /// Set only while connecting. Host trust and password dialogs need time
    /// for deliberate user input, so this is separate from inactivity.
    private var handshakeDeadline: DispatchTime?
    private var closed = false
    private(set) var extensions: [String: String] = [:]
    var isCancelled: (() -> Bool)?

    init(profile: String? = nil, localServer: URL? = nil, options: SSHSessionOptions = .init()) throws {
        inactivityTimeout = options.inactivityTimeout
        isCancelled = options.isCancelled
        if let localServer { process.executableURL = localServer; process.arguments = [] }
        else {
            guard let profile, !profile.isEmpty, !profile.hasPrefix("-"), !profile.contains(where: { $0.isWhitespace || $0 == "\0" }) else {
                throw BackendError(.invalid, "Invalid SSH profile.")
            }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            var arguments = ["-T", options.allowInteraction ? "-oBatchMode=no" : "-oBatchMode=yes",
                             options.allowInteraction ? "-oStrictHostKeyChecking=ask" : "-oStrictHostKeyChecking=yes",
                             "-oPermitLocalCommand=no", "-oNumberOfPasswordPrompts=1",
                             "-oConnectTimeout=10", "-oServerAliveInterval=15", "-oServerAliveCountMax=2"]
            if let directory = options.controlDirectory {
                arguments += ["-oControlMaster=auto", "-oControlPersist=300", "-oControlPath=" + directory.appendingPathComponent("%C").path]
            }
            if options.allowInteraction { arguments += ["-oAddKeysToAgent=yes"] }
            arguments += ["-s", "--", profile, "sftp"]
            process.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            environment["SSH_ASKPASS_REQUIRE"] = options.allowInteraction ? "force" : "never"
            if let askpass = options.askpassExecutable { environment["SSH_ASKPASS"] = askpass.path }
            // A background service inherits launchd's SSH_AUTH_SOCK, matching
            // the default macOS Terminal agent. Custom per-terminal agents are
            // selected through IdentityAgent in the user's SSH config.
            process.environment = environment
        }
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else { return }
            self.errorLock.lock(); defer { self.errorLock.unlock() }
            self.errorTail.append(data)
            if self.errorTail.count > 4096 { self.errorTail = self.errorTail.suffix(4096) }
        }
        do {
            try process.run()
            handshakeDeadline = .now() + (options.allowInteraction ? 180 : options.inactivityTimeout)
            let stdin = input.fileHandleForWriting.fileDescriptor
            _ = fcntl(stdin, F_SETNOSIGPIPE, 1)
            // A blocking write could hang forever on a peer that stops reading.
            guard fcntl(stdin, F_SETFL, fcntl(stdin, F_GETFL) | O_NONBLOCK) == 0 else {
                throw BackendError(.internalError, "Cannot configure the SSH connection.")
            }
            var initialize = Packet(); initialize.byte(1); initialize.uint32(3)
            try writeFrame(initialize.data)
            var version = Packet(try readFrame())
            guard try version.readByte() == 2, try version.read32() == 3 else { throw BackendError(.unsupported, "This server does not support SFTP version 3.") }
            while version.offset < version.data.count {
                let name = try version.readString(); extensions[name] = try version.readString()
            }
            handshakeDeadline = nil
        } catch { disconnect(); throw error }
    }
    deinit { disconnect() }
    /// False once any request was interrupted: a partly written frame or an
    /// unread reply leaves the stream unusable, even while ssh is still exiting.
    var isUsable: Bool { !closed && process.isRunning }
    /// Ends only the ssh process this session started. A shared multiplexing
    /// master and the user's agent are separate processes and keep running.
    func disconnect() {
        guard !closed else { return }
        closed = true
        errors.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [process] in
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        try? output.fileHandleForReading.close()
        try? errors.fileHandleForReading.close()
    }
    func failure() -> BackendError {
        errorLock.lock(); defer { errorLock.unlock() }
        let detail = String(data: errorTail, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if detail.contains("Permission denied") { return BackendError(.permission, "SSH authentication failed. Unlock your key in the SSH agent, then retry.") }
        if detail.contains("Host key verification failed") || detail.contains("REMOTE HOST IDENTIFICATION") {
            return BackendError(.permission, "SSH host key verification failed. Verify this host in Terminal before connecting.")
        }
        return BackendError(.offline, "The SSH destination is unreachable. Cached files remain available.")
    }
    func send(_ type: UInt8, _ body: (inout Packet) -> Void = { _ in }) throws -> UInt32 {
        nextID &+= 1
        var packet = Packet(); packet.byte(type); packet.uint32(nextID); body(&packet)
        try writeFrame(packet.data)
        return nextID
    }
    func receive(_ id: UInt32) throws -> (UInt8, Packet) {
        if let packet = pending.removeValue(forKey: id) { return packet }
        while true {
            var packet = Packet(try readFrame())
            let type = try packet.readByte(), receivedID = try packet.read32()
            if receivedID == id { return (type, packet) }
            guard pending.count < 128 else { throw BackendError(.invalid, "Too many unexpected SFTP replies.") }
            pending[receivedID] = (type, packet)
        }
    }
    func request(_ type: UInt8, _ body: (inout Packet) -> Void = { _ in }) throws -> (UInt8, Packet) { try receive(send(type, body)) }
    func status(_ reply: (UInt8, Packet), eofAllowed: Bool = false) throws -> Bool {
        guard reply.0 == 101 else { throw BackendError(.invalid, "Unexpected SFTP status reply.") }
        var packet = reply.1
        let code = try packet.read32()
        if code == 0 { return true }
        if code == 1 && eofAllowed { return false }
        switch code {
        case 2: throw BackendError(.notFound, "The remote item no longer exists.")
        case 3: throw BackendError(.permission, "The SSH account does not have permission for this operation.")
        case 6, 7: throw BackendError(.offline, "The SFTP connection was lost.")
        case 8: throw BackendError(.unsupported, "The SFTP server does not support this operation.")
        default: throw BackendError(.internalError, "The SFTP server refused the operation (status \(code)).")
        }
    }
    func expect(_ type: UInt8, _ reply: (UInt8, Packet)) throws -> Packet {
        if reply.0 == 101 { _ = try status(reply) }
        guard reply.0 == type else { throw BackendError(.invalid, "Unexpected SFTP reply.") }
        return reply.1
    }
    /// The connection cannot be reused after an interrupted read or write.
    private func abort(_ error: BackendError) -> BackendError { disconnect(); return error }
    private func deadline() -> DispatchTime { handshakeDeadline ?? .now() + inactivityTimeout }
    /// Returns when the descriptor is ready, including for an error or hangup
    /// that the following read or write will report.
    private func wait(_ descriptor: Int32, for events: Int32, until deadline: DispatchTime) throws {
        while true {
            if isCancelled?() == true { throw abort(BackendError(.cancelled, "Transfer cancelled.")) }
            var item = pollfd(fd: descriptor, events: Int16(events), revents: 0)
            let ready = poll(&item, 1, 100)
            if ready > 0 { return }
            guard ready == 0 || errno == EINTR, .now() < deadline else { throw abort(failure()) }
        }
    }
    private func writeFrame(_ data: Data) throws {
        guard !closed else { throw failure() }
        var frame = Packet(); frame.uint32(UInt32(data.count)); frame.data.append(data)
        let descriptor = input.fileHandleForWriting.fileDescriptor
        var limit = deadline()
        try frame.data.withUnsafeBytes { bytes in
            var position = 0
            while position < bytes.count {
                try wait(descriptor, for: POLLOUT, until: limit)
                let n = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: position), bytes.count - position)
                if n < 0 && errno == EINTR { continue }
                // Ready, but without room for this write: do not spin.
                if n < 0 && errno == EAGAIN { usleep(1000); if .now() < limit { continue } }
                guard n > 0 else { throw abort(failure()) }
                position += n; limit = deadline()
            }
        }
    }
    private func readFrame() throws -> Data {
        var header = Packet(try readExact(4)); let size = Int(try header.read32())
        guard size > 0, size <= 16 * 1024 * 1024 else { throw abort(BackendError(.invalid, "Invalid SFTP frame size.")) }
        return try readExact(size)
    }
    private func readExact(_ count: Int) throws -> Data {
        guard !closed else { throw failure() }
        var data = Data(count: count), position = 0
        let descriptor = output.fileHandleForReading.fileDescriptor
        var limit = deadline()
        try data.withUnsafeMutableBytes { bytes in
            while position < count {
                try wait(descriptor, for: POLLIN, until: limit)
                let n = Darwin.read(descriptor, bytes.baseAddress!.advanced(by: position), count - position)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw abort(failure()) }
                position += n; limit = deadline()
            }
        }
        return data
    }
}
