import Foundation
import Security

/// Reads a password item that another tool (Claude Code, Cursor's CLI) keeps in the login keychain.
enum KeychainItem {
    /// Those tools store their items with `/usr/bin/security`, so each item's access list trusts
    /// that tool and reading through it needs no prompt. Reading with the Security framework
    /// instead makes Tokenglass a new app on the access list, which macOS must ask about; that
    /// path is kept for the "Allow access" button, for items created some other way.
    static func read(service: String, interactive: Bool, missingFix: String) -> Result<Data, ProviderError> {
        if !interactive { return readWithSecurityTool(service: service, missingFix: missingFix) }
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
            guard let data = item as? Data else { return .failure(.signedOut(fix: missingFix)) }
            return .success(data)
        case errSecItemNotFound: return .failure(.signedOut(fix: missingFix))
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
    static func readWithSecurityTool(service: String, missingFix: String, timeout: TimeInterval = 5) -> Result<Data, ProviderError> {
        let result = ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/security"),
            arguments: ["find-generic-password", "-s", service, "-w"],
            timeout: timeout
        )
        switch result?.status {
        case 0: return .success(result!.output)
        case 44: return .failure(.signedOut(fix: missingFix))
        default: return .failure(.keychainNeedsAccess)
        }
    }
}

/// Runs a short command and collects its standard output, ending it after `timeout`.
enum ProcessRunner {
    struct Result {
        var status: Int32
        var output: Data
    }

    static func run(executable: URL, arguments: [String], environment: [String: String]? = nil, timeout: TimeInterval) -> Result? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }

        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { if process.isRunning { process.terminate() } }
        timer.resume()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        done.wait()
        timer.cancel()
        return Result(status: process.terminationStatus, output: data)
    }

    /// Runs off the caller's thread, for use from async code.
    static func runAsync(executable: URL, arguments: [String], environment: [String: String]? = nil, timeout: TimeInterval) async -> Result? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: run(executable: executable, arguments: arguments, environment: environment, timeout: timeout))
            }
        }
    }
}
