import Foundation

/// Minimal newline-delimited JSON-RPC exchange with a child process: write the requests,
/// collect responses for the awaited ids, then terminate the child.
enum JSONLineRPC {
    enum RPCError: Error { case launchFailed, timedOut, closedEarly }

    static func run(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        requests: [String],
        awaiting ids: Set<Int>,
        timeout: Duration
    ) async throws -> [Int: Data] {
        try await withProcess(executable: executable, arguments: arguments, environment: environment, timeout: timeout) {
            input, reader, deadline in
            try await readLines(input: input, reader: reader, deadline: deadline, requests: requests, awaiting: ids)
        }
    }

    /// Both protocols need a deadline even if a descendant holds the server's output pipe open.
    static func withProcess<T: Sendable>(
        executable: URL, arguments: [String], environment: [String: String],
        currentDirectory: URL? = nil, timeout: Duration,
        shutdownGrace: (after: Duration, delay: TimeInterval)? = nil,
        exchange: (FileHandle, FileHandle, ContinuousClock.Instant) async throws -> T
    ) async throws -> T {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        do { try process.run() } catch { throw RPCError.launchFailed }
        let started = ContinuousClock.now
        defer {
            // Some servers can finish background work after a slow reply. Hold stdin open
            // without extending the caller's deadline. EOF would also shut down the server.
            if let grace = shutdownGrace, process.isRunning,
               Task.isCancelled || started.duration(to: .now) >= min(grace.after, timeout) {
                nonisolated(unsafe) let child = process
                nonisolated(unsafe) let pipe = stdin
                DispatchQueue.global().asyncAfter(deadline: .now() + grace.delay) { stop(child, pipe) }
            } else {
                stop(process, stdin)
            }
        }

        // A child that exits before reading would otherwise raise SIGPIPE and end Tokenglass.
        // Set on this pipe only: ignoring SIGPIPE process-wide would pass on to the child.
        let input = stdin.fileHandleForWriting
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        let reader = stdout.fileHandleForReading
        for fd in [input.fileDescriptor, reader.fileDescriptor] {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw RPCError.launchFailed }
        }

        return try await exchange(input, reader, started.advanced(by: timeout))
    }

    static func readLines(input: FileHandle, reader: FileHandle, deadline: ContinuousClock.Instant,
                          requests: [String], awaiting ids: Set<Int>) async throws -> [Int: Data] {
        let payload = Data((requests.joined(separator: "\n") + "\n").utf8)
        var sent = 0
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var pending = Data()
        var found: [Int: Data] = [:]
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if sent < payload.count {
                let count = payload.withUnsafeBytes { bytes in
                    write(input.fileDescriptor, bytes.baseAddress!.advanced(by: sent), bytes.count - sent)
                }
                if count > 0 { sent += count }
                else if errno != EAGAIN && errno != EINTR { throw RPCError.closedEarly }
            }
            let count = read(reader.fileDescriptor, &buffer, buffer.count)
            if count < 0 {
                guard errno == EAGAIN || errno == EINTR else { throw RPCError.closedEarly }
                try await Task.sleep(for: .milliseconds(10))
                continue
            }
            if count > 0 { pending.append(contentsOf: buffer.prefix(count)) }
            else { pending.append(0x0A) }
            while let end = pending.firstIndex(of: 0x0A) {
                let data = Data(pending[..<end])
                pending.removeSubrange(...end)
                // A server can issue its own request with the same ID as a pending reply.
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["method"] == nil,
                      let id = object["id"] as? Int, ids.contains(id) else { continue }
                found[id] = data
                if found.count == ids.count { return found }
            }
            if count == 0 { throw RPCError.closedEarly }
        }
        throw RPCError.timedOut
    }

    /// How long the child has to exit after SIGTERM before it is killed.
    static let killDelay: TimeInterval = 2

    /// A server ignoring the closed input and SIGTERM must not outlive the refresh indefinitely.
    private static func stop(_ process: Process, _ stdin: Pipe) {
        try? stdin.fileHandleForWriting.close()
        guard process.isRunning else { return }
        process.terminate()
        nonisolated(unsafe) let child = process
        DispatchQueue.global().asyncAfter(deadline: .now() + killDelay) {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
    }

    /// The `result` member of a response, re-encoded for a typed decoder.
    static func result(_ response: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
              let result = object["result"], !(result is NSNull) else { return nil }
        return try? JSONSerialization.data(withJSONObject: result)
    }

    static func errorMessage(_ response: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
              let error = object["error"] as? [String: Any] else { return nil }
        return (error["message"] as? String) ?? "Request failed"
    }
}
