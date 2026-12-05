import Darwin
import Foundation

enum SSHProcessRunner {
    private static let ignoreSIGPIPEOnce: Void = {
        signal(SIGPIPE, SIG_IGN)
    }()

    static func controlSocketPath(prefix: String) -> String {
        "/tmp/\(prefix)-%r@%h:%p"
    }

    static func buildSSHArguments(
        hostAlias: String,
        useControlMaster: Bool,
        socketPrefix: String,
        connectTimeout: Int,
        remoteCommand: String
    ) -> [String] {
        var args = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=\(connectTimeout)",
            "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=2"
        ]
        if useControlMaster {
            args += [
                "-o", "ControlMaster=auto",
                "-o", "ControlPersist=600",
                "-o", "ControlPath=\(controlSocketPath(prefix: socketPrefix))"
            ]
        }
        args += [hostAlias, remoteCommand]
        return args
    }

    /// Resets any half-open ControlMaster mux daemon after sleep/VPN transitions without blocking cooperative threads.
    static func resetControlMaster(hostAlias: String, socketPrefix: String) {
        _ = ignoreSIGPIPEOnce
        let ctlPath = controlSocketPath(prefix: socketPrefix)
        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            proc.arguments = [
                "-O", "exit",
                "-o", "ControlPath=\(ctlPath)",
                hostAlias
            ]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            // Setting terminationHandler ensures Foundation reaps via GCD rather than CFRunLoop/TSD.
            proc.terminationHandler = { _ in }
            do {
                try proc.run()
                let pid = proc.processIdentifier
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3.0) {
                    if proc.isRunning && pid > 0 {
                        kill(pid, SIGKILL)
                    }
                }
            } catch {
                return
            }
        }
    }

    private final class ExecutionCoordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<(Int32, String, String), Error>?
        private var process: Process?
        private var watchdog: DispatchWorkItem?
        private var stdoutData = Data()
        private var stderrData = Data()
        private var stdoutDone = false
        private var stderrDone = false
        private var exitStatus: Int32?
        private var isFinished = false
        private var pendingOutcome: Result<(Int32, String, String), Error>?

        var finished: Bool {
            lock.withLock { isFinished }
        }

        func installContinuation(_ cont: CheckedContinuation<(Int32, String, String), Error>) {
            let immediate: Result<(Int32, String, String), Error>? = lock.withLock {
                if let outcome = pendingOutcome {
                    pendingOutcome = nil
                    return outcome
                }
                continuation = cont
                return nil
            }
            if let immediate {
                cont.resume(with: immediate)
            }
        }

        func attach(process proc: Process, watchdog item: DispatchWorkItem) -> Bool {
            let alreadyFinished: Bool = lock.withLock {
                if isFinished {
                    return true
                }
                self.process = proc
                self.watchdog = item
                return false
            }
            if alreadyFinished {
                item.cancel()
                Self.killProcessWithEscalation(proc)
                return false
            }
            return true
        }

        func recordStdout(_ data: Data) {
            let ready = lock.withLock { () -> (CheckedContinuation<(Int32, String, String), Error>?, (Int32, String, String))? in
                stdoutData = data
                stdoutDone = true
                return tryFinalizeLocked()
            }
            if let (cont, value) = ready {
                cont?.resume(returning: value)
            }
        }

        func recordStderr(_ data: Data) {
            let ready = lock.withLock { () -> (CheckedContinuation<(Int32, String, String), Error>?, (Int32, String, String))? in
                stderrData = data
                stderrDone = true
                return tryFinalizeLocked()
            }
            if let (cont, value) = ready {
                cont?.resume(returning: value)
            }
        }

        func recordTermination(status: Int32) {
            let ready = lock.withLock { () -> (CheckedContinuation<(Int32, String, String), Error>?, (Int32, String, String))? in
                exitStatus = status
                return tryFinalizeLocked()
            }
            if let (cont, value) = ready {
                cont?.resume(returning: value)
            }
        }

        func fail(_ error: Error, terminateProcess: Bool) {
            let (cont, proc, item): (CheckedContinuation<(Int32, String, String), Error>?, Process?, DispatchWorkItem?) = lock.withLock {
                guard !isFinished else { return (nil, nil, nil) }
                isFinished = true
                let c = continuation
                continuation = nil
                if c == nil {
                    pendingOutcome = .failure(error)
                }
                let p = process
                process = nil
                let w = watchdog
                watchdog = nil
                return (c, p, w)
            }
            item?.cancel()
            if terminateProcess, let proc {
                Self.killProcessWithEscalation(proc)
            }
            cont?.resume(throwing: error)
        }

        private func tryFinalizeLocked() -> (CheckedContinuation<(Int32, String, String), Error>?, (Int32, String, String))? {
            guard !isFinished, stdoutDone, stderrDone, let code = exitStatus else {
                return nil
            }
            isFinished = true
            watchdog?.cancel()
            watchdog = nil
            process = nil
            let outStr = String(data: stdoutData, encoding: .utf8) ?? ""
            let errStr = String(data: stderrData, encoding: .utf8) ?? ""
            let tuple = (code, outStr, errStr)
            if let c = continuation {
                continuation = nil
                return (c, tuple)
            } else {
                pendingOutcome = .success(tuple)
                return (nil, tuple)
            }
        }

        private static func killProcessWithEscalation(_ proc: Process) {
            guard proc.isRunning else { return }
            let pid = proc.processIdentifier
            proc.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                if proc.isRunning && pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    /// Runs `/usr/bin/ssh` completely off Swift's cooperative thread pool using `terminationHandler`
    /// (bypassing `NSConcreteTask.waitUntilExit()` RunLoop deadlocks), draining pipes on GCD utility queues,
    /// enforcing hard wall-clock continuation timeouts, and honoring Swift Task cancellation immediately.
    static func runSSH(
        hostAlias: String,
        useControlMaster: Bool,
        socketPrefix: String,
        connectTimeout: Int = 7,
        remoteCommand: String,
        stdinString: String?,
        timeoutSeconds: Double
    ) async throws -> (Int32, String, String) {
        _ = ignoreSIGPIPEOnce

        let arguments = buildSSHArguments(
            hostAlias: hostAlias,
            useControlMaster: useControlMaster,
            socketPrefix: socketPrefix,
            connectTimeout: connectTimeout,
            remoteCommand: remoteCommand
        )

        let coordinator = ExecutionCoordinator()

        do {
            let result: (Int32, String, String) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    coordinator.installContinuation(continuation)
                    guard !coordinator.finished else { return }

                    DispatchQueue.global(qos: .utility).async {
                        guard !coordinator.finished else { return }

                        let proc = Process()
                        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                        proc.arguments = arguments

                        var env = ProcessInfo.processInfo.environment
                        if env["HOME"] == nil {
                            env["HOME"] = NSHomeDirectory()
                        }
                        proc.environment = env

                        let outPipe = Pipe()
                        let errPipe = Pipe()
                        let outRead = outPipe.fileHandleForReading
                        let errRead = errPipe.fileHandleForReading
                        proc.standardOutput = outPipe
                        proc.standardError = errPipe

                        let inPipe: Pipe?
                        if stdinString != nil {
                            let p = Pipe()
                            _ = fcntl(p.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                            proc.standardInput = p
                            inPipe = p
                        } else {
                            proc.standardInput = FileHandle.nullDevice
                            inPipe = nil
                        }

                        // Must be set prior to `run()` so Foundation uses GCD process exit notification instead of CFRunLoop.
                        proc.terminationHandler = { finishedProc in
                            coordinator.recordTermination(status: finishedProc.terminationStatus)
                        }

                        let watchdog = DispatchWorkItem {
                            coordinator.fail(CollectorError.timeout, terminateProcess: true)
                        }

                        do {
                            try proc.run()
                        } catch {
                            try? outRead.close()
                            try? errRead.close()
                            try? inPipe?.fileHandleForWriting.close()
                            coordinator.fail(error, terminateProcess: false)
                            return
                        }

                        guard coordinator.attach(process: proc, watchdog: watchdog) else {
                            try? inPipe?.fileHandleForWriting.close()
                            return
                        }

                        DispatchQueue.global(qos: .utility).asyncAfter(
                            deadline: .now() + timeoutSeconds,
                            execute: watchdog
                        )

                        if let input = stdinString, let inWrite = inPipe?.fileHandleForWriting {
                            DispatchQueue.global(qos: .utility).async {
                                if let d = input.data(using: .utf8) {
                                    try? inWrite.write(contentsOf: d)
                                }
                                try? inWrite.close()
                            }
                        }

                        DispatchQueue.global(qos: .utility).async {
                            let data = (try? outRead.readToEnd()) ?? Data()
                            try? outRead.close()
                            coordinator.recordStdout(data)
                        }

                        DispatchQueue.global(qos: .utility).async {
                            let data = (try? errRead.readToEnd()) ?? Data()
                            try? errRead.close()
                            coordinator.recordStderr(data)
                        }
                    }
                }
            } onCancel: {
                coordinator.fail(CancellationError(), terminateProcess: true)
            }

            if result.0 == 255 && useControlMaster {
                resetControlMaster(hostAlias: hostAlias, socketPrefix: socketPrefix)
            }
            return result
        } catch {
            if useControlMaster, case CollectorError.timeout = error {
                resetControlMaster(hostAlias: hostAlias, socketPrefix: socketPrefix)
            }
            throw error
        }
    }
}
