import Foundation
import Testing
@testable import TokenglassKit

@Suite struct ProcessRunnerTests {
    func sh(_ script: String, timeout: TimeInterval, directory: URL? = nil) async -> (result: ProcessRunner.Result?, seconds: TimeInterval) {
        let start = Date()
        let result = await ProcessRunner.runAsync(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                                  currentDirectory: directory, timeout: timeout)
        return (result, Date().timeIntervalSince(start))
    }

    @Test func collectsOutputAndStatus() async {
        let (result, _) = await sh("printf hello; exit 3", timeout: 5)
        #expect(result?.status == 3)
        #expect(result.map { String(decoding: $0.output, as: UTF8.self) } == "hello")
        #expect(result?.timedOut == false)
    }

    @Test func outputPastTheCapIsMarkedCutOff() async {
        let script = "head -c 3000 /dev/zero"
        let capped = ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], timeout: 5, maxOutput: 1000)
        #expect(capped?.output.count == 1000)
        #expect(capped?.truncated == true)
        let (short, _) = await sh("printf hello", timeout: 5)
        #expect(short?.truncated == false)
    }

    @Test func runsInTheGivenDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (result, _) = await sh("pwd -P", timeout: 5, directory: directory)
        let printed = result.map { String(decoding: $0.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        // /var and /private/var are the same place, so compare the unique folder name.
        #expect(printed?.hasSuffix(directory.lastPathComponent) == true)
    }

    @Test func sleepingChildIsEndedAtTimeout() async {
        let (result, seconds) = await sh("sleep 30", timeout: 1)
        #expect(result?.timedOut == true)
        #expect(seconds < 4)
    }

    @Test func childIgnoringTermIsKilled() async {
        let (result, seconds) = await sh("trap '' TERM; sleep 30", timeout: 1)
        #expect(result?.timedOut == true)
        #expect(seconds < 4)
    }

    @Test func helperIgnoringTermIsKilledEvenAfterTheLeaderDied() async throws {
        // The leader dies on SIGTERM; the helper (and its sleep) ignores it and is only reachable through the group.
        let (result, seconds) = await sh("(trap '' TERM; exec sleep 30) & echo $!; wait", timeout: 1)
        #expect(result?.timedOut == true)
        #expect(seconds < 6)
        let helper = try #require(result.flatMap { Int32(String(decoding: $0.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) })
        // A killed process may linger as a zombie until its parent reaps it.
        var gone = false
        for _ in 0..<50 where !gone {
            gone = kill(helper, 0) != 0 && errno == ESRCH
            if !gone { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(gone)
    }

    @Test func descendantHoldingStdoutDoesNotBlock() async {
        let (result, seconds) = await sh("sleep 30 & echo hi", timeout: 5)
        #expect(result.map { String(decoding: $0.output, as: UTF8.self) } == "hi\n")
        #expect(result?.timedOut == false)
        #expect(seconds < 3)
    }

    @Test func outputIsCapped() async {
        let (result, seconds) = await sh("head -c 3000000 /dev/zero", timeout: 10)
        #expect(result?.output.count == 1 << 20)
        #expect(result?.status == 0)
        #expect(seconds < 5)
    }

    @Test func missingExecutableIsNil() {
        let result = ProcessRunner.run(executable: URL(fileURLWithPath: "/nonexistent/tool"), arguments: [], timeout: 1)
        #expect(result == nil)
    }
}

@Suite struct JSONLineRPCTests {
    func rpc(_ script: String, payloadBytes: Int = 10, timeout: Duration) async -> (Error?, TimeInterval) {
        let start = Date()
        do {
            _ = try await JSONLineRPC.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                          environment: [:], requests: [String(repeating: "x", count: payloadBytes)],
                                          awaiting: [1], timeout: timeout)
            return (nil, Date().timeIntervalSince(start))
        } catch {
            return (error, Date().timeIntervalSince(start))
        }
    }

    @Test func aChildThatExitsWithoutReadingIsAnErrorNotACrash() async {
        // More than a pipe buffer, so the write meets a closed pipe.
        let (error, _) = await rpc("exit 0", payloadBytes: 1 << 20, timeout: .seconds(5))
        #expect(error != nil)
    }

    @Test func helperHoldingOutputDoesNotExtendTheDeadline() async {
        let (error, seconds) = await rpc("read line; sleep 4 & exit 0", timeout: .milliseconds(200))
        #expect(error != nil)
        #expect(seconds < 2)
    }

    @Test func readsPartialAndMultipleReplies() async throws {
        let script = #"read line; printf '{"id":'; sleep 0.05; printf '1}\n{"id":2}\n'"#
        let results = try await JSONLineRPC.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                                arguments: ["-c", script], environment: [:],
                                                requests: ["query"], awaiting: [1, 2], timeout: .seconds(3))
        #expect(Set(results.keys) == [1, 2])
    }

    @Test func aChildIgnoringSIGTERMIsKilled() async {
        // The ignored SIGTERM carries over exec, so sleep itself is the child that must be killed.
        let (error, seconds) = await rpc("trap '' TERM; exec sleep 30", timeout: .milliseconds(300))
        #expect(error != nil)
        #expect(seconds < 10, "ended by SIGKILL, not by sleep running out")
    }
}
