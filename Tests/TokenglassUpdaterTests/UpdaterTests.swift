import Foundation
import Testing
@testable import TokenglassUpdater

@Suite struct VersionTests {
    @Test func comparesNumerically() {
        #expect(TGVersion.isOlder("0.9.0", than: "0.10.0"))
        #expect(TGVersion.isOlder("v1.0", than: "1.0.1"))
        #expect(!TGVersion.isOlder("1.0.0", than: "1.0"))
        #expect(!TGVersion.isOlder("2.0.0", than: "1.9.9"))
        #expect(!TGVersion.isOlder("1.0.0", than: "1.0.0-beta"))
        #expect(TGVersion.bare("v0.2.0") == "0.2.0")
        #expect(TGVersion.bare("0.2") == "0.2")
        #expect(TGVersion.bare("1..2") == nil)
    }

    @Test func tagFromTheReleasesRedirect() {
        let base = "https://github.com/ebrindley/Tokenglass/releases/tag/"
        #expect(TGVersion.tag(fromRedirect: base + "v0.2.0") == "v0.2.0")
        // Not HTTPS, another repository, or not a release tag.
        #expect(TGVersion.tag(fromRedirect: "http://github.com/ebrindley/Tokenglass/releases/tag/v0.2.0") == nil)
        #expect(TGVersion.tag(fromRedirect: "https://github.com/someone/Tokenglass/releases/tag/v0.2.0") == nil)
        #expect(TGVersion.tag(fromRedirect: "https://github.com/ebrindley/Tokenglass/releases") == nil)
        #expect(TGVersion.tag(fromRedirect: base + "0.2.0") == nil)
        #expect(TGVersion.tag(fromRedirect: base + "v0.2.0-rc1") == nil)
        #expect(TGVersion.tag(fromRedirect: base + "v0.2.0/../../x") == nil)
        #expect(TGVersion.tag(fromRedirect: base + "v0.2.0?x=1") == nil)
        #expect(TGVersion.tag(fromRedirect: base) == nil)
        #expect(TGVersion.tag(fromRedirect: "") == nil)
        #expect(TGVersion.tag(fromRedirect: base + "v0.2.0", repo: "http://github.com/ebrindley/Tokenglass") == nil)
    }

    @Test func lookupRefusesAPlainHTTPRepository() async {
        #expect(await ReleaseLookup.latestTag(timeout: 1, repo: "http://github.com/ebrindley/Tokenglass") == nil)
    }
}

@Suite struct SelfUpdateTests {
    @Test func requirementStringIsExact() {
        #expect(SelfUpdate.requirement()
            == #"anchor apple generic and identifier "com.ebrindley.Tokenglass""#
            + #" and certificate 1[field.1.2.840.113635.100.6.2.6] exists"#
            + #" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
            + #" and certificate leaf[subject.OU] = "8W35935J3G""#)
    }

    @Test func requirementRejectsAnythingButATeamID() {
        #expect(SelfUpdate.requirement(teamID: "") == nil)
        #expect(SelfUpdate.requirement(teamID: "abcde12345") == nil)
        #expect(SelfUpdate.requirement(teamID: "ABCDE1234") == nil)
        #expect(SelfUpdate.requirement(teamID: "ABCDE123456") == nil)
        #expect(SelfUpdate.requirement(teamID: #"ABCDE1234" or anchor apple"#) == nil)
        #expect(SelfUpdate.requirement(teamID: "ABCDE1234\n") == nil)
        #expect(SelfUpdate.requirement(bundleID: #"x" or anchor apple"#) == nil)
    }

    @Test func assetURLs() {
        #expect(SelfUpdate.zipURL(version: "0.2.0")?.absoluteString
            == "https://github.com/ebrindley/Tokenglass/releases/download/v0.2.0/Tokenglass-0.2.0.zip")
        #expect(SelfUpdate.checksumURL(version: "v0.2.1")?.absoluteString
            == "https://github.com/ebrindley/Tokenglass/releases/download/v0.2.1/Tokenglass-0.2.1.zip.sha256")
        #expect(SelfUpdate.zipURL(version: "1.0/../../x") == nil)
        #expect(SelfUpdate.zipURL(version: "1.0-rc1") == nil)
        #expect(SelfUpdate.zipURL(version: "") == nil)
    }

    @Test func checksumParsing() {
        let hash = String(repeating: "ab", count: 32)
        #expect(SelfUpdate.parseChecksum("\(hash)  Tokenglass-1.0.0.zip\n") == hash)
        #expect(SelfUpdate.parseChecksum(hash.uppercased()) == hash)
        #expect(SelfUpdate.parseChecksum("") == nil)
        #expect(SelfUpdate.parseChecksum("zz" + hash.dropFirst(2)) == nil)
        #expect(SelfUpdate.parseChecksum(String(hash.dropFirst(2))) == nil)
        #expect(SelfUpdate.parseChecksum("<html>not found</html>") == nil)
    }

    @Test func sha256OfAFile() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "tg-sha-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("abc".utf8).write(to: file)
        #expect(try SelfUpdate.sha256Hex(of: file) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func unpackedAppChecks() throws {
        let root = Fixture.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appending(path: "Tokenglass.app")
        try Fixture.makeApp(at: app, version: "2.0.0", sign: false)
        try SelfUpdate.validateUnpacked(app, expectedVersion: "2.0.0", current: "1.0.0")
        #expect(throws: SelfUpdate.Failure.notNewer) { try SelfUpdate.validateUnpacked(app, expectedVersion: "2.0.0", current: "2.0.0") }
        #expect(throws: SelfUpdate.Failure.notNewer) { try SelfUpdate.validateUnpacked(app, expectedVersion: "2.0.0", current: "3.0.0") }
        #expect(throws: SelfUpdate.Failure.badArchive("wrong version")) {
            try SelfUpdate.validateUnpacked(app, expectedVersion: "2.0.1", current: "1.0.0")
        }
        try Fixture.makeApp(at: app, id: "com.example.other", version: "2.0.0", sign: false)
        #expect(throws: SelfUpdate.Failure.badArchive("wrong bundle ID")) {
            try SelfUpdate.validateUnpacked(app, expectedVersion: "2.0.0", current: "1.0.0")
        }
    }

    @Test func aDifferentTeamFailsTheSignatureCheck() throws {
        // Calculator is Apple-signed with this identifier, so only the Team ID clause can fail.
        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        try SelfUpdate.verifySignature(of: calculator, requirement: #"anchor apple generic and identifier "com.apple.calculator""#)
        let requirement = try #require(SelfUpdate.requirement(teamID: "ABCDE12345", bundleID: "com.apple.calculator"))
        #expect(throws: SelfUpdate.Failure.self) { try SelfUpdate.verifySignature(of: calculator, requirement: requirement) }
    }

    @Test func anAdHocAppFailsTheSignatureCheck() throws {
        let root = Fixture.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appending(path: "Tokenglass.app")
        try Fixture.makeApp(at: app, version: "1.0.0", sign: true)
        #expect(!SelfUpdate.isRelease(app))
        #expect(throws: SelfUpdate.Failure.self) { try SelfUpdate.verifySignature(of: app, requirement: SelfUpdate.requirement()!) }
    }

    @Test func aFolderThatCannotBeWrittenIsRefusedUpFront() throws {
        let root = Fixture.root()
        let folder = root.appending(path: "Applications")
        let app = folder.appending(path: "Tokenglass.app")
        try Fixture.makeApp(at: app, version: "1.0.0", sign: false)
        try SelfUpdate.checkCanReplace(app)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: root)
        }
        #expect(throws: SelfUpdate.Failure.notWritable(folder.path)) { try SelfUpdate.checkCanReplace(app) }
        let translocated = URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/y/d/Tokenglass.app")
        #expect(throws: SelfUpdate.Failure.self) { try SelfUpdate.checkCanReplace(translocated) }
    }

    @Test func installRefusesAnInvalidVersion() async {
        await #expect(throws: SelfUpdate.Failure.invalidInput("the version is not valid")) {
            try await SelfUpdate.install(version: "x", replacing: URL(fileURLWithPath: "/tmp/Tokenglass.app"), currentVersion: "1.0.0")
        }
    }

    @Test func downloadsAreOverHTTPSOnly() async {
        let file = FileManager.default.temporaryDirectory.appending(path: "tg-dl-\(UUID().uuidString)")
        await #expect(throws: SelfUpdate.Failure.download("not an HTTPS address")) {
            try await SelfUpdate.download(URL(string: "http://example.com/x")!, to: file, maxBytes: 10)
        }
    }
}

/// The full local pipeline: checksum, archive contents, bundle, signature, swap.
/// The installed copy must be untouched whenever a check fails.
@Suite struct InstallDownloadedTests {
    private func run(_ archive: URL, checksum: String? = nil, in root: URL) async throws {
        let installed = root.appending(path: "Applications/Tokenglass.app")
        let work = root.appending(path: "work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let sum = try checksum ?? SelfUpdate.sha256Hex(of: archive) + "  \(archive.lastPathComponent)\n"
        try await SelfUpdate.installDownloaded(archive: archive, checksum: sum, version: "2.0.0", replacing: installed,
                                               currentVersion: "1.0.0", work: work)
    }

    private func installedIsUntouched(_ root: URL) -> Bool {
        let plist = root.appending(path: "Applications/Tokenglass.app/Contents/Info.plist")
        return (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String) == "1.0.0"
    }

    private func setUp() throws -> URL {
        let root = Fixture.root()
        try Fixture.makeApp(at: root.appending(path: "Applications/Tokenglass.app"), version: "1.0.0", sign: false)
        return root
    }

    @Test func checksumMismatch() async throws {
        let root = try setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try await Fixture.zip(root: root, apps: [("Tokenglass.app", Fixture.bundleID)])
        await #expect(throws: SelfUpdate.Failure.checksumMismatch) {
            try await run(archive, checksum: String(repeating: "0", count: 64), in: root)
        }
        await #expect(throws: SelfUpdate.Failure.download("the checksum file is not valid")) {
            try await run(archive, checksum: "Not Found", in: root)
        }
        #expect(installedIsUntouched(root))
    }

    @Test func anArchiveHoldingSomethingElse() async throws {
        let root = try setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = try await Fixture.zip(root: root, apps: [("Other.app", Fixture.bundleID)])
        await #expect(throws: SelfUpdate.Failure.badArchive("it should hold only Tokenglass.app")) { try await run(other, in: root) }
        let extra = try await Fixture.zip(root: root, apps: [("Tokenglass.app", Fixture.bundleID), ("Helper.app", Fixture.bundleID)])
        await #expect(throws: SelfUpdate.Failure.badArchive("it should hold only Tokenglass.app")) { try await run(extra, in: root) }
        #expect(installedIsUntouched(root))
    }

    @Test func aWrongBundleID() async throws {
        let root = try setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try await Fixture.zip(root: root, apps: [("Tokenglass.app", "com.example.other")])
        await #expect(throws: SelfUpdate.Failure.badArchive("wrong bundle ID")) { try await run(archive, in: root) }
        #expect(installedIsUntouched(root))
    }

    @Test func anAppWithoutTheDevelopersSignatureIsRefused() async throws {
        let root = try setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        // Passes every earlier check, so the signature is what stops it.
        let archive = try await Fixture.zip(root: root, apps: [("Tokenglass.app", Fixture.bundleID)], sign: true)
        do {
            try await run(archive, in: root)
            Issue.record("an ad hoc signed update was installed")
        } catch let failure as SelfUpdate.Failure {
            guard case .signature = failure else { Issue.record("expected a signature failure, got \(failure)"); return }
        }
        #expect(installedIsUntouched(root))
    }
}

@Suite struct ArchiveTests {
    @Test func zipSummaryParsing() {
        #expect(SelfUpdate.parseZipSummary("12 files, 3456 bytes uncompressed, 789 bytes compressed:  77.2%\n")?.entries == 12)
        #expect(SelfUpdate.parseZipSummary("1 file, 10 bytes uncompressed, 9 bytes compressed:  10.0%")?.bytes == 10)
        #expect(SelfUpdate.parseZipSummary("2 files, 1,000 bytes uncompressed, 9 bytes compressed:  10.0%")?.bytes == 1000)
        #expect(SelfUpdate.parseZipSummary("not a summary") == nil)
    }

    @Test func unpackEnforcesTheLimits() async throws {
        let root = Fixture.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let content = root.appending(path: "content")
        try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
        for i in 0..<30 { try Data(repeating: 0x41, count: 10).write(to: content.appending(path: "f\(i)")) }
        let archive = root.appending(path: "a.zip")
        #expect(await ArchiveTool.run("/usr/bin/ditto", ["-c", "-k", content.path, archive.path], timeout: 30).status == 0)

        let out = root.appending(path: "out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        await #expect(throws: SelfUpdate.Failure.badArchive("it is too large when unpacked")) {
            try await SelfUpdate.unpack(archive, into: out, limits: .init(maxBytes: 1_000_000, maxEntries: 10))
        }
        await #expect(throws: SelfUpdate.Failure.badArchive("it is too large when unpacked")) {
            try await SelfUpdate.unpack(archive, into: out, limits: .init(maxBytes: 100, maxEntries: 100))
        }
        // Refused from the central directory alone: nothing was written.
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
        try await SelfUpdate.unpack(archive, into: out, limits: .init(maxBytes: 1_000_000, maxEntries: 100))
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).count == 30)
        await #expect(throws: SelfUpdate.Failure.badArchive("its contents could not be read")) {
            try await SelfUpdate.preflight(content.appending(path: "f0"), limits: .standard)
        }
    }
}

extension ArchiveTests {
    /// The unpack watcher gives up by cancelling ditto's task; that must stop ditto rather than
    /// wait for it to finish writing.
    @Test func cancellingStopsTheTool() async {
        let started = Date()
        let run = Task { await ArchiveTool.run("/bin/sleep", ["30"], timeout: 60) }
        try? await Task.sleep(for: .milliseconds(200))
        run.cancel()
        let result = await run.value
        #expect(result.status != 0)
        #expect(Date().timeIntervalSince(started) < 10)
    }
}

@Suite struct BundleSwapTests {
    private struct Injected: Error, LocalizedError { var errorDescription: String? { "injected failure." } }

    private func marker(_ bundle: URL) -> String? { try? String(contentsOf: bundle.appending(path: "marker"), encoding: .utf8) }

    private func makeBundle(_ url: URL, marker text: String) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try text.write(to: url.appending(path: "marker"), atomically: true, encoding: .utf8)
    }

    @Test func swapPutsTheNewBundleInPlaceAndLeavesNoBackup() throws {
        let root = Fixture.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appending(path: "Applications/Tokenglass.app")
        let staged = root.appending(path: "work/new.app")
        try makeBundle(destination, marker: "old")
        try makeBundle(staged, marker: "new")
        try BundleSwap.replace(destination, with: staged)
        #expect(marker(destination) == "new")
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path) == ["Tokenglass.app"])
    }

    @Test func aFailedCheckRestoresTheOriginalBundle() throws {
        let root = Fixture.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appending(path: "Applications/Tokenglass.app")
        let staged = root.appending(path: "work/new.app")
        try makeBundle(destination, marker: "old")
        try makeBundle(staged, marker: "new")
        var seen: String?
        do {
            try BundleSwap.replace(destination, with: staged) { installed in
                seen = marker(installed)
                throw Injected()
            }
            Issue.record("the swap should have failed")
        } catch let failure as BundleSwap.Failure {
            #expect(failure.restored)
        }
        #expect(seen == "new")
        #expect(marker(destination) == "old")
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path) == ["Tokenglass.app"])
    }

    @Test func aLinkAtTheDestinationIsNeverReplaced() throws {
        let root = Fixture.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "elsewhere/Tokenglass.app")
        try makeBundle(target, marker: "mine")
        let apps = root.appending(path: "Applications")
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        let link = apps.appending(path: "Tokenglass.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let staged = root.appending(path: "work/new.app")
        try makeBundle(staged, marker: "new")
        #expect(throws: BundleSwap.Failure.self) { try BundleSwap.replace(link, with: staged) }
        #expect(BundleSwap.isLink(link))
        #expect(marker(target) == "mine")
    }
}

enum Fixture {
    static let bundleID = ReleaseSource.bundleID

    static func root() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "tg-update-\(UUID().uuidString)")
    }

    /// A minimal app bundle whose executable is a copy of /usr/bin/true.
    static func makeApp(at app: URL, id: String = bundleID, version: String, sign: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: app.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": id, "CFBundleExecutable": "Tokenglass", "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
        ]
        try (plist as NSDictionary).write(to: app.appending(path: "Contents/Info.plist"))
        let executable = app.appending(path: "Contents/MacOS/Tokenglass")
        if !fm.fileExists(atPath: executable.path) {
            try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        }
        if sign {
            let codesign = Process()
            codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            codesign.arguments = ["--force", "--sign", "-", app.path]
            try codesign.run()
            codesign.waitUntilExit()
            #expect(codesign.terminationStatus == 0)
        }
    }

    /// A ditto archive of version 2.0.0 apps with the given names and bundle IDs.
    static func zip(root: URL, apps: [(name: String, id: String)], sign: Bool = false) async throws -> URL {
        let content = root.appending(path: "zip-\(UUID().uuidString)")
        for app in apps {
            try makeApp(at: content.appending(path: app.name), id: app.id, version: "2.0.0", sign: sign)
        }
        let archive = root.appending(path: "Tokenglass-2.0.0-\(UUID().uuidString).zip")
        // One app keeps its folder as the archive root, as ditto --keepParent does in the release.
        let source = apps.count == 1 ? content.appending(path: apps[0].name).path : content.path
        let arguments = apps.count == 1 ? ["-c", "-k", "--keepParent", source, archive.path] : ["-c", "-k", source, archive.path]
        #expect(await ArchiveTool.run("/usr/bin/ditto", arguments, timeout: 30).status == 0)
        return archive
    }
}
