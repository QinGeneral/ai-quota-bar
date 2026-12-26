import Darwin
import Foundation

struct ProcessExecutionResult: Equatable {
    var exitCode: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool
    var cancelled: Bool
    var stdoutTruncated: Bool
    var stderrTruncated: Bool
}

/// 仅追踪 QuotaBar 自己创建且明确归属的子进程组，严禁全局杀进程。
final class ActiveProcessRegistry: @unchecked Sendable {
    static let shared = ActiveProcessRegistry()

    private let lock = NSLock()
    private var activeGroups: [pid_t: pid_t] = [:]

    var activeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeGroups.count
    }

    func register(pid: pid_t, pgid: pid_t) {
        lock.lock()
        activeGroups[pid] = pgid
        lock.unlock()
    }

    func unregister(pid: pid_t) {
        lock.lock()
        activeGroups.removeValue(forKey: pid)
        lock.unlock()
    }

    /// 退出应用或收到终止信号时，同步回收所有由 QuotaBar 创建的活动子进程组。
    func terminateAll(gracePeriod: TimeInterval = 0.5) {
        lock.lock()
        let snapshot = activeGroups
        lock.unlock()
        guard !snapshot.isEmpty else { return }

        let uniqueGroups = Set(snapshot.values)
        for pgid in uniqueGroups where pgid > 0 {
            _ = Darwin.kill(-pgid, SIGTERM)
        }

        let deadline = Date().addingTimeInterval(max(0.05, gracePeriod))
        while Date() < deadline {
            let remaining = uniqueGroups.filter { pgid in
                !ManagedProcessRunner.livePIDs(inProcessGroup: pgid).isEmpty
            }
            if remaining.isEmpty { break }
            usleep(20_000)
        }

        for pgid in uniqueGroups where pgid > 0 {
            if !ManagedProcessRunner.livePIDs(inProcessGroup: pgid).isEmpty {
                _ = Darwin.kill(-pgid, SIGKILL)
            }
        }
    }
}

/// 基于 `posix_spawn` 的受控外部进程执行器：
/// - 原子放入独立进程组（`POSIX_SPAWN_SETPGROUP`），避免竞态。
/// - 默认关闭无关文件描述符（`POSIX_SPAWN_CLOEXEC_DEFAULT`）。
/// - 独立工作目录（`posix_spawn_file_actions_addchdir_np`），stdin 指向 `/dev/null`。
/// - 异步排空 stdout/stderr 并限制内存上限，防止管道阻塞或内存膨胀。
/// - 超时、取消、正常退出前均按进程组清理所有孙进程，防止孤儿进程残留。
enum ManagedProcessRunner {
    static let defaultMaxOutputBytes = 2 * 1024 * 1024

    static func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL,
        timeout: TimeInterval,
        gracePeriod: TimeInterval = 1.5,
        maxOutputBytes: Int = defaultMaxOutputBytes,
        registry: ActiveProcessRegistry = .shared
    ) async -> ProcessExecutionResult {
        let controller = SpawnController()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let result = runBlocking(
                        executable: executable,
                        arguments: arguments,
                        environment: environment,
                        workingDirectory: workingDirectory,
                        timeout: timeout,
                        gracePeriod: gracePeriod,
                        maxOutputBytes: maxOutputBytes,
                        controller: controller,
                        registry: registry)
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            controller.cancel()
        }
    }

    static func livePIDs(inProcessGroup pgid: pid_t, excluding excludedPID: pid_t? = nil) -> [pid_t] {
        guard pgid > 0 else { return [] }
        let estimatedCount = proc_listpgrppids(pgid, nil, 0)
        guard estimatedCount > 0 else { return [] }
        let capacity = max(64, Int(estimatedCount) + 16)
        var buffer = [pid_t](repeating: 0, count: capacity)
        // 注意：macOS 的 proc_listpgrppids 返回的是 PID 个数（不是字节数）。
        let pidCount = proc_listpgrppids(pgid, &buffer, Int32(capacity * MemoryLayout<pid_t>.stride))
        guard pidCount > 0 else { return [] }
        let safeCount = min(Int(pidCount), capacity)
        return buffer.prefix(safeCount).filter { pid in
            pid > 0 && pid != excludedPID
        }
    }

    private final class SpawnController: @unchecked Sendable {
        private let lock = NSLock()
        private var pgid: pid_t = 0
        private var cancelledFlag = false
        private var finished = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelledFlag
        }

        func attach(pgid: pid_t) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            self.pgid = pgid
            return cancelledFlag
        }

        func markFinished() {
            lock.lock()
            finished = true
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancelledFlag = true
            let group = pgid
            let isDone = finished
            lock.unlock()
            if !isDone, group > 0 {
                _ = Darwin.kill(-group, SIGTERM)
            }
        }
    }

    private final class PipeCapture {
        var data = Data()
        var truncated = false
    }

    private static func runBlocking(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL,
        timeout: TimeInterval,
        gracePeriod: TimeInterval,
        maxOutputBytes: Int,
        controller: SpawnController,
        registry: ActiveProcessRegistry
    ) -> ProcessExecutionResult {
        if controller.isCancelled || Task.isCancelled {
            return ProcessExecutionResult(
                exitCode: -1,
                stdout: "",
                stderr: "",
                timedOut: false,
                cancelled: true,
                stdoutTruncated: false,
                stderrTruncated: false)
        }

        var stdoutFDs: [Int32] = [-1, -1]
        var stderrFDs: [Int32] = [-1, -1]
        guard pipe(&stdoutFDs) == 0 else {
            return failedResult("pipe(stdout) failed: \(String(cString: strerror(errno)))")
        }
        guard pipe(&stderrFDs) == 0 else {
            close(stdoutFDs[0])
            close(stdoutFDs[1])
            return failedResult("pipe(stderr) failed: \(String(cString: strerror(errno)))")
        }

        _ = fcntl(stdoutFDs[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(stderrFDs[0], F_SETFD, FD_CLOEXEC)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, stdoutFDs[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderrFDs[1], STDERR_FILENO)
        posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectory.path)

        var spawnAttr: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttr)
        defer { posix_spawnattr_destroy(&spawnAttr) }

        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF)
        posix_spawnattr_setflags(&spawnAttr, flags)
        posix_spawnattr_setpgroup(&spawnAttr, 0)
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        sigaddset(&defaultSignals, SIGTERM)
        sigaddset(&defaultSignals, SIGINT)
        sigaddset(&defaultSignals, SIGPIPE)
        posix_spawnattr_setsigdefault(&spawnAttr, &defaultSignals)

        let argvStrings = [executable] + arguments
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        let cArgv = argvStrings.map { strdup($0) } + [nil]
        let cEnv = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgv { free(ptr) }
            for ptr in cEnv { free(ptr) }
        }

        var childPID: pid_t = 0
        let spawnStatus = posix_spawn(&childPID, executable, &fileActions, &spawnAttr, cArgv, cEnv)

        // 父进程立即关闭管道写端，确保子进程退出后读端能收到 EOF。
        close(stdoutFDs[1])
        close(stderrFDs[1])

        guard spawnStatus == 0, childPID > 0 else {
            close(stdoutFDs[0])
            close(stderrFDs[0])
            return failedResult("posix_spawn failed: \(String(cString: strerror(spawnStatus)))")
        }

        let pgid = childPID
        registry.register(pid: childPID, pgid: pgid)

        let stdoutCapture = PipeCapture()
        let stderrCapture = PipeCapture()
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            drainPipe(fd: stdoutFDs[0], maxBytes: maxOutputBytes, into: stdoutCapture)
            ioGroup.leave()
        }
        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            drainPipe(fd: stderrFDs[0], maxBytes: maxOutputBytes, into: stderrCapture)
            ioGroup.leave()
        }

        if controller.attach(pgid: pgid) {
            _ = Darwin.kill(-pgid, SIGTERM)
        }

        let stateLock = NSLock()
        var timedOut = false
        var killScheduled = false
        var childExited = false
        let exitSemaphore = DispatchSemaphore(value: 0)

        let procSource = DispatchSource.makeProcessSource(
            identifier: childPID,
            eventMask: .exit,
            queue: DispatchQueue.global(qos: .utility))
        procSource.setEventHandler {
            stateLock.lock()
            let already = childExited
            childExited = true
            stateLock.unlock()
            if !already {
                exitSemaphore.signal()
            }
        }
        procSource.resume()

        // 兜底检查：防止进程在 DispatchSource 注册前已变为僵尸。
        var peekInfo = siginfo_t()
        if waitid(P_PID, id_t(childPID), &peekInfo, WEXITED | WNOHANG | WNOWAIT) == 0, peekInfo.si_pid == childPID {
            stateLock.lock()
            let already = childExited
            childExited = true
            stateLock.unlock()
            if !already {
                exitSemaphore.signal()
            }
        }

        let effectiveTimeout = max(0.05, timeout)
        let deadline = Date().addingTimeInterval(effectiveTimeout)

        while true {
            stateLock.lock()
            let exited = childExited
            stateLock.unlock()
            if exited { break }

            if controller.isCancelled || Task.isCancelled {
                terminateProcessGroup(pgid: pgid, leaderPID: childPID, gracePeriod: min(gracePeriod, 0.6))
                break
            }

            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                stateLock.lock()
                timedOut = true
                let shouldKill = !killScheduled
                killScheduled = true
                stateLock.unlock()
                if shouldKill {
                    terminateProcessGroup(pgid: pgid, leaderPID: childPID, gracePeriod: gracePeriod)
                }
                break
            }

            let waitSlice = min(remaining, 0.05)
            _ = exitSemaphore.wait(timeout: .now() + waitSlice)
        }

        procSource.cancel()

        // 关键：在 waitpid 回收 leaderPID 之前，leaderPID 仍是僵尸态，内核保证 pgid 不会被复用到其他进程。
        // 此时清理同一进程组内任何残留的孙进程，彻底杜绝孤儿进程与管道挂死。
        cleanupDescendants(pgid: pgid, leaderPID: childPID, gracePeriod: min(gracePeriod, 0.3))

        var rawStatus: Int32 = 0
        var reapedPID: pid_t
        repeat {
            reapedPID = waitpid(childPID, &rawStatus, 0)
        } while reapedPID == -1 && errno == EINTR

        controller.markFinished()
        registry.unregister(pid: childPID)

        // 进程组内所有进程均已退出，等待管道排空（设有上限避免任何异常句柄阻塞）。
        if ioGroup.wait(timeout: .now() + 2.0) == .timedOut {
            close(stdoutFDs[0])
            close(stderrFDs[0])
            _ = ioGroup.wait(timeout: .now() + 0.5)
        }

        let exitCode = decodeExitCode(rawStatus, reaped: reapedPID == childPID)
        stateLock.lock()
        let didTimeout = timedOut
        stateLock.unlock()

        return ProcessExecutionResult(
            exitCode: exitCode,
            stdout: String(data: stdoutCapture.data, encoding: .utf8) ?? "",
            stderr: String(data: stderrCapture.data, encoding: .utf8) ?? "",
            timedOut: didTimeout,
            cancelled: controller.isCancelled || Task.isCancelled,
            stdoutTruncated: stdoutCapture.truncated,
            stderrTruncated: stderrCapture.truncated)
    }

    private static func terminateProcessGroup(pgid: pid_t, leaderPID: pid_t, gracePeriod: TimeInterval) {
        guard pgid > 0 else { return }
        _ = Darwin.kill(-pgid, SIGTERM)

        let deadline = Date().addingTimeInterval(max(0.05, gracePeriod))
        while Date() < deadline {
            var info = siginfo_t()
            let leaderExited = waitid(P_PID, id_t(leaderPID), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == leaderPID
            let descendants = livePIDs(inProcessGroup: pgid, excluding: leaderPID)
            if leaderExited && descendants.isEmpty {
                return
            }
            usleep(20_000)
        }

        _ = Darwin.kill(-pgid, SIGKILL)
    }

    private static func cleanupDescendants(pgid: pid_t, leaderPID: pid_t, gracePeriod: TimeInterval) {
        let initial = livePIDs(inProcessGroup: pgid, excluding: leaderPID)
        guard !initial.isEmpty else { return }

        _ = Darwin.kill(-pgid, SIGTERM)
        let deadline = Date().addingTimeInterval(max(0.05, gracePeriod))
        while Date() < deadline {
            if livePIDs(inProcessGroup: pgid, excluding: leaderPID).isEmpty {
                return
            }
            usleep(15_000)
        }

        if !livePIDs(inProcessGroup: pgid, excluding: leaderPID).isEmpty {
            _ = Darwin.kill(-pgid, SIGKILL)
            let killDeadline = Date().addingTimeInterval(0.3)
            while Date() < killDeadline {
                if livePIDs(inProcessGroup: pgid, excluding: leaderPID).isEmpty {
                    return
                }
                usleep(10_000)
            }
        }
    }

    private static func drainPipe(fd: Int32, maxBytes: Int, into capture: PipeCapture) {
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                let remaining = max(0, maxBytes - capture.data.count)
                if remaining > 0 {
                    let take = min(count, remaining)
                    capture.data.append(buffer, count: take)
                    if take < count {
                        capture.truncated = true
                    }
                } else {
                    capture.truncated = true
                }
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }
    }

    private static func decodeExitCode(_ status: Int32, reaped: Bool) -> Int32 {
        guard reaped else { return -1 }
        // WIFEXITED: (status & 0x7f) == 0, WEXITSTATUS: (status >> 8) & 0xff
        let signalBits = status & 0x7f
        if signalBits == 0 {
            return (status >> 8) & 0xff
        }
        return 128 + signalBits
    }

    private static func failedResult(_ message: String) -> ProcessExecutionResult {
        ProcessExecutionResult(
            exitCode: -1,
            stdout: "",
            stderr: message,
            timedOut: false,
            cancelled: false,
            stdoutTruncated: false,
            stderrTruncated: false)
    }
}
