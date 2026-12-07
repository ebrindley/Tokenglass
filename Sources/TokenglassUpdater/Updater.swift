import CryptoKit
import Foundation
import Security

/// GitHub's releases/latest redirect: HTTPS only, a short timeout, and the
/// redirect is read, never followed.
public enum ReleaseLookup {
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }

    /// The newest release tag ("v0.2.0"), or nil when the lookup failed.
    public static func latestTag(timeout: TimeInterval = 5, repo: String = ReleaseSource.repo) async -> String? {
        guard let url = URL(string: "\(repo)/releases/latest"), url.scheme == "https" else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, response) = try? await session.data(for: URLRequest(url: url), delegate: NoRedirect()),
              let http = response as? HTTPURLResponse, (300..<400).contains(http.statusCode),
              let location = http.value(forHTTPHeaderField: "Location")
        else { return nil }
        return TGVersion.tag(fromRedirect: location, repo: repo)
    }
}

/// Replaces the running app with a release that passed every check, in this order:
/// the SHA-256 in Tokenglass-<V>.zip.sha256 matches the download; the archive
/// unpacks to exactly Tokenglass.app; that app's bundle ID is Tokenglass's and its
/// version is the expected one and newer than the running one; and its code
/// signature satisfies `requirement(teamID:)`. The swapped-in copy is checked again.
public enum SelfUpdate {
    public enum Failure: Error, LocalizedError, Equatable {
        case invalidInput(String)
        case notWritable(String)
        case download(String)
        case checksumMismatch
        case badArchive(String)
        case notNewer
        case signature(String)
        case replace(String)

        public var errorDescription: String? {
            switch self {
            case .invalidInput(let m): "The update could not start: \(m)"
            case .notWritable(let folder):
                "Tokenglass can't update itself because it can't write to \(folder). Move Tokenglass to a folder you can change, or download the update from GitHub."
            case .download(let m): "The update could not be downloaded: \(m)"
            case .checksumMismatch: "The downloaded update does not match its checksum."
            case .badArchive(let m): "The downloaded update is not a valid app: \(m)"
            case .notNewer: "The downloaded update is not newer than this version."
            case .signature(let m): "The downloaded update is not signed by Tokenglass's developer: \(m)"
            case .replace(let m): "The update could not be installed: \(m)"
            }
        }
    }

    /// The archive is a few MB; anything near these numbers is not a release.
    public static let maxDownloadBytes: Int64 = 100 * 1024 * 1024
    public static let maxChecksumBytes: Int64 = 4096

    public struct ExtractionLimits: Sendable, Equatable {
        public var maxBytes: Int64
        public var maxEntries: Int
        public init(maxBytes: Int64, maxEntries: Int) {
            self.maxBytes = maxBytes
            self.maxEntries = maxEntries
        }
        public static let standard = ExtractionLimits(maxBytes: 300 * 1024 * 1024, maxEntries: 5_000)
    }

    public static func assetURL(version: String, suffix: String, repo: String = ReleaseSource.repo) -> URL? {
        guard let v = TGVersion.bare(version) else { return nil }
        return URL(string: "\(repo)/releases/download/v\(v)/\(ReleaseSource.assetPrefix)\(v)\(suffix)")
    }

    public static func zipURL(version: String) -> URL? { assetURL(version: version, suffix: ".zip") }
    public static func checksumURL(version: String) -> URL? { assetURL(version: version, suffix: ".zip.sha256") }

    /// The code requirement a downloaded app must satisfy: a Developer ID certificate for the
    /// team, which only the release workflow can use. Other certificates for the same team, such
    /// as the Apple Development one Xcode creates on any Mac signed into it, do not qualify.
    /// nil unless the Team ID is ten capital letters or digits, so the text cannot carry other syntax.
    public static func requirement(teamID: String = ReleaseSource.teamID, bundleID: String = ReleaseSource.bundleID) -> String? {
        guard teamID.count == 10, teamID.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }),
              !bundleID.isEmpty, bundleID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") })
        else { return nil }
        return "anchor apple generic and identifier \"\(bundleID)\""
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    /// True for a signed release build at `bundle`. Development builds are ad hoc
    /// signed and never update themselves.
    public static func isRelease(_ bundle: URL) -> Bool {
        guard let requirement = requirement() else { return false }
        return (try? verifySignature(of: bundle, requirement: requirement)) != nil
    }

    /// Throws `notWritable` unless the bundle can be replaced without asking for
    /// a password: its folder is writable and it is not running from a
    /// translocated or read-only location.
    public static func checkCanReplace(_ bundle: URL) throws {
        let folder = bundle.deletingLastPathComponent()
        if bundle.path.contains("/AppTranslocation/") { throw Failure.notWritable("a temporary location macOS chose") }
        let values = try? folder.resourceValues(forKeys: [.volumeIsReadOnlyKey])
        if values?.volumeIsReadOnly == true || access(folder.path, W_OK) != 0 || access(bundle.path, W_OK) != 0 {
            throw Failure.notWritable(folder.path)
        }
    }

    /// The hash in `shasum -a 256` output ("<64 hex>  <name>"), lowercased.
    public static func parseChecksum(_ text: String) -> String? {
        guard let first = text.split(whereSeparator: \.isWhitespace).first, first.count == 64,
              first.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { return nil }
        return first.lowercased()
    }

    public static func sha256Hex(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Throws unless `app`'s signature is valid, strictly, and satisfies `requirement`.
    public static func verifySignature(of app: URL, requirement text: String) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw Failure.signature("the app cannot be read")
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else {
            throw Failure.signature("the requirement is invalid")
        }
        let flags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode))
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &error)
        guard status == errSecSuccess else {
            let message = (error?.takeRetainedValue() as Error?)?.localizedDescription ?? "status \(status)"
            throw Failure.signature(message)
        }
    }

    /// Checks an unpacked app: its bundle ID, its version, and that it is newer than `current`.
    public static func validateUnpacked(_ app: URL, expectedVersion: String, current: String,
                                        bundleID: String = ReleaseSource.bundleID) throws {
        let plist = app.appending(path: "Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: plist) as? [String: Any] else { throw Failure.badArchive("no Info.plist") }
        guard info["CFBundleIdentifier"] as? String == bundleID else { throw Failure.badArchive("wrong bundle ID") }
        guard info["CFBundleShortVersionString"] as? String == expectedVersion else { throw Failure.badArchive("wrong version") }
        guard TGVersion.isOlder(current, than: expectedVersion) else { throw Failure.notNewer }
    }

    /// Downloads, verifies and swaps in `version`. The caller relaunches.
    public static func install(version: String, replacing bundle: URL, currentVersion: String) async throws {
        guard let version = TGVersion.bare(version), let zip = zipURL(version: version), let sum = checksumURL(version: version) else {
            throw Failure.invalidInput("the version is not valid")
        }
        try checkCanReplace(bundle)
        let fm = FileManager.default
        // A folder on the same volume as the app, so the final swap is one rename.
        let work: URL
        do {
            work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: bundle, create: true)
        } catch { throw Failure.replace(error.localizedDescription) }
        defer { try? fm.removeItem(at: work) }

        try requireFreeSpace(at: work, bytes: maxDownloadBytes + ExtractionLimits.standard.maxBytes)
        let sumFile = work.appending(path: "checksum.txt")
        try await download(sum, to: sumFile, maxBytes: maxChecksumBytes)
        let archive = work.appending(path: "\(ReleaseSource.assetPrefix)\(version).zip")
        try await download(zip, to: archive, maxBytes: maxDownloadBytes)
        let checksum = String(decoding: (try? Data(contentsOf: sumFile)) ?? Data(), as: UTF8.self)
        try await installDownloaded(archive: archive, checksum: checksum, version: version,
                                    replacing: bundle, currentVersion: currentVersion, work: work)
    }

    /// The checks and the swap, once both files are on disk. `work` is a scratch
    /// folder on the bundle's volume.
    static func installDownloaded(
        archive: URL, checksum: String, version: String, replacing bundle: URL, currentVersion: String, work: URL,
        requirement: String? = requirement(), bundleID: String = ReleaseSource.bundleID,
        limits: ExtractionLimits = .standard
    ) async throws {
        guard let requirement else { throw Failure.invalidInput("the Team ID is not valid") }
        guard let expected = parseChecksum(checksum) else { throw Failure.download("the checksum file is not valid") }
        guard try sha256Hex(of: archive) == expected else { throw Failure.checksumMismatch }

        let fm = FileManager.default
        let unpacked = work.appending(path: "unpacked", directoryHint: .isDirectory)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        try await unpack(archive, into: unpacked, limits: limits)
        // Exactly one item, the app itself, as a real folder rather than a link.
        let names = (try? fm.contentsOfDirectory(atPath: unpacked.path)) ?? []
        guard names == [ReleaseSource.appName] else {
            throw Failure.badArchive("it should hold only \(ReleaseSource.appName)")
        }
        let app = unpacked.appending(path: ReleaseSource.appName, directoryHint: .isDirectory)
        let kind = try? fm.attributesOfItem(atPath: app.path)[.type] as? FileAttributeType
        guard kind == .typeDirectory else { throw Failure.badArchive("\(ReleaseSource.appName) is not a folder") }

        try validateUnpacked(app, expectedVersion: version, current: currentVersion, bundleID: bundleID)
        try verifySignature(of: app, requirement: requirement)

        // The old bundle is put back if the swap or the check of the new one at its
        // final path fails.
        do {
            try BundleSwap.replace(bundle, with: app) { try verifySignature(of: $0, requirement: requirement) }
        } catch { throw Failure.replace(error.localizedDescription) }
    }

    /// Downloads `url` to `file`, stopping as soon as the transfer passes `maxBytes`.
    static func download(_ url: URL, to file: URL, maxBytes: Int64) async throws {
        guard url.scheme == "https" else { throw Failure.download("not an HTTPS address") }
        let delegate = CappedDownload(limit: maxBytes, destination: file)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.start(session.downloadTask(with: request), continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    static func requireFreeSpace(at directory: URL, bytes: Int64) throws {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = values?.volumeAvailableCapacityForImportantUsage, free < bytes {
            throw Failure.download("there is not enough free space")
        }
    }

    /// Total size and entry count under `directory`, counting up to `limits` only.
    static func measure(_ directory: URL, limits: ExtractionLimits) -> (bytes: Int64, entries: Int, over: Bool) {
        var bytes: Int64 = 0
        var entries = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys) else { return (0, 0, false) }
        for case let item as URL in walker {
            entries += 1
            let values = try? item.resourceValues(forKeys: Set(keys))
            bytes += Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
            if bytes > limits.maxBytes || entries > limits.maxEntries { return (bytes, entries, true) }
        }
        return (bytes, entries, false)
    }

    /// Entry count and total uncompressed size from the last line of `zipinfo -t`:
    /// "12 files, 3456 bytes uncompressed, 789 bytes compressed:  77.2%".
    static func parseZipSummary(_ output: String) -> (entries: Int, bytes: Int64)? {
        guard let line = output.split(whereSeparator: \.isNewline).last(where: { $0.contains("bytes uncompressed") }) else { return nil }
        let words = line.split(separator: " ").map(String.init)
        guard let files = words.firstIndex(where: { $0.hasPrefix("file") }), files >= 1, let entries = Int(words[files - 1]),
              let marker = words.firstIndex(of: "bytes"), marker >= 1,
              let bytes = Int64(words[marker - 1].replacingOccurrences(of: ",", with: ""))
        else { return nil }
        return (entries, bytes)
    }

    /// Reads the ZIP's central directory (nothing is extracted) and refuses an
    /// archive whose entry count or uncompressed size is over `limits`.
    static func preflight(_ archive: URL, limits: ExtractionLimits) async throws {
        let result = await ArchiveTool.run("/usr/bin/zipinfo", ["-t", archive.path], timeout: 30)
        guard result.status == 0, let summary = parseZipSummary(result.output) else {
            throw Failure.badArchive("its contents could not be read")
        }
        guard summary.entries <= limits.maxEntries, summary.bytes <= limits.maxBytes else {
            throw Failure.badArchive("it is too large when unpacked")
        }
    }

    /// Expands `archive` into `directory` after checking its central directory;
    /// the folder is watched while ditto runs, in case the directory understates
    /// what the archive holds.
    static func unpack(_ archive: URL, into directory: URL, limits: ExtractionLimits = .standard) async throws {
        try await preflight(archive, limits: limits)
        let tooBig = Failure.badArchive("it is too large when unpacked")
        let ok = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                await ArchiveTool.run("/usr/bin/ditto", ["-x", "-k", archive.path, directory.path], timeout: 300).status == 0
            }
            group.addTask {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                    if measure(directory, limits: limits).over { throw tooBig }
                }
                return true
            }
            let first = try await group.next() ?? false
            group.cancelAll()
            return first
        }
        guard ok else { throw Failure.badArchive("it could not be unpacked") }
        guard !measure(directory, limits: limits).over else { throw tooBig }
    }
}

/// Runs zipinfo and ditto with nothing inherited from the environment, so variables
/// such as ZIPINFO cannot change what they do.
enum ArchiveTool {
    struct Result: Sendable { var status: Int32; var output: String }

    /// Cancelling the calling task stops the tool, so a caller that gives up on ditto does not
    /// leave it writing.
    static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval) async -> Result {
        let control = Control()
        return await withTaskCancellationHandler {
            await run(control, tool, arguments, timeout: timeout)
        } onCancel: {
            control.cancel()
        }
    }

    /// Starts and stops the tool under one lock, so a cancellation that arrives before the
    /// launch is not lost.
    private final class Control: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var cancelled = false

        func start() throws {
            try lock.withLock {
                if cancelled { throw CancellationError() }
                try process.run()
            }
        }

        func cancel() {
            lock.withLock { cancelled = true }
            stop()
        }

        /// SIGTERM, then SIGKILL if the tool is still running two seconds later.
        func stop() {
            lock.withLock {
                guard process.isRunning else { return }
                process.terminate()
                let pid = process.processIdentifier
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in
                    if process.isRunning { kill(pid, SIGKILL) }
                }
            }
        }
    }

    private static func run(_ control: Control, _ tool: String, _ arguments: [String], timeout: TimeInterval) async -> Result {
        await withCheckedContinuation { continuation in
            let process = control.process
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            process.standardInput = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            let output = OutputBox()
            let reader = DispatchGroup()
            reader.enter()
            DispatchQueue.global().async {
                output.set(pipe.fileHandleForReading.readDataToEndOfFile())
                reader.leave()
            }
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler { control.stop() }
            process.terminationHandler = { finished in
                timer.cancel()
                _ = reader.wait(timeout: .now() + 2)
                continuation.resume(returning: Result(status: finished.terminationStatus, output: output.text))
            }
            // A dispatch source must not be released while suspended, so it runs from here on.
            timer.resume()
            do {
                try control.start()
            } catch {
                timer.cancel()
                try? pipe.fileHandleForWriting.close()
                continuation.resume(returning: Result(status: -1, output: ""))
            }
        }
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ value: Data) { lock.lock(); data = value.prefix(1 << 20); lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
    }
}

/// URLSession download delegate that enforces a byte cap while the transfer runs
/// and refuses redirects away from HTTPS.
private final class CappedDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let limit: Int64
    private let destination: URL
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: SelfUpdate.Failure?
    private var task: URLSessionDownloadTask?

    init(limit: Int64, destination: URL) {
        self.limit = limit
        self.destination = destination
    }

    func start(_ task: URLSessionDownloadTask, _ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        self.task = task
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    func cancel() { fail(.download("it was cancelled")) }

    private func fail(_ failure: SelfUpdate.Failure) {
        lock.lock()
        if self.failure == nil { self.failure = failure }
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    private func statusFailure(_ response: URLResponse?) -> SelfUpdate.Failure? {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            return .download("the server answered with an error")
        }
        return nil
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        if let problem = statusFailure(downloadTask.response) { fail(problem); return }
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit { fail(.download("the file is too large")) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let problem = statusFailure(downloadTask.response) { fail(problem); return }
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? 0
        guard size <= limit else { fail(.download("the file is too large")); return }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            fail(.download(error.localizedDescription))
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if request.url?.scheme == "https" {
            completionHandler(request)
        } else {
            completionHandler(nil)
            fail(.download("it was redirected away from HTTPS"))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let failure = self.failure
        lock.unlock()
        if let failure { continuation?.resume(throwing: failure) }
        else if let error { continuation?.resume(throwing: SelfUpdate.Failure.download(error.localizedDescription)) }
        else { continuation?.resume() }
    }
}
