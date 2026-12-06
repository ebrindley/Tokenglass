import Foundation
import Security

/// Reads a password item that another tool (Claude Code, Cursor's CLI) keeps in the login keychain.
enum KeychainItem {
    /// Those tools store their items with `/usr/bin/security`, so each item's access list trusts
    /// that tool and reading through it needs no prompt. Reading with the Security framework
    /// instead makes Tokenglass a new app on the access list, which macOS must ask about; that
    /// path is kept for the "Allow access" button, for items created some other way.
    static func read(service: String, interactive: Bool, provider: ProviderID) -> Result<Data, ProviderError> {
        if !interactive { return readWithSecurityTool(service: service, provider: provider) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = copyMatching(query as CFDictionary, &item, interactive: interactive)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return .failure(.signedOut(for: provider)) }
            return .success(data)
        case errSecItemNotFound: return .failure(.signedOut(for: provider))
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled: return .failure(.keychainNeedsAccess)
        default: return .failure(.failed("Keychain error \(status)"))
        }
    }

    private static let keychainLock = NSLock()

    /// The login keychain ignores kSecUseAuthenticationUI, so the process-wide interaction flag
    /// is the only way to keep a read from prompting. Reads are serialized and the flag restored.
    static func copyMatching(_ query: CFDictionary, _ item: inout CFTypeRef?, interactive: Bool) -> OSStatus {
        keychainLock.lock()
        defer { keychainLock.unlock() }
        var previous: DarwinBoolean = true
        SecKeychainGetUserInteractionAllowed(&previous)
        SecKeychainSetUserInteractionAllowed(interactive)
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return SecItemCopyMatching(query, &item)
    }

    /// Exit status 44 is the tool's "item not found". The timeout ends the read if macOS shows
    /// a prompt anyway, so a background refresh never waits on one.
    static func readWithSecurityTool(service: String, provider: ProviderID, timeout: TimeInterval = 5) -> Result<Data, ProviderError> {
        let result = ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/security"),
            arguments: ["find-generic-password", "-s", service, "-w"],
            timeout: timeout
        )
        switch result?.status {
        case 0: return .success(result!.output)
        case 44: return .failure(.signedOut(for: provider))
        default: return .failure(.keychainNeedsAccess)
        }
    }
}

/// Runs a short command and collects its standard output, ending it after `timeout`.
///
/// The child leads its own process group, so a timeout reaches whatever it spawned: SIGTERM to
/// the group, then SIGKILL two seconds later. The read is capped and never waits on a pipe that a
/// leftover descendant still holds open once the child itself is gone.
enum ProcessRunner {
    struct Result {
        var status: Int32
        var output: Data
        var timedOut = false
    }

    static let killDelay: TimeInterval = 2
    /// How long output may still arrive after the child has been reaped.
    static let drainGrace: TimeInterval = 0.25

    static func run(executable: URL, arguments: [String], environment: [String: String]? = nil,
                    currentDirectory: URL? = nil, timeout: TimeInterval, maxOutput: Int = 1 << 20) -> Result? {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return nil }
        let (readFD, writeFD) = (fds[0], fds[1])
        // Close-on-exec keeps a concurrent spawn elsewhere in the process from inheriting the pipe.
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(readFD, F_SETFL, fcntl(readFD, F_GETFL) | O_NONBLOCK)

        guard let pid = spawn(executable: executable, arguments: arguments, environment: environment,
                              currentDirectory: currentDirectory, stdoutFD: writeFD) else {
            close(readFD); close(writeFD)
            return nil
        }
        close(writeFD)

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var reachedEOF = false
        var status: Int32?
        var reapedAt = Date.distantFuture
        var termSentAt: Date?
        var killSent = false
        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false

        while true {
            if reachedEOF {
                usleep(20_000)
            } else {
                var pollFD = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                if poll(&pollFD, 1, 50) > 0 {
                    let count = read(readFD, &buffer, buffer.count)
                    if count > 0 {
                        // Past the cap the bytes are still drained so the child never blocks on a full pipe.
                        if output.count < maxOutput { output.append(contentsOf: buffer[0..<min(count, maxOutput - output.count)]) }
                    } else if count == 0 {
                        reachedEOF = true
                    }
                }
            }

            let now = Date()
            if status == nil {
                var raw: Int32 = 0
                if waitpid(pid, &raw, WNOHANG) == pid {
                    status = decode(raw)
                    reapedAt = now
                }
            }
            if status != nil, reachedEOF || now >= reapedAt.addingTimeInterval(drainGrace) { break }

            if status == nil {
                if now >= deadline, termSentAt == nil {
                    timedOut = true
                    killpg(pid, SIGTERM)
                    termSentAt = now
                } else if let sent = termSentAt, now >= sent.addingTimeInterval(killDelay) {
                    if !killSent {
                        killpg(pid, SIGKILL)
                        killSent = true
                        termSentAt = now
                    } else {
                        // SIGKILL did not reap the child within a second; give up on it.
                        status = 128 + SIGKILL
                        break
                    }
                }
            }
        }
        close(readFD)
        return Result(status: status ?? -1, output: output, timedOut: timedOut)
    }

    private static func decode(_ raw: Int32) -> Int32 {
        let signal = raw & 0x7F
        return signal == 0 ? (raw >> 8) & 0xFF : 128 + signal
    }

    private static func spawn(executable: URL, arguments: [String], environment: [String: String]?,
                              currentDirectory: URL?, stdoutFD: Int32) -> pid_t? {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdoutFD, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        if let currentDirectory {
            guard posix_spawn_file_actions_addchdir_np(&actions, currentDirectory.path) == 0 else { return nil }
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t(), none = sigset_t()
        sigfillset(&defaults)
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setpgroup(&attributes, 0)
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))

        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let env = (environment ?? ProcessInfo.processInfo.environment).map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in argv + env { free(pointer) } }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable.path, &actions, &attributes, argv, env)
        return result == 0 ? pid : nil
    }

    /// Runs off the caller's thread, for use from async code.
    static func runAsync(executable: URL, arguments: [String], environment: [String: String]? = nil,
                         currentDirectory: URL? = nil, timeout: TimeInterval) async -> Result? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: run(executable: executable, arguments: arguments, environment: environment,
                                                   currentDirectory: currentDirectory, timeout: timeout))
            }
        }
    }
}
