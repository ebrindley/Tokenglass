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
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        do { try process.run() } catch { throw RPCError.launchFailed }
        defer { stop(process, stdin) }

        // A child that exits before reading would otherwise raise SIGPIPE and end Tokenglass.
        // Set on this pipe only: ignoring SIGPIPE process-wide would pass on to the child.
        let input = stdin.fileHandleForWriting
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        let payload = requests.joined(separator: "\n") + "\n"
        do { try input.write(contentsOf: Data(payload.utf8)) } catch { throw RPCError.closedEarly }

        let reader = stdout.fileHandleForReading
        return try await withThrowingTaskGroup(of: [Int: Data].self) { group in
            group.addTask {
                var found: [Int: Data] = [:]
                for try await line in reader.bytes.lines {
                    let data = Data(line.utf8)
                    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let id = object["id"] as? Int, ids.contains(id) else { continue }
                    found[id] = data
                    if found.count == ids.count { return found }
                }
                throw RPCError.closedEarly
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw RPCError.timedOut
            }
            // Stop the child before leaving the group: its exit closes stdout, which ends the
            // reader task that the group otherwise waits for.
            do {
                guard let first = try await group.next() else { throw RPCError.closedEarly }
                stop(process, stdin)
                group.cancelAll()
                return first
            } catch {
                stop(process, stdin)
                group.cancelAll()
                throw error
            }
        }
    }

    /// How long the child has to exit after SIGTERM before it is killed.
    static let killDelay: TimeInterval = 2

    /// SIGTERM, then SIGKILL if the child is still running: one that ignores SIGTERM would keep
    /// stdout open, and the reader, and so the refresh, would never finish.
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
