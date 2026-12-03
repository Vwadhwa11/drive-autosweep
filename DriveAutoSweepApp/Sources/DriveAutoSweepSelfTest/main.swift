import DriveAutoSweepCore
import Foundation

private final class MockBackend: SweepBackend {
    let name = "drive_api"
    let cloudDir: URL

    init(cloudDir: URL) {
        self.cloudDir = cloudDir
        try? FileManager.default.createDirectory(at: cloudDir, withIntermediateDirectories: true)
    }

    func uploadFile(_ candidate: CandidateFile, config: AppSweepConfig) async throws -> UploadResult {
        let data = try Data(contentsOf: candidate.url)
        let fid = "fid_\(candidate.url.lastPathComponent)"
        try data.write(to: cloudDir.appendingPathComponent(fid))
        return UploadResult(
            backendName: name,
            driveFileId: fid,
            driveURL: "https://drive.google.com/file/d/\(fid)/view",
            drivePath: "MacAutoSweep/\(candidate.relativePath)",
            md5Checksum: try ChecksumHelper.md5Hex(of: candidate.url),
            sizeBytes: Int64(data.count),
            verified: true,
            accountEmail: "test@example.com"
        )
    }

    func downloadFile(
        driveFileId: String?,
        drivePath: String,
        to destinationURL: URL,
        expectedMD5: String?
    ) async throws -> URL {
        guard let fid = driveFileId else {
            throw NSError(domain: "Mock", code: 2, userInfo: nil)
        }
        let data = try Data(contentsOf: cloudDir.appendingPathComponent(fid))
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destinationURL)
        return destinationURL
    }
}

private func check(_ condition: Bool, _ msg: String) throws {
    if !condition {
        throw NSError(domain: "SelfTest", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}

@main
struct SelfTestRunner {
    static func main() async throws {
        try testScannerRespectsStaleDaysAndSpotlight()
        print("PASS: testScannerRespectsStaleDaysAndSpotlight")
        try await testSweepAndRestoreRoundtrip()
        print("PASS: testSweepAndRestoreRoundtrip")
        print("All DriveAutoSweepCore tests passed.")
    }

    static func testScannerRespectsStaleDaysAndSpotlight() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("das_test_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let watch = tmp.appendingPathComponent("Desktop")
        try FileManager.default.createDirectory(at: watch, withIntermediateDirectories: true)

        let oldFile = watch.appendingPathComponent("old.pdf")
        let recentOpened = watch.appendingPathComponent("opened.pdf")
        let freshFile = watch.appendingPathComponent("fresh.pdf")

        let payload = Data(repeating: 65, count: 2048)
        try payload.write(to: oldFile)
        try payload.write(to: recentOpened)
        try payload.write(to: freshFile)

        let now = Date()
        let oldDate = now.addingTimeInterval(-70 * 86_400)
        let recentDate = now.addingTimeInterval(-5 * 86_400)

        try FileManager.default.setAttributes([.modificationDate: oldDate, .creationDate: oldDate], ofItemAtPath: oldFile.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate, .creationDate: oldDate], ofItemAtPath: recentOpened.path)
        try FileManager.default.setAttributes([.modificationDate: recentDate, .creationDate: recentDate], ofItemAtPath: freshFile.path)

        var cfg = AppSweepConfig.default
        cfg.watchPaths = [watch.path]
        cfg.staleDays = 56
        cfg.minFileSizeBytes = 100
        cfg.stateDir = tmp.appendingPathComponent("state").path

        let scanner = FileScanner()
        let (candidates, _) = scanner.scan(
            config: cfg,
            now: now,
            spotlightResolver: { url in
                if url.resolvingSymlinksInPath().path == recentOpened.resolvingSymlinksInPath().path {
                    return recentDate
                }
                return oldDate
            }
        )

        try check(candidates.map(\.url.lastPathComponent) == ["old.pdf"], "Expected only old.pdf, got \(candidates.map(\.url.lastPathComponent))")
    }

    static func testSweepAndRestoreRoundtrip() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("das_sweep_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let watch = tmp.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: watch, withIntermediateDirectories: true)
        let file = watch.appendingPathComponent("archive.zip")
        let bytes = Data("hello drive autosweep".utf8)
        try bytes.write(to: file)

        let now = Date()
        let oldDate = now.addingTimeInterval(-65 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: oldDate, .creationDate: oldDate], ofItemAtPath: file.path)

        var cfg = AppSweepConfig.default
        cfg.watchPaths = [watch.path]
        cfg.staleDays = 28
        cfg.minFileSizeBytes = 1
        cfg.shortcutStyle = .webloc
        cfg.stateDir = tmp.appendingPathComponent("state").path

        let scanner = FileScanner()
        let (candidates, _) = scanner.scan(config: cfg, now: now, spotlightResolver: { _ in nil })
        try check(candidates.count == 1, "Expected 1 candidate")

        let backend = MockBackend(cloudDir: tmp.appendingPathComponent("cloud"))
        let engine = SweepEngine()
        let report = try await engine.executeSweep(candidates: candidates, config: cfg, backendOverride: backend)
        try check(report.sweptCount == 1, "Expected sweptCount == 1")
        try check(!FileManager.default.fileExists(atPath: file.path), "Original file should be removed after sweep")

        let shortcut = watch.appendingPathComponent("archive.zip [Google Drive].webloc")
        try check(FileManager.default.fileExists(atPath: shortcut.path), "Shortcut .webloc should exist")

        let store = try ManifestStore(dbURL: cfg.manifestDBURL)
        let records = try store.listSwept()
        try check(records.count == 1, "Manifest should have 1 swept record")

        let restored = try await engine.restoreRecord(records[0], config: cfg, backendOverride: backend)
        try check(try Data(contentsOf: restored) == bytes, "Restored bytes should match")
        try check(!FileManager.default.fileExists(atPath: shortcut.path), "Shortcut should be removed on restore")

        // Verify shortcut conversion (.webloc -> .glink)
        try bytes.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: oldDate, .creationDate: oldDate], ofItemAtPath: file.path)
        let (c2, _) = scanner.scan(config: cfg, now: now, spotlightResolver: { _ in nil })
        _ = try await engine.executeSweep(candidates: c2, config: cfg, backendOverride: backend)
        let conv = try engine.convertAllShortcuts(config: cfg, to: .glink)
        try check(conv.convertedCount == 1 && conv.errors.isEmpty, "Expected 1 shortcut converted to .glink")
        let glink = watch.appendingPathComponent("archive.zip.glink")
        try check(FileManager.default.fileExists(atPath: glink.path), ".glink shortcut should exist")
        try check(!FileManager.default.fileExists(atPath: shortcut.path), "Old .webloc should be removed")
    }
}
