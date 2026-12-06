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

        let payload = requests.joined(separator: "\n") + "\n"
        stdin.fileHandleForWriting.write(Data(payload.utf8))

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

    private static func stop(_ process: Process, _ stdin: Pipe) {
        try? stdin.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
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
