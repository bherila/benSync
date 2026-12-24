import Foundation
import Darwin
import Testing
@testable import BenSyncCore

/// Cancellation should be observed within two seconds. The rest is an
/// allowance for loaded CI machines, not part of the target.
private let cancellationTarget: TimeInterval = 2
private let schedulingAllowance: TimeInterval = 4
private let cancellationLimit = cancellationTarget + schedulingAllowance

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
    func set(after delay: TimeInterval) { DispatchQueue.global().asyncAfter(deadline: .now() + delay) { self.set() } }
}

/// Reports each transfer update on the transferring thread, so a test can act
/// at an exact point without racing the transfer.
private final class HookedProgress: Progress, @unchecked Sendable {
    var onUpdate: (() -> Void)?
    override var completedUnitCount: Int64 { didSet { onUpdate?() } }
}

private func elapsed(_ body: () throws -> Void) rethrows -> TimeInterval {
    let start = DispatchTime.now().uptimeNanoseconds
    try body()
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
}

private func exits(_ process: Process, within limit: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(limit)
    while process.isRunning && Date() < deadline { usleep(20_000) }
    return !process.isRunning
}

/// A child that completes SFTP negotiation and then runs `behavior`.
private struct ScriptedServer {
    let temporary: TemporaryDirectory
    let wire: SFTPWire
    init(_ behavior: String, inactivityTimeout: TimeInterval = 60, isCancelled: (() -> Bool)? = nil) throws {
        temporary = try TemporaryDirectory()
        // Consume the client's 9-byte hello, then reply: length 5,
        // SSH_FXP_VERSION, version 3.
        let script = try temporary.write("server", "#!/bin/sh\ndd bs=9 count=1 of=/dev/null 2>/dev/null\nprintf '\\000\\000\\000\\005\\002\\000\\000\\000\\003'\n" + behavior + "\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var options = SSHSessionOptions(); options.inactivityTimeout = inactivityTimeout; options.isCancelled = isCancelled
        wire = try SFTPWire(localServer: script, options: options)
    }
    /// Larger than any platform's pipe buffer, so a stopped reader blocks it.
    func sendLargeFrame() throws { _ = try wire.send(6) { $0.bytes(Data(count: 1024 * 1024)) } }
}

/// Serialized: these tests block their thread by design, and running them all at
/// once would starve the rest of the suite.
@Suite("Transport stalls and cancellation", .serialized, .timeLimit(.minutes(2)))
struct TransportStallTests {
    @Test func peerThatStopsReadingCannotBlockAWriteForever() throws {
        let server = try ScriptedServer("exec sleep 60", inactivityTimeout: 0.5)
        let duration = elapsed { expectBackendError(.offline) { try server.sendLargeFrame() } }
        #expect(duration >= 0.4)
        #expect(duration < 0.5 + schedulingAllowance)
        #expect(!server.wire.isUsable)
        #expect(exits(server.wire.process, within: cancellationLimit))
        // The stream ends mid-frame, so later requests fail without waiting.
        #expect(elapsed { expectBackendError(.offline) { _ = try server.wire.request(4) } } < 1)
    }

    @Test func cancellationInterruptsABlockedWrite() throws {
        let cancelled = Flag(), server = try ScriptedServer("exec sleep 60", isCancelled: { cancelled.isSet })
        cancelled.set(after: 0.3)
        #expect(elapsed { expectBackendError(.cancelled) { try server.sendLargeFrame() } } < cancellationLimit)
        #expect(!server.wire.isUsable)
        #expect(exits(server.wire.process, within: cancellationLimit))
    }

    @Test func peerThatNeverRepliesTimesOutOrCancelsAndIsNotReused() throws {
        let silent = try ScriptedServer("exec sleep 60", inactivityTimeout: 0.5)
        #expect(elapsed { expectBackendError(.offline) { _ = try silent.wire.request(4) } } < 0.5 + schedulingAllowance)
        #expect(!silent.wire.isUsable)
        let cancelled = Flag(), waiting = try ScriptedServer("exec sleep 60", isCancelled: { cancelled.isSet })
        cancelled.set(after: 0.3)
        #expect(elapsed { expectBackendError(.cancelled) { _ = try waiting.wire.request(4) } } < cancellationLimit)
        #expect(exits(waiting.wire.process, within: cancellationLimit))
    }

    @Test func cancellationInterruptsNegotiation() throws {
        let temporary = try TemporaryDirectory(), cancelled = Flag()
        let script = try temporary.write("server", "#!/bin/sh\nexec sleep 60\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var options = SSHSessionOptions(); options.isCancelled = { cancelled.isSet }
        cancelled.set(after: 0.3)
        #expect(elapsed { expectBackendError(.cancelled) { _ = try SFTPWire(localServer: script, options: options) } } < cancellationLimit)
    }

    @Test func peerThatIgnoresTerminationIsStillReaped() throws {
        let cancelled = Flag()
        let server = try ScriptedServer("trap '' TERM\nwhile :; do sleep 1; done", isCancelled: { cancelled.isSet })
        cancelled.set(after: 0.5)
        expectBackendError(.cancelled) { try server.sendLargeFrame() }
        #expect(exits(server.wire.process, within: 2 + cancellationLimit))
    }

    @Test func slowTransferThatKeepsMovingOutlivesTheInactivityLimit() throws {
        // Each pause is far below the limit; the whole transfer is above it.
        let limit = 1.5
        let reader = try ScriptedServer("i=0; while [ $i -lt 400 ]; do dd bs=65536 count=1 of=/dev/null 2>/dev/null; sleep 0.15; i=$((i+1)); done",
                                        inactivityTimeout: limit)
        #expect(try elapsed { try reader.sendLargeFrame() } > limit)
        #expect(reader.wire.isUsable)
        // A 12-byte status reply for request 1, two bytes at a time.
        let pieces = ["\\000\\000", "\\000\\011", "\\145\\000", "\\000\\000", "\\001\\000", "\\000\\000", "\\000"]
        let writer = try ScriptedServer(pieces.map { "sleep 0.3; printf '\($0)'" }.joined(separator: "\n") + "\nexec sleep 60",
                                        inactivityTimeout: limit)
        var succeeded = false
        let duration = try elapsed { succeeded = try writer.wire.status(writer.wire.request(4)) }
        #expect(succeeded)
        #expect(duration > limit)
        #expect(writer.wire.isUsable)
    }

    @Test func processExitAndTruncatedRepliesAreReportedAsDisconnection() throws {
        let exited = try ScriptedServer("exit 0")
        #expect(exits(exited.wire.process, within: schedulingAllowance))
        expectBackendError(.offline) { try exited.sendLargeFrame() }
        #expect(!exited.wire.isUsable)
        let truncated = try ScriptedServer("printf '\\000\\000\\000\\011\\145\\000'; exit 0")
        expectBackendError(.offline) { _ = try truncated.wire.receive(1) }
        #expect(!truncated.wire.isUsable)
    }

    /// The real SFTP server is stopped mid-upload, as if the network vanished.
    @Test(arguments: [true, false]) func stalledUploadKeepsLocalBytesAndReconnects(cancel: Bool) throws {
        let temporary = try TemporaryDirectory()
        let remote = temporary.url.appendingPathComponent("remote"), source = temporary.url.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        let bytes = Data(repeating: 5, count: 4 * 1024 * 1024); try bytes.write(to: source)
        var options = SSHSessionOptions(); options.inactivityTimeout = cancel ? 60 : 1
        let backend = SFTPBackend(localServer: URL(fileURLWithPath: "/usr/libexec/sftp-server"), options: options)
        defer { backend.disconnect() }
        let root = try backend.canonicalRoot(remote.path), target = RemotePath.append(root, "large.bin")
        let process = try #require(backend.wire?.process)
        let progress = HookedProgress(parent: nil, userInfo: nil)
        progress.onUpdate = { [unowned progress] in
            guard progress.completedUnitCount > 0 else { return }
            progress.onUpdate = nil
            kill(process.processIdentifier, SIGSTOP)
            if cancel { DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { progress.cancel() } }
        }
        let duration = elapsed {
            expectBackendError(cancel ? .cancelled : .offline) { try backend.upload(source, to: target, replacing: nil, progress: progress) }
        }
        #expect(duration < cancellationLimit)
        #expect(exits(process, within: 2 + cancellationLimit))
        #expect(try Data(contentsOf: source) == bytes)
        expectBackendError(.notFound) { _ = try backend.stat(target) } // on a new connection
        try backend.upload(source, to: target, replacing: nil, progress: Progress(totalUnitCount: -1))
        #expect(try backend.stat(target).size == Int64(bytes.count))
    }

    @Test func waitingForABusyDestinationCanBeCancelledWithoutLosingTheLock() throws {
        let temporary = try TemporaryDirectory()
        let holder = try Storage(root: temporary.url), waiter = try Storage(root: temporary.url)
        let progress = Progress(totalUnitCount: 1)
        try holder.withLock("synthetic") {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { progress.cancel() }
            let duration = elapsed {
                expectBackendError(.cancelled) { try waiter.withLock("synthetic", progress: progress) { _ = Issue.record("Ran without the lock.") } }
            }
            #expect(duration < cancellationLimit)
        }
        // The abandoned wait must not keep the lock once it is granted.
        let released = Flag(), running = Progress(totalUnitCount: 1)
        DispatchQueue.global().asyncAfter(deadline: .now() + schedulingAllowance) { running.cancel() }
        try waiter.withLock("synthetic", progress: running) { released.set() }
        #expect(released.isSet)
    }

    @Test func waitingForABusyDestinationProceedsWhenItIsReleased() throws {
        let temporary = try TemporaryDirectory()
        let holder = try Storage(root: temporary.url), waiter = try Storage(root: temporary.url)
        let held = DispatchSemaphore(value: 0), released = Flag()
        DispatchQueue.global().async {
            try? holder.withLock("synthetic") { held.signal(); usleep(300_000); released.set() }
        }
        held.wait()
        #expect(try waiter.withLock("synthetic", progress: Progress(totalUnitCount: 1)) { released.isSet })
    }
}
